import CoreGraphics
import Foundation
import Metal
import Vision
import simd

/// Geometry fingerprint so cached Vision face landmarks stay valid across color/portrait/bokeh edits
/// and automatically invalidate if the user changes rotation, crop, or perspective warp.
struct PortraitGeometryKey: Equatable, Sendable {
  let width: Int
  let height: Int
  let perspectiveHash: Int

  init(width: Int, height: Int, perspective: PerspectiveConfig) {
    self.width = width
    self.height = height
    var hasher = Hasher()
    hasher.combine(perspective.mode.rawValue)
    hasher.combine(Int((perspective.strength * 1000).rounded()))
    hasher.combine(perspective.manual_pitch.map { Int(($0 * 100).rounded()) })
    hasher.combine(perspective.manual_roll.map { Int(($0 * 100).rounded()) })
    hasher.combine(perspective.manual_yaw.map { Int(($0 * 100).rounded()) })
    hasher.combine(Int((perspective.rotation_deg * 100).rounded()))
    hasher.combine(perspective.quarter_turns)
    hasher.combine(perspective.auto_crop)
    hasher.combine(perspective.aspect.map { Int(($0 * 1000).rounded()) })
    hasher.combine(Int((perspective.zoom * 1000).rounded()))
    hasher.combine(Int((perspective.pan_x * 1000).rounded()))
    hasher.combine(Int((perspective.pan_y * 1000).rounded()))
    self.perspectiveHash = hasher.finalize()
  }
}

/// Normalized [0, 1] top-left facial landmark geometry for a single detected face.
struct PortraitFaceGeometry: Sendable {
  let bounds: CGRect
  let faceContour: [SIMD2<Float>]
  let leftEye: [SIMD2<Float>]
  let rightEye: [SIMD2<Float>]
  let leftPupil: SIMD2<Float>?
  let rightPupil: SIMD2<Float>?
  let leftEyebrow: [SIMD2<Float>]
  let rightEyebrow: [SIMD2<Float>]
  let outerLips: [SIMD2<Float>]
  let innerLips: [SIMD2<Float>]
  let nose: [SIMD2<Float>]
  let noseCrest: [SIMD2<Float>]
  let rollAngle: Float
}

/// Cached Vision detection result stored on `Photo`.
struct PortraitFaceAnalysis: Sendable {
  let faces: [PortraitFaceGeometry]
  let geometryKey: PortraitGeometryKey

  var faceCount: Int { faces.count }
}

enum PortraitRetouch {
  private struct SlimPointGPU {
    var anchor: SIMD2<Float>
    var delta: SIMD2<Float>
    var radius: Float
    var aspect: Float
    var pad: SIMD2<Float> = .zero
  }

  private struct UniformsGPU {
    var tileWidth: UInt32
    var tileHeight: UInt32
    var fullWidth: UInt32
    var fullHeight: UInt32
    var tileTop: Int32
    var srcTop: Int32
    var srcHeight: UInt32
    var slimCount: UInt32
    var smooth: Float
    var texture: Float
    var skinTone: Float
    var darkCircles: Float
    var smileLines: Float
    var eyeBrighten: Float
    var teethWhiten: Float
    var filterRadiusPx: Float
    var sigmaColor: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var pad2: Float = 0
  }

  private final class GPUState: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let retouchPipeline: MTLComputePipelineState
    let slimPipeline: MTLComputePipelineState?

    init?() {
      guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(),
            let lib = (try? device.makeDefaultLibrary(bundle: .main)) ?? device.makeDefaultLibrary(),
            let retouchFn = lib.makeFunction(name: "cxoPortraitRetouch"),
            let retouchPipeline = try? device.makeComputePipelineState(function: retouchFn)
      else { return nil }
      self.device = device
      self.queue = queue
      self.retouchPipeline = retouchPipeline
      self.slimPipeline = lib.makeFunction(name: "cxoPortraitSlim").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
    }
  }

  private static let gpuState = GPUState()

  // MARK: - Vision Multi-Face Landmark Detection

  static func detectFaces(in frame: LinearFrame, geometryKey: PortraitGeometryKey) -> PortraitFaceAnalysis {
    guard let cg = makeDisplayCGImage(from: frame, maxEdge: 1024) else {
      return PortraitFaceAnalysis(faces: [], geometryKey: geometryKey)
    }
    let request = VNDetectFaceLandmarksRequest()
    let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return PortraitFaceAnalysis(faces: [], geometryKey: geometryKey)
    }
    guard let observations = request.results, !observations.isEmpty else {
      return PortraitFaceAnalysis(faces: [], geometryKey: geometryKey)
    }

    let faces: [PortraitFaceGeometry] = observations.compactMap { obs in
      let bb = obs.boundingBox
      guard bb.width > 0.015, bb.height > 0.015 else { return nil }

      func convert(_ region: VNFaceLandmarkRegion2D?) -> [SIMD2<Float>] {
        guard let region, region.pointCount > 0 else { return [] }
        return region.normalizedPoints.map { pt in
          let nx = Float(bb.minX + pt.x * bb.width)
          let ny = Float(1.0 - (bb.minY + pt.y * bb.height))
          return SIMD2<Float>(min(1, max(0, nx)), min(1, max(0, ny)))
        }
      }

      let lm = obs.landmarks
      let boundsTopLeft = CGRect(
        x: bb.minX,
        y: 1.0 - bb.maxY,
        width: bb.width,
        height: bb.height
      )
      let roll = obs.roll?.floatValue ?? 0
      return PortraitFaceGeometry(
        bounds: boundsTopLeft,
        faceContour: convert(lm?.faceContour),
        leftEye: convert(lm?.leftEye),
        rightEye: convert(lm?.rightEye),
        leftPupil: convert(lm?.leftPupil).first,
        rightPupil: convert(lm?.rightPupil).first,
        leftEyebrow: convert(lm?.leftEyebrow),
        rightEyebrow: convert(lm?.rightEyebrow),
        outerLips: convert(lm?.outerLips),
        innerLips: convert(lm?.innerLips),
        nose: convert(lm?.nose),
        noseCrest: convert(lm?.noseCrest),
        rollAngle: roll
      )
    }
    return PortraitFaceAnalysis(faces: faces, geometryKey: geometryKey)
  }

  /// Fast downscaled sRGB CGImage from display-referred float3 LinearFrame for Vision analysis.
  private static func makeDisplayCGImage(from frame: LinearFrame, maxEdge: Int) -> CGImage? {
    let longest = max(frame.w, frame.h)
    guard longest > 0 else { return nil }
    let scale = min(1.0, Double(maxEdge) / Double(longest))
    let tw = max(16, Int((Double(frame.w) * scale).rounded()))
    let th = max(16, Int((Double(frame.h) * scale).rounded()))
    var rgba = Data(count: tw * th * 4)
    rgba.withUnsafeMutableBytes { dstRaw in
      let dst = dstRaw.bindMemory(to: UInt8.self)
      for y in 0..<th {
        let sy = min(frame.h - 1, Int((Double(y) + 0.5) / scale))
        for x in 0..<tw {
          let sx = min(frame.w - 1, Int((Double(x) + 0.5) / scale))
          let v = frame[sy * frame.w + sx]
          let o = (y * tw + x) * 4
          dst[o] = UInt8(min(255, max(0, Int((v.x * 255).rounded()))))
          dst[o + 1] = UInt8(min(255, max(0, Int((v.y * 255).rounded()))))
          dst[o + 2] = UInt8(min(255, max(0, Int((v.z * 255).rounded()))))
          dst[o + 3] = 255
        }
      }
    }
    guard let provider = CGDataProvider(data: rgba as CFData),
          let cs = CGColorSpace(name: CGColorSpace.sRGB)
    else { return nil }
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
    return CGImage(
      width: tw, height: th, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tw * 4,
      space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )
  }

  // MARK: - Main Retouch Pipeline (Runs after film development & geometry, before film grain)

  static func apply(
    _ frame: LinearFrame,
    config: PortraitConfig,
    analysis: PortraitFaceAnalysis,
    progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    guard config.isActive, !analysis.faces.isEmpty else { return frame }
    guard let state = gpuState else { return frame }

    try progress(0.05)

    // Rasterize compact 512px RGBA8 facial protection & regional masks once per render.
    let maskScale = min(1.0, 512.0 / Double(max(frame.w, frame.h)))
    let mw = max(64, Int((Double(frame.w) * maskScale).rounded()))
    let mh = max(64, Int((Double(frame.h) * maskScale).rounded()))
    let (maskABytes, maskBBytes) = buildMasks(faces: analysis.faces, width: mw, height: mh)

    guard let maskATex = makeRGBA8Texture(device: state.device, width: mw, height: mh, bytes: maskABytes),
          let maskBTex = makeRGBA8Texture(device: state.device, width: mw, height: mh, bytes: maskBBytes)
    else { return frame }

    let slimPoints = buildSlimPoints(faces: analysis.faces, config: config, width: frame.w, height: frame.h)
    let useSlim = !slimPoints.isEmpty && state.slimPipeline != nil

    // Compute bilateral filter radius scaled to the median detected face width for resolution independence.
    let avgFaceWidth = analysis.faces.map { Float($0.bounds.width) }.reduce(0, +) / Float(analysis.faces.count)
    let facePx = max(32.0, avgFaceWidth * Float(frame.w))
    let filterRadiusPx = min(22.0, max(2.5, facePx * 0.028))
    let pad = Int(ceil(filterRadiusPx)) + (useSlim ? Int(ceil(facePx * 0.05)) + 6 : 4)
    let tileH = min(frame.h, 1024)

    var slimBuffer: MTLBuffer? = nil
    if useSlim {
      slimBuffer = slimPoints.withUnsafeBytes { raw in
        state.device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
      }
    }

    let dst = try LinearFrame(frame.w, frame.h)
    var rowUpload = [Float](repeating: 0, count: frame.w * (tileH + pad * 2) * 4)
    var rowDownload = [Float](repeating: 0, count: frame.w * tileH * 4)

    let totalTiles = (frame.h + tileH - 1) / tileH
    var tileIdx = 0

    for tileTop in stride(from: 0, to: frame.h, by: tileH) {
      try progress(0.1 + 0.85 * Double(tileIdx) / Double(max(1, totalTiles)))
      let curH = min(tileH, frame.h - tileTop)
      let srcTop = max(0, tileTop - pad)
      let srcBot = min(frame.h, tileTop + curH + pad)
      let srcH = srcBot - srcTop

      try autoreleasepool {
        // Upload RGBA32F slice from packed float3 LinearFrame.
        for y in 0..<srcH {
          let srcRow = (srcTop + y) * frame.w * 3
          let dstRow = y * frame.w * 4
          for x in 0..<frame.w {
            rowUpload[dstRow + x * 4] = frame.data[srcRow + x * 3]
            rowUpload[dstRow + x * 4 + 1] = frame.data[srcRow + x * 3 + 1]
            rowUpload[dstRow + x * 4 + 2] = frame.data[srcRow + x * 3 + 2]
            rowUpload[dstRow + x * 4 + 3] = 1
          }
        }

        guard let srcTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: srcH, usage: [.shaderRead]),
              let dstTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: curH, usage: [.shaderWrite])
        else { throw HookError.storage }

        rowUpload.withUnsafeBytes { raw in
          srcTex.replace(
            region: MTLRegionMake2D(0, 0, frame.w, srcH),
            mipmapLevel: 0,
            withBytes: raw.baseAddress!,
            bytesPerRow: frame.w * 16
          )
        }

        var retouchInputTex = srcTex
        var warpedTex: MTLTexture? = nil
        if useSlim, let slimPipe = state.slimPipeline, let slimBuffer {
          guard let wTex = makeRGBA32FTexture(
            device: state.device, width: frame.w, height: srcH, usage: [.shaderRead, .shaderWrite]
          ) else { throw HookError.storage }
          warpedTex = wTex
          retouchInputTex = wTex

          var slimUniforms = UniformsGPU(
            tileWidth: UInt32(frame.w),
            tileHeight: UInt32(curH),
            fullWidth: UInt32(frame.w),
            fullHeight: UInt32(frame.h),
            tileTop: Int32(tileTop),
            srcTop: Int32(srcTop),
            srcHeight: UInt32(srcH),
            slimCount: UInt32(slimPoints.count),
            smooth: config.smooth,
            texture: config.texture,
            skinTone: config.skinTone,
            darkCircles: config.darkCircles,
            smileLines: config.smileLines,
            eyeBrighten: config.eyeBrighten,
            teethWhiten: config.teethWhiten,
            filterRadiusPx: filterRadiusPx,
            sigmaColor: 0.13
          )

          guard let cmd = state.queue.makeCommandBuffer(),
                let enc = cmd.makeComputeCommandEncoder()
          else { throw HookError.storage }
          enc.setComputePipelineState(slimPipe)
          enc.setTexture(srcTex, index: 0)
          enc.setTexture(maskBTex, index: 1)
          enc.setTexture(wTex, index: 2)
          enc.setBytes(&slimUniforms, length: MemoryLayout<UniformsGPU>.stride, index: 0)
          enc.setBuffer(slimBuffer, offset: 0, index: 1)
          let tw = slimPipe.threadExecutionWidth
          let th = max(1, slimPipe.maxTotalThreadsPerThreadgroup / tw)
          enc.dispatchThreads(MTLSize(width: frame.w, height: srcH, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
          enc.endEncoding()
          cmd.commit()
          cmd.waitUntilCompleted()
          guard cmd.status == .completed else { throw HookError.storage }
        }

        var uniforms = UniformsGPU(
          tileWidth: UInt32(frame.w),
          tileHeight: UInt32(curH),
          fullWidth: UInt32(frame.w),
          fullHeight: UInt32(frame.h),
          tileTop: Int32(tileTop),
          srcTop: Int32(srcTop),
          srcHeight: UInt32(srcH),
          slimCount: 0,
          smooth: min(1, max(0, config.smooth)),
          texture: min(1, max(0, config.texture)),
          skinTone: min(1, max(-1, config.skinTone)),
          darkCircles: min(1, max(0, config.darkCircles)),
          smileLines: min(1, max(0, config.smileLines)),
          eyeBrighten: min(1, max(0, config.eyeBrighten)),
          teethWhiten: min(1, max(0, config.teethWhiten)),
          filterRadiusPx: filterRadiusPx,
          sigmaColor: 0.13
        )

        guard let cmd = state.queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder()
        else { throw HookError.storage }
        enc.setComputePipelineState(state.retouchPipeline)
        enc.setTexture(retouchInputTex, index: 0)
        enc.setTexture(maskATex, index: 1)
        enc.setTexture(maskBTex, index: 2)
        enc.setTexture(dstTex, index: 3)
        enc.setBytes(&uniforms, length: MemoryLayout<UniformsGPU>.stride, index: 0)
        let tw = state.retouchPipeline.threadExecutionWidth
        let th = max(1, state.retouchPipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: frame.w, height: curH, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw HookError.storage }
        _ = warpedTex

        rowDownload.withUnsafeMutableBytes { raw in
          dstTex.getBytes(
            raw.baseAddress!,
            bytesPerRow: frame.w * 16,
            from: MTLRegionMake2D(0, 0, frame.w, curH),
            mipmapLevel: 0
          )
        }

        for y in 0..<curH {
          let srcRow = y * frame.w * 4
          let dstRow = (tileTop + y) * frame.w * 3
          for x in 0..<frame.w {
            dst.data[dstRow + x * 3] = rowDownload[srcRow + x * 4]
            dst.data[dstRow + x * 3 + 1] = rowDownload[srcRow + x * 4 + 1]
            dst.data[dstRow + x * 3 + 2] = rowDownload[srcRow + x * 4 + 2]
          }
        }
      }
      tileIdx += 1
    }

    try progress(1.0)
    return dst
  }

  // MARK: - Facial Mask Rasterization (CoreGraphics + Separable Feathering)

  /// Builds two RGBA8 mask buffers at compact resolution:
  /// - maskA: R = skin (with strict eye/brow/lip/nostril exclusion), G = under-eye dark circles, B = smile lines, A = eye iris
  /// - maskB: R = teeth, G = eye sclera, B = interior cheek slim guard, A = 0
  private static func buildMasks(faces: [PortraitFaceGeometry], width w: Int, height h: Int) -> ([UInt8], [UInt8]) {
    let count = w * h
    var skin = [UInt8](repeating: 0, count: count)
    var darkCircles = [UInt8](repeating: 0, count: count)
    var smileLines = [UInt8](repeating: 0, count: count)
    var iris = [UInt8](repeating: 0, count: count)
    var teeth = [UInt8](repeating: 0, count: count)
    var sclera = [UInt8](repeating: 0, count: count)
    var slimGuard = [UInt8](repeating: 0, count: count)

    func renderGray(_ draw: (CGContext) -> Void) -> [UInt8] {
      var plane = [UInt8](repeating: 0, count: count)
      let cs = CGColorSpaceCreateDeviceGray()
      plane.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
          data: raw.baseAddress,
          width: w, height: h,
          bitsPerComponent: 8, bytesPerRow: w,
          space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return }
        // Flip to top-left origin so normalized top-left coordinates map directly.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        draw(ctx)
      }
      return plane
    }

    func toCG(_ pts: [SIMD2<Float>]) -> [CGPoint] {
      pts.map { CGPoint(x: CGFloat($0.x) * CGFloat(w), y: CGFloat($0.y) * CGFloat(h)) }
    }

    func addPolygon(_ ctx: CGContext, _ pts: [CGPoint], close: Bool = true) {
      guard let first = pts.first, pts.count >= 2 else { return }
      ctx.beginPath()
      ctx.move(to: first)
      for p in pts.dropFirst() { ctx.addLine(to: p) }
      if close { ctx.closePath() }
    }

    // 1. Skin mask with extended forehead and strict cutouts for eyes/lashes, eyebrows, lips, nostrils.
    let rawSkin = renderGray { ctx in
      for face in faces {
        let fw = CGFloat(face.bounds.width) * CGFloat(w)
        let fh = CGFloat(face.bounds.height) * CGFloat(h)
        ctx.setFillColor(gray: 1, alpha: 1)

        if face.faceContour.count >= 5 {
          var contour = toCG(face.faceContour)
          // Close forehead smoothly above the eyebrows using the face bounding box top.
          if let first = contour.first, let last = contour.last {
            let foreheadY = max(0, CGFloat(face.bounds.minY) * CGFloat(h) - fh * 0.14)
            let midX = (first.x + last.x) * 0.5
            let leftTop = CGPoint(x: last.x + (first.x - last.x) * 0.18, y: foreheadY + fh * 0.04)
            let topMid = CGPoint(x: midX, y: foreheadY)
            let rightTop = CGPoint(x: last.x + (first.x - last.x) * 0.82, y: foreheadY + fh * 0.04)
            contour.append(contentsOf: [leftTop, topMid, rightTop])
          }
          addPolygon(ctx, contour)
          ctx.fillPath()
        } else {
          let rect = CGRect(
            x: CGFloat(face.bounds.minX) * CGFloat(w),
            y: CGFloat(face.bounds.minY) * CGFloat(h) - fh * 0.10,
            width: fw,
            height: fh * 1.08
          )
          ctx.fillEllipse(in: rect)
        }

        // Strict exclusion: eyes (expanded for eyelashes), eyebrows, lips, nostrils.
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        let eyeStroke = max(2.0, fw * 0.048)
        for eye in [face.leftEye, face.rightEye] where eye.count >= 3 {
          let pts = toCG(eye)
          addPolygon(ctx, pts)
          ctx.fillPath()
          addPolygon(ctx, pts)
          ctx.setLineWidth(eyeStroke)
          ctx.strokePath()
        }

        let browStroke = max(2.0, fw * 0.055)
        for brow in [face.leftEyebrow, face.rightEyebrow] where brow.count >= 2 {
          let pts = toCG(brow)
          addPolygon(ctx, pts, close: false)
          ctx.setLineWidth(browStroke)
          ctx.strokePath()
        }

        if face.outerLips.count >= 3 {
          let pts = toCG(face.outerLips)
          addPolygon(ctx, pts)
          ctx.fillPath()
          addPolygon(ctx, pts)
          ctx.setLineWidth(max(1.5, fw * 0.028))
          ctx.strokePath()
        }

        if face.nose.count >= 3 {
          // Protect nostril rim & nose base edge so nose contour stays crisp.
          let pts = toCG(face.nose)
          addPolygon(ctx, pts, close: false)
          ctx.setLineWidth(max(1.5, fw * 0.03))
          ctx.strokePath()
        }
      }
    }
    let avgFaceW = faces.map { CGFloat($0.bounds.width) * CGFloat(w) }.reduce(0, +) / CGFloat(max(1, faces.count))
    let skinBlur = max(2, min(14, Int((avgFaceW * 0.045).rounded())))
    skin = boxBlur(rawSkin, width: w, height: h, radius: skinBlur)

    // Hard secondary protection cut on eyes/lips so feathering never bleeds blur onto eyelashes or lip borders.
    let featureProtect = renderGray { ctx in
      ctx.setFillColor(gray: 1, alpha: 1)
      ctx.setStrokeColor(gray: 1, alpha: 1)
      ctx.setLineJoin(.round)
      ctx.setLineCap(.round)
      for face in faces {
        let fw = CGFloat(face.bounds.width) * CGFloat(w)
        for eye in [face.leftEye, face.rightEye] where eye.count >= 3 {
          let pts = toCG(eye)
          addPolygon(ctx, pts); ctx.fillPath()
          addPolygon(ctx, pts); ctx.setLineWidth(max(1.5, fw * 0.024)); ctx.strokePath()
        }
        if face.outerLips.count >= 3 {
          let pts = toCG(face.outerLips)
          addPolygon(ctx, pts); ctx.fillPath()
        }
      }
    }
    let protectBlur = boxBlur(featureProtect, width: w, height: h, radius: max(1, skinBlur / 3))
    for i in 0..<count {
      let keep = 255 - Int(protectBlur[i])
      skin[i] = UInt8((Int(skin[i]) * keep) / 255)
    }

    // 2. Under-eye dark circle tear-trough feathered bands (leaves immediate under-lash 卧蚕 strip intact).
    let rawDark = renderGray { ctx in
      ctx.setStrokeColor(gray: 1, alpha: 1)
      ctx.setLineCap(.round)
      for face in faces {
        for eye in [face.leftEye, face.rightEye] where eye.count >= 4 {
          let pts = toCG(eye)
          let minX = pts.map(\.x).min() ?? 0
          let maxX = pts.map(\.x).max() ?? 0
          let minY = pts.map(\.y).min() ?? 0
          let maxY = pts.map(\.y).max() ?? 0
          let ew = max(4, maxX - minX)
          let eh = max(3, maxY - minY)
          // Position curved arc below the lower eyelid + aegyo-sal ridge.
          let drop = eh * 0.72 + ew * 0.14
          let p0 = CGPoint(x: minX + ew * 0.08, y: maxY + drop * 0.62)
          let p1 = CGPoint(x: (minX + maxX) * 0.5, y: maxY + drop)
          let p2 = CGPoint(x: maxX - ew * 0.08, y: maxY + drop * 0.58)
          ctx.beginPath()
          ctx.move(to: p0)
          ctx.addQuadCurve(to: p2, control: p1)
          ctx.setLineWidth(max(2.0, ew * 0.24))
          ctx.strokePath()
        }
      }
    }
    darkCircles = boxBlur(rawDark, width: w, height: h, radius: max(2, min(12, Int((avgFaceW * 0.042).rounded()))))
    for i in 0..<count {
      darkCircles[i] = UInt8((Int(darkCircles[i]) * (255 - Int(protectBlur[i]))) / 255)
    }

    // 3. Nasolabial smile line capsules (nose wings down to outer mouth corners).
    let rawSmile = renderGray { ctx in
      ctx.setStrokeColor(gray: 1, alpha: 1)
      ctx.setLineCap(.round)
      for face in faces {
        guard !face.nose.isEmpty, face.outerLips.count >= 4 else { continue }
        let fw = CGFloat(face.bounds.width) * CGFloat(w)
        let nosePts = toCG(face.nose)
        let lipPts = toCG(face.outerLips)
        guard let noseL = nosePts.min(by: { $0.x < $1.x }),
              let noseR = nosePts.max(by: { $0.x < $1.x }),
              let lipL = lipPts.min(by: { $0.x < $1.x }),
              let lipR = lipPts.max(by: { $0.x < $1.x })
        else { continue }
        let lw = max(2.0, fw * 0.055)
        ctx.setLineWidth(lw)
        // Left nasolabial fold (slightly outboard of nose wing toward mouth corner).
        ctx.beginPath()
        ctx.move(to: CGPoint(x: noseL.x - fw * 0.025, y: noseL.y + fw * 0.01))
        ctx.addLine(to: CGPoint(x: lipL.x - fw * 0.035, y: lipL.y + fw * 0.02))
        ctx.strokePath()
        // Right nasolabial fold.
        ctx.beginPath()
        ctx.move(to: CGPoint(x: noseR.x + fw * 0.025, y: noseR.y + fw * 0.01))
        ctx.addLine(to: CGPoint(x: lipR.x + fw * 0.035, y: lipR.y + fw * 0.02))
        ctx.strokePath()
      }
    }
    smileLines = boxBlur(rawSmile, width: w, height: h, radius: max(2, min(10, Int((avgFaceW * 0.035).rounded()))))
    for i in 0..<count {
      smileLines[i] = UInt8((Int(smileLines[i]) * (255 - Int(protectBlur[i]))) / 255)
    }

    // 4. Eye iris & sclera masks.
    let rawIris = renderGray { ctx in
      ctx.setFillColor(gray: 1, alpha: 1)
      for face in faces {
        let pairs: [([SIMD2<Float>], SIMD2<Float>?)] = [
          (face.leftEye, face.leftPupil),
          (face.rightEye, face.rightPupil)
        ]
        for (eye, pupil) in pairs where eye.count >= 3 {
          let pts = toCG(eye)
          let minX = pts.map(\.x).min() ?? 0
          let maxX = pts.map(\.x).max() ?? 0
          let ew = max(3, maxX - minX)
          let center: CGPoint
          if let pupil {
            center = CGPoint(x: CGFloat(pupil.x) * CGFloat(w), y: CGFloat(pupil.y) * CGFloat(h))
          } else {
            let cx = pts.map(\.x).reduce(0, +) / CGFloat(pts.count)
            let cy = pts.map(\.y).reduce(0, +) / CGFloat(pts.count)
            center = CGPoint(x: cx, y: cy)
          }
          ctx.saveGState()
          addPolygon(ctx, pts)
          ctx.clip()
          let r = ew * 0.27
          ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
          ctx.restoreGState()
        }
      }
    }
    iris = boxBlur(rawIris, width: w, height: h, radius: 1)

    let rawEyeFill = renderGray { ctx in
      ctx.setFillColor(gray: 1, alpha: 1)
      for face in faces {
        for eye in [face.leftEye, face.rightEye] where eye.count >= 3 {
          addPolygon(ctx, toCG(eye))
          ctx.fillPath()
        }
      }
    }
    let eyeFillSoft = boxBlur(rawEyeFill, width: w, height: h, radius: 1)
    for i in 0..<count {
      sclera[i] = UInt8(max(0, Int(eyeFillSoft[i]) - Int(iris[i])))
    }

    // 5. Open-mouth teeth region.
    let rawTeeth = renderGray { ctx in
      ctx.setFillColor(gray: 1, alpha: 1)
      for face in faces where face.innerLips.count >= 4 {
        let pts = toCG(face.innerLips)
        let minY = pts.map(\.y).min() ?? 0
        let maxY = pts.map(\.y).max() ?? 0
        let fh = CGFloat(face.bounds.height) * CGFloat(h)
        // Only activate when mouth is noticeably open.
        if (maxY - minY) > max(2.0, fh * 0.03) {
          addPolygon(ctx, pts)
          ctx.fillPath()
        }
      }
    }
    teeth = boxBlur(rawTeeth, width: w, height: h, radius: 1)

    // 6. Cheek/jaw interior slim guard (prevents background straight lines outside the face from bending).
    let rawSlim = renderGray { ctx in
      ctx.setFillColor(gray: 1, alpha: 1)
      for face in faces {
        let fw = CGFloat(face.bounds.width) * CGFloat(w)
        let fh = CGFloat(face.bounds.height) * CGFloat(h)
        if face.faceContour.count >= 5 {
          let pts = toCG(face.faceContour)
          addPolygon(ctx, pts)
          ctx.fillPath()
        } else {
          ctx.fillEllipse(in: CGRect(
            x: CGFloat(face.bounds.minX) * CGFloat(w),
            y: CGFloat(face.bounds.minY) * CGFloat(h),
            width: fw, height: fh
          ))
        }
      }
    }
    slimGuard = boxBlur(rawSlim, width: w, height: h, radius: max(3, min(14, Int((avgFaceW * 0.05).rounded()))))

    var maskA = [UInt8](repeating: 0, count: count * 4)
    var maskB = [UInt8](repeating: 0, count: count * 4)
    for i in 0..<count {
      let o = i * 4
      maskA[o] = skin[i]
      maskA[o + 1] = darkCircles[i]
      maskA[o + 2] = smileLines[i]
      maskA[o + 3] = iris[i]

      maskB[o] = teeth[i]
      maskB[o + 1] = sclera[i]
      maskB[o + 2] = slimGuard[i]
      maskB[o + 3] = 0
    }
    return (maskA, maskB)
  }

  /// Fast 2-pass separable box blur on a single-channel UInt8 plane.
  private static func boxBlur(_ src: [UInt8], width w: Int, height h: Int, radius r: Int) -> [UInt8] {
    guard r >= 1, w > 1, h > 1 else { return src }
    var temp = [UInt8](repeating: 0, count: w * h)
    var dst = [UInt8](repeating: 0, count: w * h)
    let win = 2 * r + 1

    // Horizontal pass
    for y in 0..<h {
      let row = y * w
      var sum = Int(src[row]) * (r + 1)
      for x in 1...r { sum += Int(src[row + min(w - 1, x)]) }
      for x in 0..<w {
        temp[row + x] = UInt8(min(255, sum / win))
        let addX = min(w - 1, x + r + 1)
        let subX = max(0, x - r)
        sum += Int(src[row + addX]) - Int(src[row + subX])
      }
    }

    // Vertical pass
    for x in 0..<w {
      var sum = Int(temp[x]) * (r + 1)
      for y in 1...r { sum += Int(temp[min(h - 1, y) * w + x]) }
      for y in 0..<h {
        dst[y * w + x] = UInt8(min(255, sum / win))
        let addY = min(h - 1, y + r + 1)
        let subY = max(0, y - r)
        sum += Int(temp[addY * w + x]) - Int(temp[subY * w + x])
      }
    }
    return dst
  }

  /// Builds subtle inward jawline slim control vectors per detected face (capped at faceSlim <= 0.35).
  private static func buildSlimPoints(
    faces: [PortraitFaceGeometry],
    config: PortraitConfig,
    width: Int,
    height: Int
  ) -> [SlimPointGPU] {
    let strength = min(0.35, max(0, config.faceSlim))
    guard strength > 0.001 else { return [] }
    let aspect = Float(width) / max(1, Float(height))
    var out: [SlimPointGPU] = []

    for face in faces.prefix(8) {
      let fw = Float(face.bounds.width)
      let fh = Float(face.bounds.height)
      let cx = Float(face.bounds.midX)
      let cy = Float(face.bounds.midY)
      let maxPush = fw * 0.055 * (strength / 0.35)
      let rad = max(fw * aspect, fh) * 0.34

      // Pick lower-left & lower-right jawline anchors from faceContour when available.
      let leftAnchor: SIMD2<Float>
      let rightAnchor: SIMD2<Float>
      if face.faceContour.count >= 9 {
        let n = face.faceContour.count
        leftAnchor = face.faceContour[max(0, min(n - 1, Int(Double(n) * 0.22)))]
        rightAnchor = face.faceContour[max(0, min(n - 1, Int(Double(n) * 0.78)))]
      } else {
        leftAnchor = SIMD2<Float>(cx - fw * 0.42, cy + fh * 0.18)
        rightAnchor = SIMD2<Float>(cx + fw * 0.42, cy + fh * 0.18)
      }

      let centerLower = SIMD2<Float>(cx, cy + fh * 0.14)
      let dirL = simd_length(centerLower - leftAnchor) > 1e-4 ? simd_normalize(centerLower - leftAnchor) : SIMD2<Float>(1, 0)
      let dirR = simd_length(centerLower - rightAnchor) > 1e-4 ? simd_normalize(centerLower - rightAnchor) : SIMD2<Float>(-1, 0)

      out.append(SlimPointGPU(anchor: leftAnchor, delta: dirL * maxPush, radius: rad, aspect: aspect))
      out.append(SlimPointGPU(anchor: rightAnchor, delta: dirR * maxPush, radius: rad, aspect: aspect))
    }
    return out
  }

  private static func makeRGBA8Texture(device: MTLDevice, width: Int, height: Int, bytes: [UInt8]) -> MTLTexture? {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
    )
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    guard let tex = device.makeTexture(descriptor: desc) else { return nil }
    bytes.withUnsafeBytes { raw in
      tex.replace(
        region: MTLRegionMake2D(0, 0, width, height),
        mipmapLevel: 0,
        withBytes: raw.baseAddress!,
        bytesPerRow: width * 4
      )
    }
    return tex
  }

  private static func makeRGBA32FTexture(device: MTLDevice, width: Int, height: Int, usage: MTLTextureUsage) -> MTLTexture? {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false
    )
    desc.usage = usage
    desc.storageMode = .shared
    return device.makeTexture(descriptor: desc)
  }
}
