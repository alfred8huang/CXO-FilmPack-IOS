import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import simd
#if canImport(UIKit)
import UIKit
#endif

/// Planned output dimensions and pass count for 50MP-capped AI Super-Resolution.
struct SuperResPlan: Equatable, Sendable {
  let inputWidth: Int
  let inputHeight: Int
  let outputWidth: Int
  let outputHeight: Int
  let passes: Int
  let bypassedBecauseAlreadyHighRes: Bool

  var inputPixels: Int { inputWidth * inputHeight }
  var outputPixels: Int { outputWidth * outputHeight }
  var inputMP: Double { Double(inputPixels) / 1_000_000.0 }
  var outputMP: Double { Double(outputPixels) / 1_000_000.0 }
  var needsDownscaleCap: Bool {
    guard passes > 0 else { return false }
    let factor = (passes == 2) ? 4 : 2
    return outputWidth < inputWidth * factor || outputHeight < inputHeight * factor
  }
}

/// Optional external Real-ESRGAN 2× Super-Resolution engine (`Documents/Models/sr_x2_512.mlpackage`).
/// Runs export-only AFTER denoise/film/portrait/bokeh and BEFORE film grain & edge defects,
/// strictly capped at 50,000,000 pixels to prevent iOS Jetsam OOM.
enum SuperRes {
  static let maxSuperResPixels = 50_000_000
  static let modelFileName = "sr_x2_512.mlpackage"

  static var isModelAvailable: Bool {
    ModelSpec.resolve(file: modelFileName) != nil
  }

  /// Computes the 50MP-capped super-resolution plan for a given effective (post-crop) input size:
  /// - >= 50 MP: automatic bypass
  /// - <= 3.1 MP: 2× chained 2× (4× side length), capped <= 50 MP
  /// - <= 12.5 MP: 1× of 2×
  /// - 12.5 MP ~ 50 MP: 1× of 2× tiled SR then aspect-preserving Lanczos-3 scale capped <= 50 MP (even dims)
  static func plan(width: Int, height: Int) -> SuperResPlan {
    let w = max(2, width)
    let h = max(2, height)
    let pixels = w * h

    if pixels >= maxSuperResPixels {
      return SuperResPlan(
        inputWidth: w,
        inputHeight: h,
        outputWidth: w,
        outputHeight: h,
        passes: 0,
        bypassedBecauseAlreadyHighRes: true
      )
    }

    let passes: Int
    if pixels <= 3_100_000 {
      passes = 2
    } else {
      passes = 1
    }

    let rawFactor = (passes == 2) ? 4 : 2
    let rawW = w * rawFactor
    let rawH = h * rawFactor
    let rawPixels = rawW * rawH

    let outW: Int
    let outH: Int
    if rawPixels <= maxSuperResPixels {
      outW = max(2, (rawW / 2) * 2)
      outH = max(2, (rawH / 2) * 2)
    } else {
      let scale = sqrt(Double(maxSuperResPixels) / Double(rawPixels))
      var cw = max(2, Int(floor(Double(rawW) * scale / 2.0)) * 2)
      var ch = max(2, Int(floor(Double(rawH) * scale / 2.0)) * 2)
      while cw * ch > maxSuperResPixels && cw > 2 && ch > 2 {
        if cw >= ch { cw -= 2 } else { ch -= 2 }
      }
      outW = cw
      outH = ch
    }

    return SuperResPlan(
      inputWidth: w,
      inputHeight: h,
      outputWidth: outW,
      outputHeight: outH,
      passes: passes,
      bypassedBecauseAlreadyHighRes: false
    )
  }

  /// Formats predicted dimension change for UI display, e.g. `6000×4000 → 8660×5772 · 50.0 MP`.
  static func formattedSummary(width: Int, height: Int) -> String {
    let p = plan(width: width, height: height)
    if p.bypassedBecauseAlreadyHighRes {
      return "\(p.inputWidth)×\(p.inputHeight) · \(String(format: "%.1f", p.inputMP)) MP（已旁路）"
    }
    return "\(p.inputWidth)×\(p.inputHeight) → \(p.outputWidth)×\(p.outputHeight) · \(String(format: "%.1f", p.outputMP)) MP"
  }

  // MARK: - Lazy Model Cache

  private final class ModelCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedURL: URL?
    private var cachedModel: MLModel?
    private var tempCompiledURL: URL?
    #if canImport(UIKit)
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    init() {
      #if canImport(UIKit)
      memoryWarningObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        self?.invalidate()
      }
      #endif
    }

    deinit {
      #if canImport(UIKit)
      if let memoryWarningObserver {
        NotificationCenter.default.removeObserver(memoryWarningObserver)
      }
      #endif
      if let tempCompiledURL {
        try? FileManager.default.removeItem(at: tempCompiledURL)
      }
    }

    func loadModel() throws -> MLModel? {
      guard let resolved = ModelSpec.resolve(file: SuperRes.modelFileName) else {
        invalidate()
        return nil
      }
      lock.lock()
      if cachedURL == resolved.url, let model = cachedModel {
        lock.unlock()
        return model
      }
      lock.unlock()

      let cfg = MLModelConfiguration()
      cfg.computeUnits = .all
      let compiledURL: URL
      let ownsCompiled: URL?
      if resolved.url.pathExtension.lowercased() == "mlmodelc" {
        compiledURL = resolved.url
        ownsCompiled = nil
      } else {
        let tmp = try MLModel.compileModel(at: resolved.url)
        compiledURL = tmp
        ownsCompiled = tmp
      }
      let model: MLModel
      do {
        model = try MLModel(contentsOf: compiledURL, configuration: cfg)
      } catch {
        if let ownsCompiled { try? FileManager.default.removeItem(at: ownsCompiled) }
        throw error
      }
      lock.lock()
      let oldTemp = tempCompiledURL
      cachedURL = resolved.url
      cachedModel = model
      tempCompiledURL = ownsCompiled
      lock.unlock()
      if let oldTemp, oldTemp != ownsCompiled {
        try? FileManager.default.removeItem(at: oldTemp)
      }
      return model
    }

    func invalidate() {
      lock.lock()
      let oldTemp = tempCompiledURL
      cachedURL = nil
      cachedModel = nil
      tempCompiledURL = nil
      lock.unlock()
      if let oldTemp { try? FileManager.default.removeItem(at: oldTemp) }
    }
  }

  private static let modelCache = ModelCache()

  static func invalidateModelCache() {
    modelCache.invalidate()
  }

  // MARK: - Tiled 2× Super-Resolution Engine

  /// Applies Real-ESRGAN 2× tiled super-resolution with raised-cosine overlap feathering,
  /// Lanczos-3 detail blending (`config.detail`), and strict 50MP output cap.
  static func apply(
    _ frame: LinearFrame,
    config: SuperResConfig,
    interactive: Bool,
    progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    guard !interactive, config.isActive else { return frame }
    let p = plan(width: frame.w, height: frame.h)
    guard !p.bypassedBecauseAlreadyHighRes, p.passes > 0 else { return frame }
    guard let model = try modelCache.loadModel() else { return frame }

    let (tileSize, overlap) = detectTileGeometry(for: model)
    var current = frame

    for passIdx in 0..<p.passes {
      let passStart = Double(passIdx) / Double(p.passes) * 0.88
      let passSpan = (1.0 / Double(p.passes)) * 0.88
      current = try runSingleX2Pass(
        current,
        model: model,
        tileSize: tileSize,
        overlap: overlap,
        progress: { frac in
          try progress(passStart + frac * passSpan)
        }
      )
    }

    // Resample to exact capped target dimensions if needed (12.5MP ~ 50MP or 4× cap).
    var aiResult = current
    if aiResult.w != p.outputWidth || aiResult.h != p.outputHeight {
      try progress(0.90)
      aiResult = try lanczos3Resize(aiResult, targetW: p.outputWidth, targetH: p.outputHeight)
    }

    // Blend AI super-resolution output with traditional high-quality Lanczos-3 upscale via config.detail.
    let detail = min(1.0, max(0.0, config.detail))
    if detail < 0.999 {
      try progress(0.95)
      let lanczosRef = try lanczos3Resize(frame, targetW: p.outputWidth, targetH: p.outputHeight)
      let totalFloats = p.outputWidth * p.outputHeight * 3
      let invDetail = 1.0 - detail
      for i in 0..<totalFloats {
        aiResult.data[i] = min(1.0, max(0.0, lanczosRef.data[i] * invDetail + aiResult.data[i] * detail))
      }
    }

    try progress(1.0)
    return aiResult
  }

  private static func detectTileGeometry(for model: MLModel) -> (tile: Int, overlap: Int) {
    guard let inputDesc = model.modelDescription.inputDescriptionsByName.first?.value else {
      return (512, 32)
    }
    var detected = 512
    if let constraint = inputDesc.multiArrayConstraint {
      let shape = constraint.shape.map(\.intValue)
      if shape.count == 4, shape[2] > 0, shape[2] == shape[3] {
        detected = shape[2]
      }
    } else if let imgConstraint = inputDesc.imageConstraint,
              imgConstraint.pixelsWide > 0,
              imgConstraint.pixelsWide == imgConstraint.pixelsHigh {
      detected = imgConstraint.pixelsWide
    }
    let overlap = (detected <= 256) ? 24 : 32
    return (detected, overlap)
  }

  /// Computes tile start offsets and separable Raised-Cosine weights matching `Noise.axis`.
  private static func tileAxis(length: Int, tile: Int, overlap: Int) -> ([Int], [Float], [Float]) {
    let step = max(32, tile - overlap * 2)
    var starts: [Int] = []
    if length <= tile {
      starts = [0]
    } else {
      var s = -overlap
      while s < length - overlap {
        starts.append(s)
        if s + tile >= length + overlap { break }
        s += step
      }
      if starts.isEmpty { starts = [0] }
    }

    let outLen = length * 2
    let outTile = tile * 2
    let win = (0..<outTile).map { i -> Float in
      let t = sinf(.pi * (Float(i) + 0.5) / Float(outTile))
      return max(1e-5, t * t)
    }
    var sums = [Float](repeating: 0, count: outLen)
    for a in starts {
      let oa = a * 2
      for i in max(0, oa)..<min(outLen, oa + outTile) {
        sums[i] += win[i - oa]
      }
    }
    return (starts, win, sums)
  }

  private static func runSingleX2Pass(
    _ src: LinearFrame,
    model: MLModel,
    tileSize: Int,
    overlap: Int,
    progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    guard let inputDesc = model.modelDescription.inputDescriptionsByName.first else {
      throw HookError.shape
    }
    let inputName = inputDesc.key
    let outW = src.w * 2
    let outH = src.h * 2
    let dst = try LinearFrame(outW, outH)

    let (xs, win, wx) = tileAxis(length: src.w, tile: tileSize, overlap: overlap)
    let (ys, _, wy) = tileAxis(length: src.h, tile: tileSize, overlap: overlap)
    let outTile = tileSize * 2
    let totalTiles = max(1, xs.count * ys.count)
    var doneTiles = 0

    for ty in ys {
      for tx in xs {
        try progress(Double(doneTiles) / Double(totalTiles))
        try autoreleasepool {
          let outTileRGB = try inferTileX2(
            src: src,
            originX: tx,
            originY: ty,
            tileSize: tileSize,
            inputName: inputName,
            inputType: inputDesc.value.type,
            model: model
          )
          let ox = tx * 2
          let oy = ty * 2
          let yStart = max(0, oy)
          let yEnd = min(outH, oy + outTile)
          let xStart = max(0, ox)
          let xEnd = min(outW, ox + outTile)
          for j in yStart..<yEnd {
            let wyVal = win[j - oy] / max(1e-6, wy[j])
            let dstRow = j * outW
            let tileRow = (j - oy) * outTile
            for i in xStart..<xEnd {
              let w = (win[i - ox] / max(1e-6, wx[i])) * wyVal
              let tIdx = (tileRow + (i - ox)) * 3
              let dIdx = (dstRow + i) * 3
              dst.data[dIdx] += outTileRGB[tIdx] * w
              dst.data[dIdx + 1] += outTileRGB[tIdx + 1] * w
              dst.data[dIdx + 2] += outTileRGB[tIdx + 2] * w
            }
          }
        }
        doneTiles += 1
      }
    }

    // Clamp final accumulated output cleanly to [0, 1].
    let totalFloats = outW * outH * 3
    for i in 0..<totalFloats {
      dst.data[i] = min(1.0, max(0.0, dst.data[i]))
    }
    return dst
  }

  /// Runs one tile through `sr_x2_512.mlpackage` (supports MLMultiArray and CVPixelBuffer I/O).
  /// Returns HWC float RGB [0, 1] of size `(tileSize * 2) * (tileSize * 2) * 3`.
  private static func inferTileX2(
    src: LinearFrame,
    originX: Int,
    originY: Int,
    tileSize: Int,
    inputName: String,
    inputType: MLFeatureType,
    model: MLModel
  ) throws -> [Float] {
    let area = tileSize * tileSize
    let outTile = tileSize * 2
    let provider: MLFeatureProvider

    if inputType == .multiArray {
      let arr = try MLMultiArray(
        shape: [1, 3, NSNumber(value: tileSize), NSNumber(value: tileSize)],
        dataType: .float32
      )
      let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
      for j in 0..<tileSize {
        let sy = min(src.h - 1, max(0, originY + j)) * src.w
        for i in 0..<tileSize {
          let v = src[sy + min(src.w - 1, max(0, originX + i))]
          let idx = j * tileSize + i
          ptr[idx] = min(1, max(0, v.x))
          ptr[area + idx] = min(1, max(0, v.y))
          ptr[area * 2 + idx] = min(1, max(0, v.z))
        }
      }
      provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)])
    } else if inputType == .image {
      var pb: CVPixelBuffer?
      let status = CVPixelBufferCreate(
        kCFAllocatorDefault, tileSize, tileSize, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
        &pb
      )
      guard status == kCVReturnSuccess, let pixelBuffer = pb else { throw HookError.storage }
      CVPixelBufferLockBaseAddress(pixelBuffer, [])
      if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        for j in 0..<tileSize {
          let sy = min(src.h - 1, max(0, originY + j)) * src.w
          for i in 0..<tileSize {
            let v = src[sy + min(src.w - 1, max(0, originX + i))]
            let d = j * bpr + i * 4
            dst[d] = UInt8(min(255, max(0, Int((v.z * 255).rounded()))))
            dst[d + 1] = UInt8(min(255, max(0, Int((v.y * 255).rounded()))))
            dst[d + 2] = UInt8(min(255, max(0, Int((v.x * 255).rounded()))))
            dst[d + 3] = 255
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
      provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pixelBuffer)])
    } else {
      throw HookError.shape
    }

    let out = try model.prediction(from: provider)
    return try extractOutputTile(from: out, expectedSize: outTile)
  }

  private static func extractOutputTile(from out: MLFeatureProvider, expectedSize: Int) throws -> [Float] {
    let area = expectedSize * expectedSize
    if let arr = out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first {
      let shape = arr.shape.map(\.intValue)
      guard shape.count == 4, shape[1] == 3, shape[2] == expectedSize, shape[3] == expectedSize else {
        throw HookError.shape
      }
      var rgb = [Float](repeating: 0, count: area * 3)
      let sC = arr.strides[1].intValue
      let sY = arr.strides[2].intValue
      let sX = arr.strides[3].intValue
      var maxVal: Float = 0
      if arr.dataType == .float32 {
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        for y in 0..<expectedSize {
          for x in 0..<expectedSize {
            let o = (y * expectedSize + x) * 3
            let r = ptr[y * sY + x * sX]
            let g = ptr[sC + y * sY + x * sX]
            let b = ptr[2 * sC + y * sY + x * sX]
            maxVal = max(maxVal, max(r, max(g, b)))
            rgb[o] = r
            rgb[o + 1] = g
            rgb[o + 2] = b
          }
        }
      } else if arr.dataType == .float16 {
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
        for y in 0..<expectedSize {
          for x in 0..<expectedSize {
            let o = (y * expectedSize + x) * 3
            let r = Float(ptr[y * sY + x * sX])
            let g = Float(ptr[sC + y * sY + x * sX])
            let b = Float(ptr[2 * sC + y * sY + x * sX])
            maxVal = max(maxVal, max(r, max(g, b)))
            rgb[o] = r
            rgb[o + 1] = g
            rgb[o + 2] = b
          }
        }
      } else {
        for y in 0..<expectedSize {
          for x in 0..<expectedSize {
            let o = (y * expectedSize + x) * 3
            let r = arr[[0, 0, NSNumber(value: y), NSNumber(value: x)]].floatValue
            let g = arr[[0, 1, NSNumber(value: y), NSNumber(value: x)]].floatValue
            let b = arr[[0, 2, NSNumber(value: y), NSNumber(value: x)]].floatValue
            maxVal = max(maxVal, max(r, max(g, b)))
            rgb[o] = r
            rgb[o + 1] = g
            rgb[o + 2] = b
          }
        }
      }
      let scale: Float = (maxVal > 2.0) ? (1.0 / 255.0) : 1.0
      for i in 0..<rgb.count {
        rgb[i] = min(1.0, max(0.0, rgb[i] * scale))
      }
      return rgb
    }

    if let pb = out.featureNames.compactMap({ out.featureValue(for: $0)?.imageBufferValue }).first {
      CVPixelBufferLockBaseAddress(pb, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(pb),
            CVPixelBufferGetWidth(pb) == expectedSize,
            CVPixelBufferGetHeight(pb) == expectedSize
      else { throw HookError.shape }
      let bpr = CVPixelBufferGetBytesPerRow(pb)
      let isBGRA = (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA)
      let src = base.assumingMemoryBound(to: UInt8.self)
      var rgb = [Float](repeating: 0, count: area * 3)
      for y in 0..<expectedSize {
        for x in 0..<expectedSize {
          let s = y * bpr + x * 4
          let o = (y * expectedSize + x) * 3
          if isBGRA {
            rgb[o] = Float(src[s + 2]) / 255.0
            rgb[o + 1] = Float(src[s + 1]) / 255.0
            rgb[o + 2] = Float(src[s]) / 255.0
          } else {
            rgb[o] = Float(src[s]) / 255.0
            rgb[o + 1] = Float(src[s + 1]) / 255.0
            rgb[o + 2] = Float(src[s + 2]) / 255.0
          }
        }
      }
      return rgb
    }

    throw HookError.shape
  }

  // MARK: - High-Quality Separable Lanczos-3 Resampler

  private static func lanczos3Kernel(_ x: Float) -> Float {
    let ax = abs(x)
    if ax < 1e-6 { return 1.0 }
    if ax >= 3.0 { return 0.0 }
    let pix = Float.pi * ax
    let pix3 = pix / 3.0
    return (sinf(pix) / pix) * (sinf(pix3) / pix3)
  }

  private static func lanczos3Resize(_ src: LinearFrame, targetW: Int, targetH: Int) throws -> LinearFrame {
    if src.w == targetW && src.h == targetH { return src }
    // Horizontal pass -> intermediate LinearFrame(targetW, src.h)
    let tmp = try LinearFrame(targetW, src.h)
    let scaleX = Float(src.w) / Float(targetW)
    let supportX = max(3.0, 3.0 * scaleX)
    let filterScaleX = max(1.0, scaleX)

    // Precompute horizontal tap indices & normalized weights.
    var hOffsets = [Int](repeating: 0, count: targetW)
    var hCounts = [Int](repeating: 0, count: targetW)
    var hIndices: [Int] = []
    var hWeights: [Float] = []
    hIndices.reserveCapacity(targetW * 8)
    hWeights.reserveCapacity(targetW * 8)

    for x in 0..<targetW {
      let center = (Float(x) + 0.5) * scaleX - 0.5
      let left = max(0, Int(floor(center - supportX)))
      let right = min(src.w - 1, Int(ceil(center + supportX)))
      hOffsets[x] = hIndices.count
      var sumW: Float = 0
      let startIdx = hWeights.count
      for sx in left...right {
        let w = lanczos3Kernel((Float(sx) - center) / filterScaleX)
        if abs(w) > 1e-6 {
          hIndices.append(sx)
          hWeights.append(w)
          sumW += w
        }
      }
      if sumW > 1e-6 {
        let inv = 1.0 / sumW
        for k in startIdx..<hWeights.count { hWeights[k] *= inv }
      }
      hCounts[x] = hIndices.count - hOffsets[x]
    }

    for y in 0..<src.h {
      let srcRow = y * src.w
      let dstRow = y * targetW
      for x in 0..<targetW {
        let off = hOffsets[x]
        let cnt = hCounts[x]
        var r: Float = 0, g: Float = 0, b: Float = 0
        for k in 0..<cnt {
          let sx = hIndices[off + k]
          let w = hWeights[off + k]
          let s = (srcRow + sx) * 3
          r += src.data[s] * w
          g += src.data[s + 1] * w
          b += src.data[s + 2] * w
        }
        let d = (dstRow + x) * 3
        tmp.data[d] = min(1, max(0, r))
        tmp.data[d + 1] = min(1, max(0, g))
        tmp.data[d + 2] = min(1, max(0, b))
      }
    }

    // Vertical pass -> final LinearFrame(targetW, targetH)
    let dst = try LinearFrame(targetW, targetH)
    let scaleY = Float(src.h) / Float(targetH)
    let supportY = max(3.0, 3.0 * scaleY)
    let filterScaleY = max(1.0, scaleY)

    for y in 0..<targetH {
      let center = (Float(y) + 0.5) * scaleY - 0.5
      let top = max(0, Int(floor(center - supportY)))
      let bot = min(src.h - 1, Int(ceil(center + supportY)))
      var vIdx: [Int] = []
      var vW: [Float] = []
      var sumW: Float = 0
      for sy in top...bot {
        let w = lanczos3Kernel((Float(sy) - center) / filterScaleY)
        if abs(w) > 1e-6 {
          vIdx.append(sy)
          vW.append(w)
          sumW += w
        }
      }
      if sumW > 1e-6 {
        let inv = 1.0 / sumW
        for k in 0..<vW.count { vW[k] *= inv }
      }
      let dstRow = y * targetW
      for x in 0..<targetW {
        var r: Float = 0, g: Float = 0, b: Float = 0
        for k in 0..<vIdx.count {
          let s = (vIdx[k] * targetW + x) * 3
          let w = vW[k]
          r += tmp.data[s] * w
          g += tmp.data[s + 1] * w
          b += tmp.data[s + 2] * w
        }
        let d = (dstRow + x) * 3
        dst.data[d] = min(1, max(0, r))
        dst.data[d + 1] = min(1, max(0, g))
        dst.data[d + 2] = min(1, max(0, b))
      }
    }

    return dst
  }
}
