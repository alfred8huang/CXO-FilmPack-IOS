import CxoShared
import Foundation
import ImageIO
import os.signpost
import simd

private let photoStageTrace = OSLog(subsystem: "dev.cxo.filmpack", category: .pointsOfInterest)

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
  /// Preview-only stage-cache identity. Always `nil` for exports so preview caches never touch export output.
  var stageContext: StageSourceContext? = nil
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

  private static func fBits(_ v: Float) -> String { String(v.bitPattern, radix: 16) }
  private static func dBits(_ v: Double) -> String { String(v.bitPattern, radix: 16) }

  private static func cleanToneSignature(_ look: Look) -> String {
    "l\(look.lightOn ? 1 : 0)|c\(look.colorOn ? 1 : 0)|e\(fBits(look.exposure))|b\(look.brightness)|co\(look.contrast)|hi\(look.highlights)|sh\(look.shadows)|wh\(look.whites)|bl\(look.blacks)|cu\(look.curve)|t\(look.temperature)|ti\(look.tint)|hu\(look.hue)|sa\(look.saturation)|vi\(look.vibrance)"
  }

  private static func denoiseSignature(_ d: DenoiseConfig, active: Bool, iso: Float) -> String {
    guard active else { return "off" }
    return "on|\(d.model)|s\(d.sigma.map(fBits) ?? "auto")|k\(fBits(d.k))|l\(fBits(d.luma_strength))|c\(fBits(d.chroma_strength))|iso\(fBits(iso))"
  }

  private static func bokehSignature(_ b: BokehConfig, depth: DepthMapData?, interactiveQuality: Bool) -> String {
    guard b.isActive else { return "off" }
    let depthTag = depth.map { "\($0.analysisID.uuidString):\($0.source.rawValue):\($0.hasDepthModelAtEstimate ? 1 : 0)" } ?? "none"
    return "on|\(b.lensProfile.rawValue)|a\(fBits(b.aperture))|fx\(fBits(b.focusX))|fy\(fBits(b.focusY))|dw\(fBits(b.dofWidth))|ce\(fBits(b.catEye))|sw\(fBits(b.swirl))|hb\(fBits(b.highlightBoost))|ch\(fBits(b.chromatic))|iq\(interactiveQuality ? 1 : 0)|d\(depthTag)"
  }

  private static func perspectiveSignature(_ p: PerspectiveConfig, pose: Pose?, mm: Double) -> String {
    guard p.appliesGeometry else { return "off" }
    let poseTag: String
    if p.needsPoseAnalysis {
      poseTag = pose.map {
        "\(dBits($0.pitch_deg)),\(dBits($0.roll_deg)),\(dBits($0.yaw_deg)),\(dBits($0.confidence))"
      } ?? "none"
    } else {
      poseTag = "manual"
    }
    return "on|\(p.mode.rawValue)|s\(dBits(p.strength))|mp\(p.manual_pitch.map(dBits) ?? "nil")|mr\(p.manual_roll.map(dBits) ?? "nil")|my\(p.manual_yaw.map(dBits) ?? "nil")|r\(dBits(p.rotation_deg))|qt\(p.normalizedQuarterTurns)|ac\(p.auto_crop ? 1 : 0)|as\(p.aspect.map(dBits) ?? "nil")|z\(dBits(p.zoom))|px\(dBits(p.pan_x))|py\(dBits(p.pan_y))|mm\(dBits(mm))|p\(poseTag)"
  }

  private static func portraitSignature(_ p: PortraitConfig, analysis: PortraitFaceAnalysis?, interactiveQuality: Bool) -> String {
    guard p.isActive else { return "off" }
    let spots = p.blemishSpots.map { "\(fBits($0.x)),\(fBits($0.y)),\(fBits($0.radius))" }.joined(separator: ";")
    let anaTag = analysis.map {
      "\($0.analysisID.uuidString):\($0.personMask?.isAccurate == true ? 1 : 0):\($0.usedBiSeNet ? 1 : 0):\($0.faces.count):\($0.bodies.count)"
    } ?? "none"
    return "on|a\(fBits(p.acne))|fr\(fBits(p.freckles))|ds\(fBits(p.deShine))|wr\(fBits(p.wrinkles))|sp[\(spots)]|dc\(fBits(p.darkCircles))|sl\(fBits(p.smileLines))|sm\(p.smoothMode.rawValue)|s\(fBits(p.smooth))|tx\(fBits(p.texture))|st\(fBits(p.skinTone))|se\(fBits(p.skinEven))|sse\(fBits(p.skinSatEven))|ssl\(fBits(p.skinShadowLift))|sr\(fBits(p.skinRosy))|fs\(fBits(p.faceSlim))|vf\(fBits(p.vFace))|cs\(fBits(p.cheekboneSlim))|ee\(fBits(p.eyeEnlarge))|eb\(fBits(p.eyeBrighten))|tw\(fBits(p.teethWhiten))|lt\(fBits(p.lipTint))|bs\(fBits(p.bodySlim))|ws\(fBits(p.waistSlim))|ll\(fBits(p.legLengthen))|hs\(fBits(p.headShrink))|ls\(fBits(p.limbSlim))|iq\(interactiveQuality ? 1 : 0)|an\(anaTag)"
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
    let traceID = OSSignpostID(log: photoStageTrace)
    func report(_ stage: String, _ value: Double) throws {
      if ticket.isCancelled { throw HookError.cancelled }
      o.progress?(stage, value)
    }
    func measureStage<T>(_ stage: RenderTelemetry.PhotoStage, _ name: StaticString, _ body: () throws -> T) rethrows -> T {
      os_signpost(.begin, log: photoStageTrace, name: name, signpostID: traceID)
      let t0 = CFAbsoluteTimeGetCurrent()
      defer {
        RenderTelemetry.shared.recordPhotoStage(stage, durationSec: CFAbsoluteTimeGetCurrent() - t0)
        os_signpost(.end, log: photoStageTrace, name: name, signpostID: traceID)
      }
      return try body()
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
    let pitch = src.cacheBacked ? 6 : src.bytesPerPixel

    // PR 2: Preview-only dynamic stage pixel cache (strictly disabled on export).
    let stageCacheActive = interactive && RenderPerfConfig.enableStageCache && o.stageContext != nil
    // Skip Stage 2/3 caching on deferred band-by-band warp paths (geometry without materialized warp)
    // to preserve low-memory streaming warp and avoid double `transfer(inverse: false)`.
    let canCachePostFilm = !geometry || portraitActive
    let cacheEpoch = stageCacheActive ? PipelineStageCache.shared.currentEpoch : 0
    let denoiseActive = raw && o.denoise.active(camera: src.supportsAIDenoise, interactive: interactive)
    let filmID = film?.id ?? ""
    let toneSig = cleanToneSignature(clean)
    let denoiseSig = denoiseSignature(o.denoise, active: denoiseActive, iso: o.iso)
    let ctxSig = o.stageContext.map {
      "\($0.photoID.uuidString)|r\($0.sourceRevision)|im\($0.indigoModeVersion):\($0.indigoModeRaw)|q\($0.quality.rawValue)|\(w)x\(h)|raw\(raw ? 1 : 0)"
    } ?? ""

    func makeStage1Key(depth: DepthMapData?) -> StageCacheKey? {
      guard stageCacheActive else { return nil }
      let bk = bokehSignature(o.bokeh, depth: depth, interactiveQuality: o.interactiveQuality)
      if raw {
        // Include `clean.strength` because RawEngine.kt branches on `intensity == 0` for highlightControl.
        return StageCacheKey(
          stage: .stage1PreFilm,
          signature: "\(ctxSig)|fl\(src.isFloat ? 1 : 0)|ai\(src.supportsAIDenoise ? 1 : 0)|f\(filmID)|st\(clean.strength)|t\(toneSig)|dn\(denoiseSig)|bk\(bk)"
        )
      }
      guard bokehActive else { return nil }
      return StageCacheKey(
        stage: .stage1PreFilm,
        signature: "\(ctxSig)|16:\(src.is16 ? 1 : 0)|p\(pitch)|bk\(bk)"
      )
    }

    func makeStage2Key(depth: DepthMapData?, pose: Pose?) -> StageCacheKey? {
      guard stageCacheActive, canCachePostFilm else { return nil }
      let bk = bokehSignature(o.bokeh, depth: depth, interactiveQuality: o.interactiveQuality)
      let pe = perspectiveSignature(o.perspective, pose: pose, mm: o.mm)
      return StageCacheKey(
        stage: .stage2PostFilm,
        signature: "\(ctxSig)|fl\(src.isFloat ? 1 : 0)|16:\(src.is16 ? 1 : 0)|p\(pitch)|ai\(src.supportsAIDenoise ? 1 : 0)|f\(filmID)|st\(clean.strength)|t\(toneSig)|dn\(denoiseSig)|bk\(bk)|pe\(pe)"
      )
    }

    func makeStage3Key(depth: DepthMapData?, pose: Pose?, analysis: PortraitFaceAnalysis?) -> StageCacheKey? {
      guard stageCacheActive, canCachePostFilm else { return nil }
      guard let base = makeStage2Key(depth: depth, pose: pose)?.signature else { return nil }
      let po = portraitSignature(o.portrait, analysis: analysis, interactiveQuality: o.interactiveQuality)
      return StageCacheKey(stage: .stage3PreOutput, signature: "\(base)|po\(po)")
    }

    var restoredStage: PipelineStageID? = nil
    var restoredFrame: LinearFrame? = nil
    var stage1DisplayPixels: FrozenPixelData? = nil
    var stage1DisplayLease: StageInFlightLease? = nil
    defer { stage1DisplayLease?.release() }

    if stageCacheActive {
      if let s3Key = makeStage3Key(depth: o.cachedDepthMap, pose: o.cachedPose, analysis: o.cachedPortraitAnalysis),
         let hit = PipelineStageCache.shared.checkout(key: s3Key) {
        if case .postFilmEncoded(let frozen) = hit.payload {
          restoredFrame = try frozen.makeMutableCopy()
          restoredStage = .stage3PreOutput
        }
        hit.lease.release()
      }
      if restoredStage == nil, portraitActive,
         let s2Key = makeStage2Key(depth: o.cachedDepthMap, pose: o.cachedPose),
         let hit = PipelineStageCache.shared.checkout(key: s2Key) {
        if case .postFilmEncoded(let frozen) = hit.payload {
          restoredFrame = try frozen.makeMutableCopy()
          restoredStage = .stage2PostFilm
        }
        hit.lease.release()
      }
      if restoredStage == nil,
         let s1Key = makeStage1Key(depth: o.cachedDepthMap),
         let hit = PipelineStageCache.shared.checkout(key: s1Key) {
        switch hit.payload {
        case .rawLinear(let frozen) where raw:
          restoredFrame = try frozen.makeMutableCopy()
          restoredStage = .stage1PreFilm
          hit.lease.release()
        case .displayEncoded(let pixels) where !raw && bokehActive:
          stage1DisplayPixels = pixels
          stage1DisplayLease = hit.lease
          restoredStage = .stage1PreFilm
        default:
          hit.lease.release()
        }
      }
    }

    func shouldStoreCheckpoint(stage: PipelineStageID, frameBytes: Int) -> Bool {
      let budget = PipelineStageCache.shared.activeBudgetBytes
      guard budget >= frameBytes else { return false }
      // Under tight budgets where only one HD checkpoint fits:
      // - On warm hit: keep the actively-hit upstream checkpoint resident instead of churning it.
      // - On cold start: pick one target checkpoint up front instead of writing & evicting 3 times.
      if budget < frameBytes * 2 {
        if let restoredStage {
          return stage == restoredStage
        }
        let coldTarget: PipelineStageID
        if canCachePostFilm {
          coldTarget = portraitActive ? .stage2PostFilm : .stage3PreOutput
        } else {
          coldTarget = .stage1PreFilm
        }
        return stage == coldTarget
      }
      return true
    }

    var f: LinearFrame
    if let restoredFrame {
      f = restoredFrame
    } else {
      f = try LinearFrame(w, h)
    }

    var resolvedDepth: DepthMapData? = o.cachedDepthMap
    var resolvedPose: Pose? = o.cachedPose
    var resolvedPortraitAnalysis: PortraitFaceAnalysis? = o.cachedPortraitAnalysis
    var warp: Warp?

    let runPreFilm = (restoredStage == nil)
    let runFilmAndGeo = (restoredStage == nil || restoredStage == .stage1PreFilm)
    let runPortrait = portraitActive && (restoredStage != .stage3PreOutput)

    if runFilmAndGeo {
      let needsRawBytes = runPreFilm || (!raw && stage1DisplayPixels == nil)
      var rawBytes = Data()
      if needsRawBytes {
        if src.cacheBacked, let rawSource = src.cameraRaw {
          rawBytes = try Data(contentsOf: rawSource.cacheURL, options: .alwaysMapped)
        } else {
          rawBytes = src.data
        }
        guard rawBytes.count >= w * h * pitch else { throw HookError.invalid }
      }

      if raw {
        if runPreFilm {
          // Capture linear scene-referred RAW into `f`.
          try measureStage(.capture, "PhotoStage.capture") {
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
          }

          // Stage 1: External AI Denoise (Camera RAW only, `supportsAIDenoise` bypasses ProRAW/Indigo).
          if denoiseActive {
            f = try measureStage(.denoise, "PhotoStage.denoise") {
              try Noise.apply(
                f, o.denoise, camera: src.supportsAIDenoise, interactive: interactive, iso: o.iso,
                model: { try CoreTile(o.models, o.denoise.model) }, progress: { try report("denoise", $0) })
            }
          }

          // Stage 2: Physical Optical Lens Bokeh in 16-bit linear space BEFORE film tone-mapping.
          if bokehActive {
            let depth: DepthMapData = try measureStage(.depth, "PhotoStage.depth") {
              try report("depth", 0)
              let d: DepthMapData
              if let cached = o.cachedDepthMap {
                d = cached
              } else {
                d = LensBokeh.estimateDepth(
                  frame: f,
                  isLinearRaw: true,
                  sourceURL: o.sourceURL,
                  sourceProperties: o.sourceProperties,
                  modelsRoot: o.models,
                  interactive: o.interactiveQuality
                )
                o.onDepthEstimated?(d)
              }
              try report("depth", 1)
              return d
            }
            resolvedDepth = depth
            f = try measureStage(.bokeh, "PhotoStage.bokeh") {
              try LensBokeh.apply(
                f,
                config: o.bokeh,
                depth: depth,
                interactive: o.interactiveQuality,
                progress: { try report("bokeh", $0) }
              )
            }
          }

          // Stage 2.5 (Export-only, uncropped RAW): PurePhoto-SPAN 16-bit linear SuperRes BEFORE film LUT & grain.
          let ranPreFilmSR = superResActive && !geometry
          if ranPreFilmSR {
            f = try measureStage(.superRes, "PhotoStage.super_res") {
              try SuperRes.apply(
                f,
                config: o.superRes,
                isLinearSpace: true,
                interactive: interactive,
                progress: { try report("super_res", $0) }
              )
            }
          }

          // Publish immutable Stage 1 RAW snapshot BEFORE in-place `hook.filmBand` mutates `f`.
          // 3-phase reserve -> snapshot -> commit evicts LRU BEFORE allocating `FrozenLinearFrame`.
          if stageCacheActive, !ticket.isCancelled, !ranPreFilmSR,
             shouldStoreCheckpoint(stage: .stage1PreFilm, frameBytes: f.byteCount),
             let s1Key = makeStage1Key(depth: resolvedDepth),
             let reservation = PipelineStageCache.shared.reserve(key: s1Key, byteCount: f.byteCount, expectedEpoch: cacheEpoch) {
            if let frozen = try? f.snapshot() {
              PipelineStageCache.shared.commit(reservation, payload: .rawLinear(frozen))
            } else {
              reservation.cancel()
            }
          }
        }

        // Stage 3a: Film development (uses `f.w` / `f.h`, seamlessly supporting pre-film SuperRes dimensions).
        let fw = f.w
        let fh = f.h
        let filmBandRows = max(1, min(96, 262144 / max(1, fw)))
        try measureStage(.film, "PhotoStage.film") {
          for top in stride(from: 0, to: fh, by: filmBandRows) {
            try report("film", Double(top) / Double(fh))
            let n = min(filmBandRows, fh - top) * fw
            try hook.filmBand(buffer: f.data.advanced(by: top * fw * 3), count: Int32(n))
            if geometry { for i in top * fw..<top * fw + n { f[i] = transfer(f[i], inverse: true) } }
          }
        }
      } else {
        // Display RGB path (Indigo Adobe SDR 16-bit sRGB + JPEG/HEIC/PNG).
        // Stage 2 / 2.5: When Bokeh or uncropped export SuperRes is active, linearize sRGB -> apply linear-light
        // optical bokeh and/or PurePhoto-SPAN 16-bit linear SuperRes -> re-encode sRGB before film dev.
        var filmInputBytes: Data
        var displayW = w
        var displayH = h
        var displayJob = job
        let runDisplayPreFilmSR = superResActive && !geometry
        if let cachedPixels = stage1DisplayPixels, !runDisplayPreFilmSR {
          filmInputBytes = cachedPixels.data
        } else if bokehActive || runDisplayPreFilmSR {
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

          if bokehActive {
            let depth: DepthMapData = try measureStage(.depth, "PhotoStage.depth") {
              try report("depth", 0)
              let d: DepthMapData
              if let cached = o.cachedDepthMap {
                d = cached
              } else {
                d = LensBokeh.estimateDepth(
                  frame: linearSrc,
                  isLinearRaw: false,
                  sourceURL: o.sourceURL,
                  sourceProperties: o.sourceProperties,
                  modelsRoot: o.models,
                  interactive: o.interactiveQuality
                )
                o.onDepthEstimated?(d)
              }
              try report("depth", 1)
              return d
            }
            resolvedDepth = depth

            linearSrc = try measureStage(.bokeh, "PhotoStage.bokeh") {
              try LensBokeh.apply(
                linearSrc,
                config: o.bokeh,
                depth: depth,
                interactive: o.interactiveQuality,
                progress: { try report("bokeh", $0) }
              )
            }
          }

          if runDisplayPreFilmSR {
            linearSrc = try measureStage(.superRes, "PhotoStage.super_res") {
              try SuperRes.apply(
                linearSrc,
                config: o.superRes,
                isLinearSpace: true,
                interactive: interactive,
                progress: { try report("super_res", $0) }
              )
            }
            displayW = linearSrc.w
            displayH = linearSrc.h
            if displayW != w || displayH != h {
              f = try LinearFrame(displayW, displayH)
              if let film {
                var cleanPost = clean
                if !cleanPost.lightOn { cleanPost.resetLight() }
                if !cleanPost.colorOn { cleanPost.resetColor() }
                cleanPost.edgeID = ""
                let emptyGrain = try IosBridgeKt.makeGrainSettings(
                  enabled: false, identifier: "", intensity: 0, format: 0, manualSize: 1, seed: 0)
                let post = try IosBridgeKt.makePostSettings(
                  exposureEv: cleanPost.exposure, brightness: Int32(cleanPost.brightness), contrast: Int32(cleanPost.contrast),
                  temperature: Int32(cleanPost.temperature), tint: Int32(cleanPost.tint), hue: Int32(cleanPost.hue),
                  saturation: Int32(cleanPost.saturation), vibrance: Int32(cleanPost.vibrance),
                  highlights: Int32(cleanPost.highlights), shadows: Int32(cleanPost.shadows),
                  whites: Int32(cleanPost.whites), blacks: Int32(cleanPost.blacks), curve: Int32(cleanPost.curve),
                  edgeId: "", edgeIntensity: 0, edgePosition: 0, edgeSeed: 0)
                let root = runtime.assetsRoot
                displayJob = try runtime.engineLock.withLock {
                  try IosBridgeKt.prepareJob(
                    engine: runtime.engine, width: Int32(displayW), height: Int32(displayH), film: film.choice,
                    intensity: Int32(cleanPost.strength), grain: emptyGrain, post: post,
                    loadTexture: { path in TextureLoader.load(path: path, root: root) })
                }
              }
            }
          }

          var encoded = PixelBuffer.fileBackedBitmap(count: displayW * displayH * pitch) ?? Data(count: displayW * displayH * pitch)
          encoded.withUnsafeMutableBytes { out in
            if src.is16 {
              let p = out.bindMemory(to: UInt16.self)
              for i in 0..<(displayW * displayH) {
                p[i * 4] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3]) * 65535.0).rounded()))))
                p[i * 4 + 1] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 1]) * 65535.0).rounded()))))
                p[i * 4 + 2] = UInt16(min(65535, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 2]) * 65535.0).rounded()))))
                p[i * 4 + 3] = 65535
              }
            } else {
              let p = out.bindMemory(to: UInt8.self)
              for i in 0..<(displayW * displayH) {
                p[i * 4] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3]) * 255.0).rounded()))))
                p[i * 4 + 1] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 1]) * 255.0).rounded()))))
                p[i * 4 + 2] = UInt8(min(255, max(0, Int((LensBokeh.linearToSRGB(linearSrc.data[i * 3 + 2]) * 255.0).rounded()))))
                p[i * 4 + 3] = 255
              }
            }
          }
          filmInputBytes = encoded

          // Cache domain-tagged DisplayRGB post-bokeh encoded bytes preserving exact 8/16-bit quantization.
          if stageCacheActive, !ticket.isCancelled, !runDisplayPreFilmSR,
             shouldStoreCheckpoint(stage: .stage1PreFilm, frameBytes: encoded.count),
             let s1Key = makeStage1Key(depth: resolvedDepth) {
            let frozenPixels = FrozenPixelData(
              width: w, height: h, is16: src.is16, bytesPerPixel: pitch, data: encoded
            )
            PipelineStageCache.shared.store(
              key: s1Key, payload: .displayEncoded(frozenPixels), expectedEpoch: cacheEpoch
            )
          }
        } else {
          filmInputBytes = rawBytes
        }

        // Stage 3a: Film development into native output color space.
        let dispBand = max(1, min(96, 262144 / max(1, displayW)))
        try measureStage(.film, "PhotoStage.film") {
          try filmInputBytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            for top in stride(from: 0, to: displayH, by: dispBand) {
              try report("film", Double(top) / Double(displayH))
              let rows = min(dispBand, displayH - top)
              let pixels = displayW * rows
              let ptr = UnsafeMutableRawPointer(mutating: input.baseAddress!.advanced(by: top * displayW * pitch))
              try IosBridgeKt.rawTile(
                job: displayJob, input: ptr, inputBytes: Int32(pixels * pitch), channels: 4,
                linear: false, top: Int32(top), rows: Int32(rows), wide: true, preFilm: false,
                dest: f.data.advanced(by: top * displayW * 3), capacity: Int32(pixels * 12))
            }
          }
        }
        stage1DisplayLease?.release()
        stage1DisplayLease = nil
      }

      // Stage 3b: Geometric Perspective Warp.
      if geometry {
        let pose: Pose
        if o.perspective.needsPoseAnalysis {
          if var cached = o.cachedPose {
            cached.focal_length_px = focalLength(f, mm: o.mm)
            pose = cached
          } else {
            pose = try measureStage(.analysis, "PhotoStage.analysis") {
              try report("analysis", 0)
              let solved = try analyze(f, mm: o.mm, fallback: o.fallback)
              o.analyzed?(solved)
              return solved
            }
          }
        } else {
          pose = Pose(focal_length_px: focalLength(f, mm: o.mm))
        }
        resolvedPose = pose
        warp = try Warp(f, pose, o.perspective)
      }

      // When Portrait retouch or export SuperRes is active alongside geometry, materialize the warped frame now
      // so Portrait & SuperRes operate cleanly in post-geometry, post-film perceptual space BEFORE grain & edge.
      if let activeWarp = warp, portraitActive || superResActive {
        f = try measureStage(.geometry, "PhotoStage.geometry") {
          let warpedFrame = try LinearFrame(activeWarp.w, activeWarp.h)
          for y in 0..<activeWarp.h {
            if y % 64 == 0 { try report("geometry", Double(y) / Double(activeWarp.h)) }
            for x in 0..<activeWarp.w {
              let sample = activeWarp.sample(f, x, y)
              warpedFrame[y * activeWarp.w + x] = raw ? transfer(sample, inverse: false) : sample
            }
          }
          return warpedFrame
        }
        warp = nil
      }

      // Publish Stage 2 (post-film / post-materialized-warp) only when portrait runs downstream;
      // otherwise Stage 2 and Stage 3 are identical and we publish only Stage 3.
      if stageCacheActive, canCachePostFilm, portraitActive, warp == nil, !ticket.isCancelled,
         shouldStoreCheckpoint(stage: .stage2PostFilm, frameBytes: f.byteCount),
         let s2Key = makeStage2Key(depth: resolvedDepth, pose: resolvedPose),
         let reservation = PipelineStageCache.shared.reserve(key: s2Key, byteCount: f.byteCount, expectedEpoch: cacheEpoch) {
        if let frozen = try? f.snapshot() {
          PipelineStageCache.shared.commit(reservation, payload: .postFilmEncoded(frozen))
        } else {
          reservation.cancel()
        }
      }
    }

    // Stage 4: Portrait Retouch & Skeleton Body Slimming (AFTER film dev/geometry, BEFORE SuperRes & grain).
    if runPortrait {
      let geoKey = PortraitGeometryKey(width: f.w, height: f.h, perspective: o.perspective)
      let analysis: PortraitFaceAnalysis = try measureStage(.portraitDetect, "PhotoStage.portrait_detect") {
        if let cached = o.cachedPortraitAnalysis, cached.geometryKey == geoKey {
          let upgraded = PortraitRetouch.upgradePersonMaskIfNeeded(
            cached, frame: f, config: o.portrait, interactive: o.interactiveQuality
          )
          if upgraded.personMask?.isAccurate != cached.personMask?.isAccurate {
            o.onPortraitAnalyzed?(upgraded)
          }
          return upgraded
        } else {
          try report("portrait_detect", 0)
          let detected = PortraitRetouch.detectFaces(
            in: f, geometryKey: geoKey, interactive: o.interactiveQuality
          )
          o.onPortraitAnalyzed?(detected)
          try report("portrait_detect", 1)
          return detected
        }
      }
      resolvedPortraitAnalysis = analysis
      if !analysis.faces.isEmpty || (!analysis.bodies.isEmpty && o.portrait.hasBodyWork) || !o.portrait.blemishSpots.isEmpty {
        f = try measureStage(.portrait, "PhotoStage.portrait") {
          try PortraitRetouch.apply(
            f,
            config: o.portrait,
            analysis: analysis,
            interactive: o.interactiveQuality,
            progress: { try report("portrait", $0) }
          )
        }
      }
    }

    // Publish Stage 3 (pre-output: before grain & edge light leak) when not on deferred-warp path.
    if stageCacheActive, canCachePostFilm, warp == nil, restoredStage != .stage3PreOutput,
       !ticket.isCancelled,
       shouldStoreCheckpoint(stage: .stage3PreOutput, frameBytes: f.byteCount),
       let s3Key = makeStage3Key(depth: resolvedDepth, pose: resolvedPose, analysis: resolvedPortraitAnalysis),
       let reservation = PipelineStageCache.shared.reserve(key: s3Key, byteCount: f.byteCount, expectedEpoch: cacheEpoch) {
      if let frozen = try? f.snapshot() {
        PipelineStageCache.shared.commit(reservation, payload: .postFilmEncoded(frozen))
      } else {
        reservation.cancel()
      }
    }

    // Stage 4.5 (Cropped export fallback): When geometry/crop is active, run SuperRes on the cropped frame
    // BEFORE grain & edge so heavily cropped photos benefit from full 2×/4× upscaling within the 50MP cap.
    if superResActive && geometry {
      f = try measureStage(.superRes, "PhotoStage.super_res") {
        try SuperRes.apply(
          f,
          config: o.superRes,
          isLinearSpace: false,
          interactive: interactive,
          progress: { try report("super_res", $0) }
        )
      }
    }

    // Stage 5: Film Grain + Edge Light Leak (always sits naturally above skin, optical bokeh & 50MP super-res).
    let width = warp?.w ?? f.w
    let height = warp?.h ?? f.h
    let result = try measureStage(.output, "PhotoStage.output") {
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
      var outputData = PixelBuffer.fileBackedBitmap(count: size) ?? Data(count: size)
      try outputData.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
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
      return outputData
    }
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
    let edge = previewEdge.map { max(16, $0) } ?? Int.max
    return await run(
      priority: previewEdge == nil ? .export : .preview, key: key, runtime: runtime, film: film,
      look: look,
      options: config,
      input: { try source.makeBuffer(maxEdge: edge, runtime: runtime, pipeline: .original, indigoMode: indigoMode) },
      finish: { $0 })
  }
}
