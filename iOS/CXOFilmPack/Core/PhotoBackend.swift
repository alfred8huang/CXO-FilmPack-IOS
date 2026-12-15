import CxoShared
import Foundation
import ImageIO
import simd

struct PhotoOptions {
  var denoise = DenoiseConfig()
  var perspective = PerspectiveConfig()
  var models = Bundle.main.bundleURL.appendingPathComponent("Assets")
  var iso: Float = 100
  var mm: Double = 35
  var fallback: PerspectiveSolver? = nil
  var progress: ((String, Double) -> Void)? = nil
  var analyzed: ((Pose) -> Void)? = nil

  mutating func readExif(_ source: SourceImage) {
    guard let exif = source.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
    else { return }
    iso =
      (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 100
    mm = (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.doubleValue ?? 35
  }
  func enabled(camera: Bool, interactive: Bool) -> Bool {
    denoise.active(camera: camera, interactive: interactive)
      || perspective.appliesGeometry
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
  // for geometric filtering, then restore the encoded domain for grain/ICC.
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
    var f = try LinearFrame(w, h)
    let bytes: Data
    if src.cacheBacked, let raw = src.cameraRaw {
      bytes = try Data(contentsOf: raw.cacheURL, options: .alwaysMapped)
    } else {
      bytes = src.data
    }
    let pitch = src.cacheBacked ? 6 : src.bytesPerPixel
    guard bytes.count >= w * h * pitch else { throw HookError.invalid }
    try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      var codes = [UInt16](repeating: 0, count: raw ? w * band * 3 : 0)
      for top in stride(from: 0, to: h, by: band) {
        try report(raw ? "capture" : "film", Double(top) / Double(h))
        let rows = min(band, h - top)
        let pixels = w * rows
        let ptr = UnsafeMutableRawPointer(mutating: input.baseAddress!.advanced(by: top * w * pitch))
        if raw {
          try codes.withUnsafeMutableBytes { dst in
            try hook.capture(
              input: ptr, stride: Int32(pitch), linear: src.isFloat, top: Int32(top),
              rows: Int32(rows), dest: dst.baseAddress!)
          }
          for i in 0..<pixels * 3 { f.data[top * w * 3 + i] = Float(codes[i]) / 32767 }
        } else {
          // The display plan develops RGB8/RGB16 into its native output color space.
          try IosBridgeKt.rawTile(
            job: job, input: ptr, inputBytes: Int32(pixels * pitch), channels: 4,
            linear: false, top: Int32(top), rows: Int32(rows), wide: true, preFilm: false,
            dest: f.data.advanced(by: top * w * 3), capacity: Int32(pixels * 12))
        }
      }
    }
    if raw {
      f = try Noise.apply(
        f, o.denoise, camera: src.supportsAIDenoise, interactive: interactive, iso: o.iso,
        model: { try CoreTile(o.models, o.denoise.model) }, progress: { try report("denoise", $0) })
      for top in stride(from: 0, to: h, by: band) {
        try report("film", Double(top) / Double(h))
        let n = min(band, h - top) * w
        try hook.filmBand(buffer: f.data.advanced(by: top * w * 3), count: Int32(n))
        if geometry { for i in top * w..<top * w + n { f[i] = transfer(f[i], inverse: true) } }
      }
    }
    var warp: Warp?
    if geometry {
      let pose: Pose
      if o.perspective.correctsPerspective {
        try report("analysis", 0)
        pose = try analyze(f, mm: o.mm, fallback: o.fallback)
        o.analyzed?(pose)
      } else {
        pose = Pose(focal_length_px: focalLength(f, mm: o.mm))
      }
      warp = try Warp(f, pose, o.perspective)
    }
    let width = warp?.w ?? w
    let height = warp?.h ?? h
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
      var scratch = [Float](repeating: 0, count: warp == nil ? 0 : width * band * 3)
      for top in stride(from: 0, to: height, by: band) {
        try report("output", Double(top) / Double(height))
        let rows = min(band, height - top)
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
          try finish(f.data.advanced(by: top * w * 3))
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
