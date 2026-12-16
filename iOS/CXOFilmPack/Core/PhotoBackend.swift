import CxoShared
import Foundation
import ImageIO
import simd

struct PhotoOptions {
  var denoise = DenoiseConfig()
  var perspective = PerspectiveConfig()
  var bokeh = BokehConfig()
  var portrait = PortraitConfig()
  var superRes = SuperResConfig()
  var interactiveQuality = false
  var models = Bundle.main.bundleURL.appendingPathComponent("Assets")
  var sourceURL: URL? = nil
  var sourceProperties: [String: Any] = [:]
  var iso: Float = 100
  var mm: Double = 35
  var fallback: PerspectiveSolver? = nil
  var cachedPose: Pose? = nil
  var cachedDepthMap: DepthMapData? = nil
  var cachedPortraitAnalysis: PortraitFaceAnalysis? = nil
  var progress: ((String, Double) -> Void)? = nil
  var analyzed: ((Pose) -> Void)? = nil
  var onDepthEstimated: ((DepthMapData) -> Void)? = nil
  var onPortraitAnalyzed: ((PortraitFaceAnalysis) -> Void)? = nil

  mutating func readExif(_ source: SourceImage) {
    sourceURL = source.url
    sourceProperties = source.properties
    guard let exif = source.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
    else { return }
    iso =
      (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 100
    mm = (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.doubleValue ?? 35
  }

  func enabled(camera: Bool, interactive: Bool) -> Bool {
    denoise.active(camera: camera, interactive: interactive)
      || perspective.appliesGeometry
      || bokeh.isActive
      || portrait.isActive
      || (!interactive && superRes.isActive && SuperRes.isModelAvailable)
  }
}

enum PhotoBackend {
  static func analyze(_ frame: LinearFrame, mm: Double = 35, fallback: PerspectiveSolver? = nil)
    throws -> Pose
  {
    let p = Proxy(frame, mm: mm)
    var pose = try Lines(fallback: fallback).solve(p)
    pose.focal_length_px = focalLength(frame, mm: mm)
    return pose
  }
  private static func focalLength(_ frame: LinearFrame, mm: Double) -> Double {
    hypot(Double(frame.w), Double(frame.h)) * (mm > 0 ? mm : 35) / hypot(36, 24)
  }

  // RAW film cores all finish with the same rational transfer. Undo it
  // for geometric filtering, then restore the encoded domain for portrait/grain/ICC.
  static func transfer(_ a: RGB, inverse: Bool) -> RGB {
    let lo = simd_reduce_min(a)
    let hi = simd_reduce_max(a)
    func map(_ v: Float) -> Float { inverse ? v / (11 - 10 * v) : 11 * v / (1 + 10 * v) }
    let l = map(lo)
    let h = map(hi)
    if hi == lo { return RGB(repeating: l) }
    var out = RGB.zero
    for i in 0..<3 {
      if inverse {
        let root = sqrt(l) + (sqrt(h) - sqrt(l)) * ((a[i] - lo) / (hi - lo))
        out[i] = root * root
      } else {
        out[i] = l + (h - l) * ((sqrt(a[i]) - sqrt(lo)) / max(1e-7, sqrt(hi) - sqrt(lo)))
      }
    }
    return out
  }

  /// Unified 5-stage render pipeline across Camera RAW / ProRAW / Indigo DNG / standard images:
  /// 1. External AI Denoise (Camera RAW only, bypassing ProRAW/Indigo)
  /// 2. Physical Optical Lens Bokeh (16-bit linear space, before tone mapping)
  /// 3. Film Development & Geometric Perspective
  /// 4. Portrait High/Low-Frequency Retouch & Facial Refinement (after tone/geometry, before grain)
  /// 5. Film Grain + Edge Light Leak
  static func render(
    _ src: PixelBuffer, _ runtime: FilmRuntime, _ film: FilmEntry?, _ look: Look,
    _ o: PhotoOptions, _ interactive: Bool, _ ticket: RenderTicket
  ) throws -> PixelBuffer {
    func report(_ stage: String, _ value: Double) throws {
      if ticket.isCancelled { throw HookError.cancelled }
      o.progress?(stage, value)
    }
    var clean = look
    clean.grainOn = false
    clean.edgeOn = false
    let job = try Renderer.prepare(runtime: runtime, source: src, film: film, look: clean, preview: interactive, ticket: ticket)
    ticket.finishPreparation()
    let hook = try PhotoHooksKt.makePhotoHooks(job: job, root: runtime.assetsRoot)
    let w = src.width
    let h = src.height
    let band = max(1, min(96, 262144 / w))
    let raw = src.cameraRaw != nil || src.linearRaw != nil
    let geometry = o.perspective.appliesGeometry
    let bokehActive = o.bokeh.isActive
    let portraitActive = o.portrait.isActive
    let superResActive = !interactive && o.superRes.isActive && SuperRes.isModelAvailable
    var f = try LinearFrame(w, h)
    let rawBytes: Data
    if src.cacheBacked, let rawSource = src.cameraRaw {
      rawBytes = try Data(contentsOf: rawSource.cacheURL, options: .alwaysMapped)
    } else {
      rawBytes = src.data
    }
    let pitch = src.cacheBacked ? 6 : src.bytesPerPixel
    guard rawBytes.count >= w * h * pitch else { throw HookError.invalid }

    if raw {
      // Capture linear scene-referred RAW into `f`.
      try rawBytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
        var codes = [UInt16](repeating: 0, count: w * band * 3)
        for top in stride(from: 0, to: h, by: band) {
          try report("capture", Double(top) / Double(h))
          let rows = min(band, h - top)
          let pixels = w * rows
          let ptr = UnsafeMutableRawPointer(mutating: input.baseAddress!.advanced(by: top * w * pitch))
          try codes.withUnsafeMutableBytes { dst in
            try hook.capture(
              input: ptr, stride: Int32(pitch), linear: src.isFloat, top: Int32(top),
              rows: Int32(rows), dest: dst.baseAddress!)
          }
          for i in 0..<pixels * 3 { f.data[top * w * 3 + i] = Float(codes[i]) / 32767 }
        }
      }

      // Stage 1: External AI Denoise (Camera RAW only, `supportsAIDenoise` bypasses ProRAW/Indigo).
      f = try Noise.apply(
        f, o.denoise, camera: src.supportsAIDenoise, interactive: interactive, iso: o.iso,
        model: { try CoreTile(o.models, o.denoise.model) }, progress: { try report("denoise", $0) })

      // Stage 2: Physical Optical Lens Bokeh in 16-bit linear space BEFORE film tone-mapping.
      if bokehActive {
        try report("depth", 0)
        let depth: DepthMapData
        if let cached = o.cachedDepthMap {
          depth = cached
        } else {
          depth = LensBokeh.estimateDepth(
            frame: f,
            isLinearRaw: true,
            sourceURL: o.sourceURL,
            sourceProperties: o.sourceProperties,
            modelsRoot: o.models,
            interactive: o.interactiveQuality
          )
          o.onDepthEstimated?(depth)
        }
        try report("depth", 1)
        f = try LensBokeh.apply(
          f,
          config: o.bokeh,
          depth: depth,
          interactive: o.interactiveQuality,
          progress: { try report("bokeh", $0) }
        )
      }

      // Stage 3a: Film development.
      for top in stride(from: 0, to: h, by: band) {
        try report("film", Double(top) / Double(h))
        let n = min(band, h - top) * w
        try hook.filmBand(buffer: f.data.advanced(by: top * w * 3), count: Int32(n))
        if geometry { for i in top * w..<top * w + n { f[i] = transfer(f[i], inverse: true) } }
      }
    } else {
      // Display RGB path (Indigo Adobe SDR 16-bit sRGB + JPEG/HEIC/PNG).
      // Stage 2: When Bokeh is active, linearize sRGB -> apply linear-light optical bokeh -> re-encode sRGB before film dev.
      var filmInputBytes = rawBytes
      if bokehActive {
        var linearSrc = try LinearFrame(w, h)
        rawBytes.withUnsafeBytes { input in
          if src.is16 {
            let p = input.bindMemory(to: UInt16.self)
            for i in 0..<(w * h) {
              linearSrc.data[i * 3] = LensBokeh.sRGBToLinear(Float(p[i * 4]) / 65535.0)
              linearSrc.data[i * 3 + 1] = LensBokeh.sRGBToLinear(Float(p[i * 4 + 1]) / 65535.0)
              linearSrc.data[i * 3 + 2] = LensBokeh.sRGBToLinear(Float(p[i * 4 + 2]) / 65535.0)
            }
          } else {
            let p = input.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) {
              linearSrc.data[i * 3] = LensBokeh.sRGBToLinear(Float(p[i * 4]) / 255.0)
              linearSrc.data[i * 3 + 1] = LensBokeh.sRGBToLinear(Float(p[i * 4 + 1]) / 255.0)
              linearSrc.data[i * 3 + 2] = LensBokeh.sRGBToLinear(Float(p[i * 4 + 2]) / 255.0)
            }
          }
        }

        try report("depth", 0)
        let depth: DepthMapData
        if let cached = o.cachedDepthMap {
          depth = cached
        } else {
          depth = LensBokeh.estimateDepth(
            frame: linearSrc,
            isLinearRaw: false,
            sourceURL: o.sourceURL,
            sourceProperties: o.sourceProperties,
            modelsRoot: o.models,
            interactive: o.interactiveQuality
          )
          o.onDepthEstimated?(depth)
        }
        try report("depth", 1)

        linearSrc = try LensBokeh.apply(
          linearSrc,
          config: o.bokeh,
          depth: depth,
          interactive: o.interactiveQuality,
          progress: { try report("bokeh", $0) }
        )

        var encoded = PixelBuffer.fileBackedBitmap(count: w * h * pitch) ?? Data(count: w * h * pitch)
        encoded.withUnsafeMutableBytes { out in
          if src.is16 {
            let p = out.bindMemory(to: UInt16.self)
            for i in 0..<(w * h) {
              p[i * 4] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3]) * 65535.0).rounded()))))
              p[i * 4 + 1] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 1]) * 65535.0).rounded()))))
              p[i * 4 + 2] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 2]) * 65535.0).rounded()))))
              p[i * 4 + 3] = 65535
            }
          } else {
            let p = out.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) {
              p[i * 4] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3]) * 255.0).rounded()))))
              p[i * 4 + 1] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 1]) * 255.0).rounded()))))
              p[i * 4 + 2] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 2]) * 255.0).rounded()))))
              p[i * 4 + 3] = 255
            }
          }
        }
        filmInputBytes = encoded
      }

      // Stage 3a: Film development into native output color space.
      try filmInputBytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
        for top in stride(from: 0, to: h, by: band) {
          try report("film", Double(top) / Double(h))
          let rows = min(band, h - top)
          let pixels = w * rows
          let ptr = UnsafeMutableRawPointer(mutating: input.baseAddress!.advanced(by: top * w * pitch))
          try IosBridgeKt.rawTile(
            job: job, input: ptr, inputBytes: Int32(pixels * pitch), channels: 4,
            linear: false, top: Int32(top), rows: Int32(rows), wide: true, preFilm: false,
            dest: f.data.advanced(by: top * w * 3), capacity: Int32(pixels * 12))
        }
      }
    }

    // Stage 3b: Geometric Perspective Warp.
    var warp: Warp?
    if geometry {
      let pose: Pose
      if o.perspective.needsPoseAnalysis {
        if var cached = o.cachedPose {
          cached.focal_length_px = focalLength(f, mm: o.mm)
          pose = cached
        } else {
          try report("analysis", 0)
          pose = try analyze(f, mm: o.mm, fallback: o.fallback)
          o.analyzed?(pose)
        }
      } else {
        pose = Pose(focal_length_px: focalLength(f, mm: o.mm))
      }
      warp = try Warp(f, pose, o.perspective)
    }

    // When Portrait retouch or export SuperRes is active alongside geometry, materialize the warped frame now
    // so Portrait & SuperRes operate cleanly in post-geometry, post-film perceptual space BEFORE grain & edge.
    if let activeWarp = warp, portraitActive || superResActive {
      let warpedFrame = try LinearFrame(activeWarp.w, activeWarp.h)
      for y in 0..<activeWarp.h {
        if y % 64 == 0 { try report("geometry", Double(y) / Double(activeWarp.h)) }
        for x in 0..<activeWarp.w {
          let sample = activeWarp.sample(f, x, y)
          warpedFrame[y * activeWarp.w + x] = raw ? transfer(sample, inverse: false) : sample
        }
      }
      f = warpedFrame
      warp = nil
    }

    // Stage 4: Portrait Retouch & Skeleton Body Slimming (AFTER film dev/geometry, BEFORE SuperRes & grain).
    if portraitActive {
      let geoKey = PortraitGeometryKey(width: f.w, height: f.h, perspective: o.perspective)
      var analysis: PortraitFaceAnalysis
      if let cached = o.cachedPortraitAnalysis, cached.geometryKey == geoKey {
        analysis = PortraitRetouch.upgradePersonMaskIfNeeded(
          cached, frame: f, config: o.portrait, interactive: o.interactiveQuality
        )
        if analysis.personMask?.isAccurate != cached.personMask?.isAccurate {
          o.onPortraitAnalyzed?(analysis)
        }
      } else {
        try report("portrait_detect", 0)
        analysis = PortraitRetouch.detectFaces(
          in: f, geometryKey: geoKey, interactive: o.interactiveQuality
        )
        o.onPortraitAnalyzed?(analysis)
        try report("portrait_detect", 1)
      }
      if !analysis.faces.isEmpty || (!analysis.bodies.isEmpty && o.portrait.hasBodyWork) || !o.portrait.blemishSpots.isEmpty {
        f = try PortraitRetouch.apply(
          f,
          config: o.portrait,
          analysis: analysis,
          interactive: o.interactiveQuality,
          progress: { try report("portrait", $0) }
        )
      }
    }

    // Stage 4.5: Export-Only AI Super-Resolution (50MP cap, AFTER denoise/film/bokeh/portrait, BEFORE grain & edge).
    if superResActive {
      f = try SuperRes.apply(
        f,
        config: o.superRes,
        interactive: interactive,
        progress: { try report("super_res", $0) }
      )
    }

    // Stage 5: Film Grain + Edge Light Leak (always sits naturally above skin, optical bokeh & 50MP super-res).
    let width = warp?.w ?? f.w
    let height = warp?.h ?? f.h
    let outBand = max(1, min(96, 262144 / width))
    var id = look.grainID
    if id.isEmpty, let film, !runtime.grainIdentifiers.contains(film.token) {
      id = runtime.grainIdentifiers.first ?? ""
    }
    let grain = try IosBridgeKt.makeGrainSettings(
      enabled: film != nil && look.grainOn && runtime.grainAvailable,
      identifier: id, intensity: Int32(look.grainIntensity), format: Int32(look.grainFormat),
      manualSize: look.grainSize, seed: look.grainSeed)
    let post = try IosBridgeKt.makePostSettings(
      exposureEv: 0, brightness: 0, contrast: 0, temperature: 0, tint: 0, hue: 0,
      saturation: 0, vibrance: 0, highlights: 0, shadows: 0, whites: 0, blacks: 0, curve: 0,
      edgeId: look.edgeOn ? look.edgeID : "", edgeIntensity: Int32(look.edgeIntensity),
      edgePosition: Int32(look.edgePosition), edgeSeed: look.edgeSeed)
    try hook.effects(
      engine: runtime.engine, film: film?.choice, settings: grain, post: post, w: Int32(width),
      h: Int32(height), intensity: Int32(look.strength),
      load: { TextureLoader.load(path: $0, root: runtime.assetsRoot) })
    let size = width * height * 4
    var result = PixelBuffer.fileBackedBitmap(count: size) ?? Data(count: size)
    try result.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
      var scratch = [Float](repeating: 0, count: warp == nil ? 0 : width * outBand * 3)
      for top in stride(from: 0, to: height, by: outBand) {
        try report("output", Double(top) / Double(height))
        let rows = min(outBand, height - top)
        func finish(_ ptr: UnsafeMutableRawPointer) throws {
          try hook.finishBand(
            input: ptr, top: Int32(top), rows: Int32(rows),
            dest: dst.baseAddress!.advanced(by: top * width * 4))
        }
        if let warp {
          for y in 0..<rows {
            for x in 0..<width {
              let sample = warp.sample(f, x, top + y)
              let v = raw ? transfer(sample, inverse: false) : sample
              for c in 0..<3 { scratch[(y * width + x) * 3 + c] = v[c] }
            }
          }
          try scratch.withUnsafeMutableBytes { try finish($0.baseAddress!) }
        } else {
          try finish(f.data.advanced(by: top * f.w * 3))
        }
      }
    }
    try report("output", 1)
    return PixelBuffer(width: width, height: height, data: result, is16: false)
  }
}

extension RenderQueue {
  func photo(
    source: SourceImage, runtime: FilmRuntime, film: FilmEntry?, look: Look, options: PhotoOptions,
    previewEdge: Int? = nil, key: String? = nil, indigoMode: IndigoColorMode = .linear
  ) async -> Result<PixelBuffer?, Error> {
    var config = options
    config.readExif(source)
    let edge = previewEdge.map { max(16, min(1024, $0)) } ?? Int.max
    return await run(
      priority: previewEdge == nil ? .export : .preview, key: key, runtime: runtime, film: film,
      look: look,
      options: config,
      input: { try source.makeBuffer(maxEdge: edge, runtime: runtime, pipeline: .original, indigoMode: indigoMode) },
      finish: { $0 })
  }
}
