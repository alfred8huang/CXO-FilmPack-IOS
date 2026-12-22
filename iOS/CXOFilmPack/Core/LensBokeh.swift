import AVFoundation
import CoreGraphics
import CoreImage
import CoreML
import Foundation
import ImageIO
import Metal
import Vision
import simd
#if canImport(UIKit)
import UIKit
#endif

enum DepthSourceKind: String, Equatable, Sendable {
  case hardwareDisparity
  case aiDepthModel
  case personSegmentation

  var displayLabel: String {
    switch self {
    case .hardwareDisparity: "硬件视差深度"
    case .aiDepthModel: "AI 深度模型"
    case .personSegmentation: "人像分割兜底"
    }
  }
}

/// Normalized [0, 1] depth map cached on `Photo` (1.0 = nearest foreground, 0.0 = farthest background).
struct DepthMapData: Sendable {
  let analysisID: UUID = UUID()
  let width: Int
  let height: Int
  let values: [Float]
  let source: DepthSourceKind
  let hasDepthModelAtEstimate: Bool

  /// Smooth bilinear lookup at normalized top-left coordinates `(x, y)` in `[0, 1]`.
  func sample(x: Float, y: Float) -> Float {
    guard width > 0, height > 0, values.count == width * height else { return 0.5 }
    let fx = min(Float(width - 1), max(0, x * Float(width - 1)))
    let fy = min(Float(height - 1), max(0, y * Float(height - 1)))
    let x0 = Int(fx), y0 = Int(fy)
    let x1 = min(width - 1, x0 + 1), y1 = min(height - 1, y0 + 1)
    let dx = fx - Float(x0), dy = fy - Float(y0)
    let v00 = values[y0 * width + x0]
    let v10 = values[y0 * width + x1]
    let v01 = values[y1 * width + x0]
    let v11 = values[y1 * width + x1]
    let top = v00 * (1 - dx) + v10 * dx
    let bot = v01 * (1 - dx) + v11 * dx
    return top * (1 - dy) + bot * dy
  }

  /// Robust focal-plane depth sampled over a small 3x3 window around the focus point.
  func focusDepthAt(x: Float, y: Float) -> Float {
    let stepX = 1.0 / max(1, Float(width))
    let stepY = 1.0 / max(1, Float(height))
    var samples: [Float] = []
    samples.reserveCapacity(9)
    for dy in -1...1 {
      for dx in -1...1 {
        samples.append(sample(x: x + Float(dx) * stepX, y: y + Float(dy) * stepY))
      }
    }
    samples.sort()
    return samples[samples.count / 2]
  }
}

/// Thread-safe cache for the external/bundled `DepthAnythingV2SmallF16` CoreML model.
final class DepthModelCache: @unchecked Sendable {
  static let shared = DepthModelCache()
  private let lock = NSLock()
  private var generation: UInt64 = 0
  private var loadedPath: String?
  private var loadedModel: MLModel?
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

  func invalidate(ifGeneration expected: UInt64? = nil) {
    lock.lock()
    // A stale lookup that found no model must not evict a newer installation.
    if let expected, expected != generation {
      lock.unlock()
      return
    }
    generation &+= 1
    let oldTemp = tempCompiledURL
    loadedPath = nil
    loadedModel = nil
    tempCompiledURL = nil
    lock.unlock()
    if let oldTemp { try? FileManager.default.removeItem(at: oldTemp) }
  }

  func model(bundledRoot: URL) -> MLModel? {
    lock.lock()
    let loadGen = generation
    lock.unlock()

    let resolved = ModelSpec.resolve(
      file: "DepthAnythingV2SmallF16.mlpackage",
      externalRoot: ModelSpec.externalModelsDirectory,
      bundledRoot: bundledRoot
    )
    guard let resolved else {
      invalidate(ifGeneration: loadGen)
      return nil
    }
    lock.lock()
    guard generation == loadGen else {
      lock.unlock()
      return nil
    }
    if loadedPath == resolved.url.path, let model = loadedModel {
      lock.unlock()
      return model
    }
    lock.unlock()

    let config = MLModelConfiguration()
    config.computeUnits = .all

    let loadURL: URL
    let ownsCompiled: URL?
    if resolved.url.pathExtension.lowercased() == "mlmodelc" {
      loadURL = resolved.url
      ownsCompiled = nil
    } else {
      guard let compiled = try? MLModel.compileModel(at: resolved.url) else { return nil }
      loadURL = compiled
      ownsCompiled = compiled
    }

    guard let mlModel = try? MLModel(contentsOf: loadURL, configuration: config) else {
      if let ownsCompiled { try? FileManager.default.removeItem(at: ownsCompiled) }
      return nil
    }

    lock.lock()
    guard generation == loadGen else {
      lock.unlock()
      if let ownsCompiled { try? FileManager.default.removeItem(at: ownsCompiled) }
      return nil
    }
    let oldTemp = tempCompiledURL
    loadedPath = resolved.url.path
    loadedModel = mlModel
    tempCompiledURL = ownsCompiled
    lock.unlock()
    if let oldTemp, oldTemp != ownsCompiled {
      try? FileManager.default.removeItem(at: oldTemp)
    }
    return mlModel
  }
}

enum LensBokeh {
  private struct BokehUniformsGPU {
    var dstWidth: UInt32
    var dstHeight: UInt32
    var srcWidth: UInt32
    var srcHeight: UInt32
    var fullWidth: UInt32
    var fullHeight: UInt32
    var tileTop: Int32
    var srcTop: Int32
    var focusDepth: Float
    var dofWidth: Float
    var maxRadiusPx: Float
    var catEye: Float
    var swirl: Float
    var highlightBoost: Float
    var chromatic: Float
    var bladeCount: Float
    var bladeRoundness: Float
    var sphericalRing: Float
    var tapCount: UInt32
    var scaleFactor: Float
  }

  private final class GPUState: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let bokehPipeline: MTLComputePipelineState
    let compositePipeline: MTLComputePipelineState?

    init?() {
      guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(),
            let lib = (try? device.makeDefaultLibrary(bundle: .main)) ?? device.makeDefaultLibrary(),
            let bokehFn = lib.makeFunction(name: "cxoLensBokeh"),
            let bokehPipeline = try? device.makeComputePipelineState(function: bokehFn)
      else { return nil }
      self.device = device
      self.queue = queue
      self.bokehPipeline = bokehPipeline
      self.compositePipeline = lib.makeFunction(name: "cxoLensBokehComposite").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
    }
  }

  private static let gpuState = GPUState()
  private static let ciContext = CIContext(options: [.cacheIntermediates: false])

  // MARK: - Three-Path Depth Estimation

  /// Estimates normalized [0, 1] depth map (1.0 = near, 0.0 = far):
  /// Path A: Hardware Disparity/Depth auxiliary data
  /// Path B: External/Bundled CoreML DepthAnythingV2SmallF16
  /// Path C: Vision VNGeneratePersonSegmentationRequest soft foreground distance field
  static func estimateDepth(
    frame: LinearFrame,
    isLinearRaw: Bool,
    sourceURL: URL?,
    sourceProperties: [String: Any],
    modelsRoot: URL,
    interactive: Bool
  ) -> DepthMapData {
    let hasDepthModel = ModelSpec.resolve(
      file: "DepthAnythingV2SmallF16.mlpackage",
      externalRoot: ModelSpec.externalModelsDirectory,
      bundledRoot: modelsRoot
    ) != nil

    // Path A: Hardware Disparity / Depth auxiliary data (Portrait photos / LiDAR / Dual-camera DNG & HEIC).
    if let url = sourceURL,
       let hw = extractHardwareDepth(
         sourceURL: url,
         properties: sourceProperties,
         targetWidth: frame.w,
         targetHeight: frame.h,
         hasDepthModel: hasDepthModel
       ) {
      return hw
    }

    // Build a fast display-ready preview CGImage aligned to `frame` for Path B & Path C.
    let previewCG = makePreviewCGImage(from: frame, isLinearRaw: isLinearRaw, maxEdge: 518)

    // Path B: External / Bundled AI Depth model (DepthAnythingV2SmallF16 on ANE).
    if let cg = previewCG,
       let mlModel = DepthModelCache.shared.model(bundledRoot: modelsRoot),
       let aiDepth = estimateWithCoreMLDepth(model: mlModel, cgImage: cg, targetWidth: frame.w, targetHeight: frame.h) {
      return aiDepth
    }

    // Path C: Vision Person Segmentation soft distance field fallback.
    if let cg = previewCG,
       let segDepth = estimateWithPersonSegmentation(
         cgImage: cg,
         targetWidth: frame.w,
         targetHeight: frame.h,
         interactive: interactive,
         hasDepthModel: hasDepthModel
       ) {
      return segDepth
    }

    // Ultimate graceful fallback (flat gradient, never crashes).
    let gw = 64
    let gh = max(32, Int((Double(gw) * Double(frame.h) / Double(max(1, frame.w))).rounded()))
    var vals = [Float](repeating: 0.5, count: gw * gh)
    for y in 0..<gh {
      let v = Float(y) / Float(max(1, gh - 1))
      for x in 0..<gw {
        vals[y * gw + x] = 0.25 + 0.5 * v
      }
    }
    return DepthMapData(
      width: gw,
      height: gh,
      values: vals,
      source: .personSegmentation,
      hasDepthModelAtEstimate: hasDepthModel
    )
  }

  // MARK: Path A — Hardware Disparity / Depth

  private static func extractHardwareDepth(
    sourceURL: URL,
    properties: [String: Any],
    targetWidth: Int,
    targetHeight: Int,
    hasDepthModel: Bool
  ) -> DepthMapData? {
    guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return nil }
    let auxTypes: [CFString] = [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth]
    var depthData: AVDepthData?
    for auxType in auxTypes {
      if let dict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, auxType) as? [AnyHashable: Any],
         let parsed = try? AVDepthData(fromDictionaryRepresentation: dict) {
        depthData = parsed
        break
      }
    }
    guard let parsed = depthData else { return nil }

    // Convert to DisparityFloat32 so larger values always represent closer objects.
    let converted: AVDepthData
    if parsed.depthDataType == kCVPixelFormatType_DisparityFloat32 {
      converted = parsed
    } else if parsed.availableDepthDataTypes.contains(kCVPixelFormatType_DisparityFloat32) {
      converted = parsed.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
    } else if parsed.availableDepthDataTypes.contains(kCVPixelFormatType_DepthFloat32) {
      converted = parsed.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
    } else {
      return nil
    }

    let isDisparity = (converted.depthDataType == kCVPixelFormatType_DisparityFloat32)
    let rawOrientation = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
    let cgOrientation = CGImagePropertyOrientation(rawValue: rawOrientation) ?? .up

    var ciImg = CIImage(cvPixelBuffer: converted.depthDataMap)
    if cgOrientation != .up {
      ciImg = ciImg.oriented(cgOrientation)
      ciImg = ciImg.transformed(by: CGAffineTransform(translationX: -ciImg.extent.minX, y: -ciImg.extent.minY))
    }

    let maxEdge = 384.0
    let aspect = Double(targetWidth) / Double(max(1, targetHeight))
    let outW: Int
    let outH: Int
    if targetWidth >= targetHeight {
      outW = Int(maxEdge)
      outH = max(32, Int((maxEdge / aspect).rounded()))
    } else {
      outH = Int(maxEdge)
      outW = max(32, Int((maxEdge * aspect).rounded()))
    }

    let sx = CGFloat(outW) / max(1, ciImg.extent.width)
    let sy = CGFloat(outH) / max(1, ciImg.extent.height)
    let scaled = ciImg.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

    var rgba = [Float](repeating: 0, count: outW * outH * 4)
    rgba.withUnsafeMutableBytes { raw in
      ciContext.render(
        scaled,
        toBitmap: raw.baseAddress!,
        rowBytes: outW * 16,
        bounds: CGRect(x: 0, y: 0, width: outW, height: outH),
        format: .RGBAf,
        colorSpace: nil
      )
    }

    var values = [Float](repeating: 0, count: outW * outH)
    for i in 0..<(outW * outH) {
      let v = rgba[i * 4]
      if !v.isFinite {
        values[i] = 0
      } else if isDisparity {
        values[i] = v
      } else {
        values[i] = 1.0 / max(v, 0.05)
      }
    }

    let normalized = normalizeDepthPercentile(values)
    return DepthMapData(
      width: outW,
      height: outH,
      values: normalized,
      source: .hardwareDisparity,
      hasDepthModelAtEstimate: hasDepthModel
    )
  }

  // MARK: Path B — External CoreML DepthAnythingV2SmallF16

  private static func estimateWithCoreMLDepth(
    model: MLModel,
    cgImage: CGImage,
    targetWidth: Int,
    targetHeight: Int
  ) -> DepthMapData? {
    let desc = model.modelDescription
    guard let (inputName, inputDesc) = desc.inputDescriptionsByName.first else { return nil }

    let provider: MLFeatureProvider
    if let imgConstraint = inputDesc.imageConstraint {
      let inW = max(64, imgConstraint.pixelsWide)
      let inH = max(64, imgConstraint.pixelsHigh)
      guard let pb = makeCVPixelBuffer(from: cgImage, width: inW, height: inH),
            let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)])
      else { return nil }
      provider = p
    } else if let arrConstraint = inputDesc.multiArrayConstraint {
      let shape = arrConstraint.shape.map(\.intValue)
      guard shape.count == 4, shape[1] == 3 else { return nil }
      let inH = shape[2]
      let inW = shape[3]
      guard let arr = makeImageNetMultiArray(from: cgImage, width: inW, height: inH),
            let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)])
      else { return nil }
      provider = p
    } else {
      return nil
    }

    guard let result = try? model.prediction(from: provider) else { return nil }

    // Extract depth plane from either CVPixelBuffer or MLMultiArray output.
    var rawVals: [Float]?
    var outW = 0
    var outH = 0

    for name in result.featureNames {
      guard let fv = result.featureValue(for: name) else { continue }
      if let pb = fv.imageBufferValue {
        let extracted = readPixelBufferDepth(pb)
        if !extracted.values.isEmpty {
          rawVals = extracted.values
          outW = extracted.width
          outH = extracted.height
          break
        }
      } else if let ma = fv.multiArrayValue {
        let extracted = readMultiArrayDepth(ma)
        if !extracted.values.isEmpty {
          rawVals = extracted.values
          outW = extracted.width
          outH = extracted.height
          break
        }
      }
    }

    guard let rawVals, outW > 1, outH > 1 else { return nil }
    let norm = normalizeDepthPercentile(rawVals)

    // Resample to match target aspect ratio cleanly (max edge 384px).
    let aspect = Double(targetWidth) / Double(max(1, targetHeight))
    let dstW = targetWidth >= targetHeight ? 384 : max(32, Int((384.0 * aspect).rounded()))
    let dstH = targetHeight > targetWidth ? 384 : max(32, Int((384.0 / aspect).rounded()))
    let resampled = resampleFloatPlane(norm, srcW: outW, srcH: outH, dstW: dstW, dstH: dstH)
    return DepthMapData(
      width: dstW,
      height: dstH,
      values: resampled,
      source: .aiDepthModel,
      hasDepthModelAtEstimate: true
    )
  }

  private static func makeCVPixelBuffer(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
      kCVPixelBufferCGImageCompatibilityKey: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey: true
    ]
    guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
          let buffer = pb
    else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
          let cs = CGColorSpace(name: CGColorSpace.sRGB)
    else { return nil }
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let ctx = CGContext(
      data: base, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: cs, bitmapInfo: info
    ) else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    return buffer
  }

  private static func makeImageNetMultiArray(from cgImage: CGImage, width: Int, height: Int) -> MLMultiArray? {
    guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: .float32),
          let cs = CGColorSpace(name: CGColorSpace.sRGB)
    else { return nil }
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    let ok: Bool = rgba.withUnsafeMutableBytes { raw in
      let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
      guard let ctx = CGContext(
        data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: cs, bitmapInfo: info.rawValue
      ) else { return false }
      ctx.interpolationQuality = .high
      ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard ok else { return nil }
    let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
    let mean: [Float] = [0.485, 0.456, 0.406]
    let std: [Float] = [0.229, 0.224, 0.225]
    let area = width * height
    for i in 0..<area {
      p[i] = (Float(rgba[i * 4]) / 255.0 - mean[0]) / std[0]
      p[area + i] = (Float(rgba[i * 4 + 1]) / 255.0 - mean[1]) / std[1]
      p[2 * area + i] = (Float(rgba[i * 4 + 2]) / 255.0 - mean[2]) / std[2]
    }
    return arr
  }

  private static func readPixelBufferDepth(_ pb: CVPixelBuffer) -> (values: [Float], width: Int, height: Int) {
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    guard w > 0, h > 0 else { return ([], 0, 0) }
    let fmt = CVPixelBufferGetPixelFormatType(pb)
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return ([], 0, 0) }
    let rowBytes = CVPixelBufferGetBytesPerRow(pb)
    var out = [Float](repeating: 0, count: w * h)

    if fmt == kCVPixelFormatType_OneComponent32Float || fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_DisparityFloat32 {
      for y in 0..<h {
        let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
        for x in 0..<w { out[y * w + x] = row[x].isFinite ? row[x] : 0 }
      }
      return (out, w, h)
    }
    if fmt == kCVPixelFormatType_OneComponent16Half || fmt == kCVPixelFormatType_DepthFloat16 || fmt == kCVPixelFormatType_DisparityFloat16 {
      for y in 0..<h {
        let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
        for x in 0..<w {
          let f = Float(Float16(bitPattern: row[x]))
          out[y * w + x] = f.isFinite ? f : 0
        }
      }
      return (out, w, h)
    }
    if fmt == kCVPixelFormatType_OneComponent8 {
      for y in 0..<h {
        let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
        for x in 0..<w { out[y * w + x] = Float(row[x]) / 255.0 }
      }
      return (out, w, h)
    }
    // Generic fallback via CoreImage RGBAf rendering.
    let ci = CIImage(cvPixelBuffer: pb)
    var rgba = [Float](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { raw in
      ciContext.render(ci, toBitmap: raw.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: nil)
    }
    for i in 0..<(w * h) { out[i] = rgba[i * 4].isFinite ? rgba[i * 4] : 0 }
    return (out, w, h)
  }

  private static func readMultiArrayDepth(_ ma: MLMultiArray) -> (values: [Float], width: Int, height: Int) {
    let shape = ma.shape.map(\.intValue)
    let strides = ma.strides.map(\.intValue)
    let h: Int
    let w: Int
    let rowStride: Int
    let colStride: Int
    if shape.count >= 2 {
      h = shape[shape.count - 2]
      w = shape[shape.count - 1]
      rowStride = strides[strides.count - 2]
      colStride = strides[strides.count - 1]
    } else {
      return ([], 0, 0)
    }
    guard w > 0, h > 0 else { return ([], 0, 0) }
    var out = [Float](repeating: 0, count: w * h)
    switch ma.dataType {
    case .float32:
      let p = ma.dataPointer.assumingMemoryBound(to: Float.self)
      for y in 0..<h {
        for x in 0..<w {
          let v = p[y * rowStride + x * colStride]
          out[y * w + x] = v.isFinite ? v : 0
        }
      }
    case .float16:
      let p = ma.dataPointer.assumingMemoryBound(to: UInt16.self)
      for y in 0..<h {
        for x in 0..<w {
          let v = Float(Float16(bitPattern: p[y * rowStride + x * colStride]))
          out[y * w + x] = v.isFinite ? v : 0
        }
      }
    case .double:
      let p = ma.dataPointer.assumingMemoryBound(to: Double.self)
      for y in 0..<h {
        for x in 0..<w {
          let v = Float(p[y * rowStride + x * colStride])
          out[y * w + x] = v.isFinite ? v : 0
        }
      }
    default:
      return ([], 0, 0)
    }
    return (out, w, h)
  }

  // MARK: Path C — Vision Person Segmentation Fallback

  private static func estimateWithPersonSegmentation(
    cgImage: CGImage,
    targetWidth: Int,
    targetHeight: Int,
    interactive: Bool,
    hasDepthModel: Bool
  ) -> DepthMapData? {
    let req = VNGeneratePersonSegmentationRequest()
    req.qualityLevel = interactive ? .balanced : .accurate
    req.outputPixelFormat = kCVPixelFormatType_OneComponent8
    let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
    do {
      try handler.perform([req])
    } catch {
      return nil
    }
    guard let obs = req.results?.first else { return nil }
    let pb = obs.pixelBuffer
    let raw = readPixelBufferDepth(pb)
    guard !raw.values.isEmpty, raw.width > 1, raw.height > 1 else { return nil }

    let aspect = Double(targetWidth) / Double(max(1, targetHeight))
    let dstW = targetWidth >= targetHeight ? 256 : max(32, Int((256.0 * aspect).rounded()))
    let dstH = targetHeight > targetWidth ? 256 : max(32, Int((256.0 / aspect).rounded()))
    var matte = resampleFloatPlane(raw.values, srcW: raw.width, srcH: raw.height, dstW: dstW, dstH: dstH)

    // Softly feather person matte and blend with gentle ground-plane depth gradient for natural optical transition.
    matte = separableBlurFloat(matte, width: dstW, height: dstH, radius: 3)
    var depth = [Float](repeating: 0, count: dstW * dstH)
    for y in 0..<dstH {
      let groundPrior = 0.08 + 0.34 * powf(Float(y) / Float(max(1, dstH - 1)), 1.35)
      for x in 0..<dstW {
        let m = min(1, max(0, matte[y * dstW + x]))
        // Foreground person sits smoothly around 0.84...0.98, background smoothly falls off 0.08...0.42.
        let fgDepth: Float = 0.84 + 0.14 * m
        depth[y * dstW + x] = groundPrior * (1 - m) + fgDepth * m
      }
    }
    return DepthMapData(
      width: dstW,
      height: dstH,
      values: depth,
      source: .personSegmentation,
      hasDepthModelAtEstimate: hasDepthModel
    )
  }

  // MARK: - Metal Physical Optical Lens Bokeh Execution (16-bit Linear Space)

  /// Applies spatially varying physical lens bokeh on a linear RGB `LinearFrame` (before tone mapping).
  static func apply(
    _ frame: LinearFrame,
    config: BokehConfig,
    depth: DepthMapData,
    interactive: Bool,
    progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    guard config.isActive else { return frame }
    guard let state = gpuState else { return frame }

    let apertureClamped: Float = min(8.0, max(0.95, config.aperture))
    let invF: Float = 1.0 / apertureClamped
    let invMin: Float = 1.0 / 0.95
    let invMax: Float = 1.0 / 8.0
    let apertureStrength: Float = min(1.0, max(0.0, (invF - invMax) / (invMin - invMax)))
    let diag = Float(hypot(Double(frame.w), Double(frame.h)))
    let maxRadiusPx: Float = min(96.0, diag * 0.032 * apertureStrength)
    guard maxRadiusPx >= 0.8 else { return frame }

    let focusDepth = depth.focusDepthAt(x: config.focusX, y: config.focusY)
    let profile = config.lensProfile

    try progress(0.08)

    // Interactive half-res fast tier (20 taps) for 60fps dragging.
    if interactive && max(frame.w, frame.h) >= 360 && max(frame.w, frame.h) <= 2048,
       let compPipe = state.compositePipeline {
      if let fast = try applyHalfResInteractive(
        frame: frame,
        depth: depth,
        config: config,
        profile: profile,
        focusDepth: focusDepth,
        maxRadiusPx: maxRadiusPx,
        state: state,
        compPipe: compPipe
      ) {
        try progress(1.0)
        return fast
      }
    }

    // High-precision full-resolution tiled tier (56-tap golden spiral) for settled preview & full-res export.
    let pad = Int(ceil(maxRadiusPx)) + 4
    let tileH = min(frame.h, 768)
    let dst = try LinearFrame(frame.w, frame.h)
    var upload = [Float](repeating: 0, count: frame.w * (tileH + pad * 2) * 4)
    var download = [Float](repeating: 0, count: frame.w * tileH * 4)

    let totalTiles = (frame.h + tileH - 1) / tileH
    var tileIndex = 0

    for tileTop in stride(from: 0, to: frame.h, by: tileH) {
      try progress(0.10 + 0.85 * Double(tileIndex) / Double(max(1, totalTiles)))
      let curH = min(tileH, frame.h - tileTop)
      let srcTop = max(0, tileTop - pad)
      let srcBot = min(frame.h, tileTop + curH + pad)
      let srcH = srcBot - srcTop

      try autoreleasepool {
        // Pack linear RGB + bilinear depth in .a for single-fetch cache-coherent bokeh sampling.
        for y in 0..<srcH {
          let gy = srcTop + y
          let ny = (Float(gy) + 0.5) / Float(frame.h)
          let srcRow = gy * frame.w * 3
          let upRow = y * frame.w * 4
          for x in 0..<frame.w {
            let nx = (Float(x) + 0.5) / Float(frame.w)
            upload[upRow + x * 4] = frame.data[srcRow + x * 3]
            upload[upRow + x * 4 + 1] = frame.data[srcRow + x * 3 + 1]
            upload[upRow + x * 4 + 2] = frame.data[srcRow + x * 3 + 2]
            upload[upRow + x * 4 + 3] = depth.sample(x: nx, y: ny)
          }
        }

        guard let srcTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: srcH, usage: [.shaderRead]),
              let dstTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: curH, usage: [.shaderWrite])
        else { throw HookError.storage }

        upload.withUnsafeBytes { raw in
          srcTex.replace(
            region: MTLRegionMake2D(0, 0, frame.w, srcH),
            mipmapLevel: 0,
            withBytes: raw.baseAddress!,
            bytesPerRow: frame.w * 16
          )
        }

        var uniforms = BokehUniformsGPU(
          dstWidth: UInt32(frame.w),
          dstHeight: UInt32(curH),
          srcWidth: UInt32(frame.w),
          srcHeight: UInt32(srcH),
          fullWidth: UInt32(frame.w),
          fullHeight: UInt32(frame.h),
          tileTop: Int32(tileTop),
          srcTop: Int32(srcTop),
          focusDepth: focusDepth,
          dofWidth: min(0.45, max(0.02, config.dofWidth)),
          maxRadiusPx: maxRadiusPx,
          catEye: min(1, max(0, config.catEye)),
          swirl: min(1, max(0, config.swirl)),
          highlightBoost: min(1, max(0, config.highlightBoost)),
          chromatic: min(1, max(0, config.chromatic)),
          bladeCount: Float(profile.bladeCount),
          bladeRoundness: profile.bladeRoundness,
          sphericalRing: profile.sphericalRing,
          tapCount: 56,
          scaleFactor: 1.0
        )

        guard let cmd = state.queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder()
        else { throw HookError.storage }
        enc.setComputePipelineState(state.bokehPipeline)
        enc.setTexture(srcTex, index: 0)
        enc.setTexture(dstTex, index: 1)
        enc.setBytes(&uniforms, length: MemoryLayout<BokehUniformsGPU>.stride, index: 0)
        let tw = state.bokehPipeline.threadExecutionWidth
        let th = max(1, state.bokehPipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: frame.w, height: curH, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw HookError.storage }

        download.withUnsafeMutableBytes { raw in
          dstTex.getBytes(
            raw.baseAddress!,
            bytesPerRow: frame.w * 16,
            from: MTLRegionMake2D(0, 0, frame.w, curH),
            mipmapLevel: 0
          )
        }
        MetalTexturePool.shared.checkin(srcTex)
        MetalTexturePool.shared.checkin(dstTex)

        for y in 0..<curH {
          let dnRow = y * frame.w * 4
          let dstRow = (tileTop + y) * frame.w * 3
          for x in 0..<frame.w {
            dst.data[dstRow + x * 3] = download[dnRow + x * 4]
            dst.data[dstRow + x * 3 + 1] = download[dnRow + x * 4 + 1]
            dst.data[dstRow + x * 3 + 2] = download[dnRow + x * 4 + 2]
          }
        }
      }
      tileIndex += 1
    }

    try progress(1.0)
    return dst
  }

  private static func applyHalfResInteractive(
    frame: LinearFrame,
    depth: DepthMapData,
    config: BokehConfig,
    profile: LensBokehProfile,
    focusDepth: Float,
    maxRadiusPx: Float,
    state: GPUState,
    compPipe: MTLComputePipelineState
  ) throws -> LinearFrame? {
    let hw = max(32, frame.w / 2)
    let hh = max(32, frame.h / 2)

    var fullData = [Float](repeating: 0, count: frame.w * frame.h * 4)
    for y in 0..<frame.h {
      let ny = (Float(y) + 0.5) / Float(frame.h)
      let srcRow = y * frame.w * 3
      let dstRow = y * frame.w * 4
      for x in 0..<frame.w {
        let nx = (Float(x) + 0.5) / Float(frame.w)
        fullData[dstRow + x * 4] = frame.data[srcRow + x * 3]
        fullData[dstRow + x * 4 + 1] = frame.data[srcRow + x * 3 + 1]
        fullData[dstRow + x * 4 + 2] = frame.data[srcRow + x * 3 + 2]
        fullData[dstRow + x * 4 + 3] = depth.sample(x: nx, y: ny)
      }
    }

    var halfData = [Float](repeating: 0, count: hw * hh * 4)
    for y in 0..<hh {
      let y0 = min(frame.h - 1, y * 2)
      let y1 = min(frame.h - 1, y * 2 + 1)
      for x in 0..<hw {
        let x0 = min(frame.w - 1, x * 2)
        let x1 = min(frame.w - 1, x * 2 + 1)
        let i00 = (y0 * frame.w + x0) * 4
        let i10 = (y0 * frame.w + x1) * 4
        let i01 = (y1 * frame.w + x0) * 4
        let i11 = (y1 * frame.w + x1) * 4
        let o = (y * hw + x) * 4
        for c in 0..<4 {
          halfData[o + c] = (fullData[i00 + c] + fullData[i10 + c] + fullData[i01 + c] + fullData[i11 + c]) * 0.25
        }
      }
    }

    guard let fullSrcTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: frame.h, usage: [.shaderRead]),
          let halfSrcTex = makeRGBA32FTexture(device: state.device, width: hw, height: hh, usage: [.shaderRead]),
          let halfDstTex = makeRGBA32FTexture(device: state.device, width: hw, height: hh, usage: [.shaderRead, .shaderWrite]),
          let fullDstTex = makeRGBA32FTexture(device: state.device, width: frame.w, height: frame.h, usage: [.shaderWrite])
    else { return nil }

    fullData.withUnsafeBytes { raw in
      fullSrcTex.replace(region: MTLRegionMake2D(0, 0, frame.w, frame.h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: frame.w * 16)
    }
    halfData.withUnsafeBytes { raw in
      halfSrcTex.replace(region: MTLRegionMake2D(0, 0, hw, hh), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: hw * 16)
    }

    var halfUniforms = BokehUniformsGPU(
      dstWidth: UInt32(hw),
      dstHeight: UInt32(hh),
      srcWidth: UInt32(hw),
      srcHeight: UInt32(hh),
      fullWidth: UInt32(frame.w),
      fullHeight: UInt32(frame.h),
      tileTop: 0,
      srcTop: 0,
      focusDepth: focusDepth,
      dofWidth: min(0.45, max(0.02, config.dofWidth)),
      maxRadiusPx: maxRadiusPx * 0.5,
      catEye: min(1, max(0, config.catEye)),
      swirl: min(1, max(0, config.swirl)),
      highlightBoost: min(1, max(0, config.highlightBoost)),
      chromatic: min(1, max(0, config.chromatic)),
      bladeCount: Float(profile.bladeCount),
      bladeRoundness: profile.bladeRoundness,
      sphericalRing: profile.sphericalRing,
      tapCount: 20,
      scaleFactor: 0.5
    )

    var compUniforms = halfUniforms
    compUniforms.dstWidth = UInt32(frame.w)
    compUniforms.dstHeight = UInt32(frame.h)
    compUniforms.maxRadiusPx = maxRadiusPx
    compUniforms.scaleFactor = 1.0

    guard let cmd = state.queue.makeCommandBuffer(),
          let enc1 = cmd.makeComputeCommandEncoder()
    else { return nil }
    enc1.setComputePipelineState(state.bokehPipeline)
    enc1.setTexture(halfSrcTex, index: 0)
    enc1.setTexture(halfDstTex, index: 1)
    enc1.setBytes(&halfUniforms, length: MemoryLayout<BokehUniformsGPU>.stride, index: 0)
    let tw1 = state.bokehPipeline.threadExecutionWidth
    let th1 = max(1, state.bokehPipeline.maxTotalThreadsPerThreadgroup / tw1)
    enc1.dispatchThreads(MTLSize(width: hw, height: hh, depth: 1),
                         threadsPerThreadgroup: MTLSize(width: tw1, height: th1, depth: 1))
    enc1.endEncoding()

    guard let enc2 = cmd.makeComputeCommandEncoder() else { return nil }
    enc2.setComputePipelineState(compPipe)
    enc2.setTexture(fullSrcTex, index: 0)
    enc2.setTexture(halfDstTex, index: 1)
    enc2.setTexture(fullDstTex, index: 2)
    enc2.setBytes(&compUniforms, length: MemoryLayout<BokehUniformsGPU>.stride, index: 0)
    let tw2 = compPipe.threadExecutionWidth
    let th2 = max(1, compPipe.maxTotalThreadsPerThreadgroup / tw2)
    enc2.dispatchThreads(MTLSize(width: frame.w, height: frame.h, depth: 1),
                         threadsPerThreadgroup: MTLSize(width: tw2, height: th2, depth: 1))
    enc2.endEncoding()

    cmd.commit()
    cmd.waitUntilCompleted()
    guard cmd.status == .completed else { return nil }

    fullData.withUnsafeMutableBytes { raw in
      fullDstTex.getBytes(raw.baseAddress!, bytesPerRow: frame.w * 16, from: MTLRegionMake2D(0, 0, frame.w, frame.h), mipmapLevel: 0)
    }
    MetalTexturePool.shared.checkin(fullSrcTex)
    MetalTexturePool.shared.checkin(halfSrcTex)
    MetalTexturePool.shared.checkin(halfDstTex)
    MetalTexturePool.shared.checkin(fullDstTex)

    let dst = try LinearFrame(frame.w, frame.h)
    for i in 0..<(frame.w * frame.h) {
      dst.data[i * 3] = fullData[i * 4]
      dst.data[i * 3 + 1] = fullData[i * 4 + 1]
      dst.data[i * 3 + 2] = fullData[i * 4 + 2]
    }
    return dst
  }

  // MARK: - Helpers

  /// Builds a quick 518px sRGB preview CGImage directly from linear RGB `LinearFrame` for Path B / Path C depth inference.
  private static func makePreviewCGImage(from frame: LinearFrame, isLinearRaw: Bool, maxEdge: Int) -> CGImage? {
    let longest = max(frame.w, frame.h)
    guard longest > 0 else { return nil }
    let scale = min(1.0, Double(maxEdge) / Double(longest))
    let tw = max(16, Int((Double(frame.w) * scale).rounded()))
    let th = max(16, Int((Double(frame.h) * scale).rounded()))

    // Estimate midtone exposure gain for linear RAW so dark linear frames still look natural to DepthAnything/Vision.
    var exposureScale: Float = 1.0
    if isLinearRaw {
      var lumaSum: Float = 0
      var samples = 0
      let stepY = max(1, frame.h / 32)
      let stepX = max(1, frame.w / 32)
      for y in stride(from: 0, to: frame.h, by: stepY) {
        for x in stride(from: 0, to: frame.w, by: stepX) {
          let v = frame[y * frame.w + x]
          let l = max(0, 0.2126 * v.x + 0.7152 * v.y + 0.0722 * v.z)
          lumaSum += l
          samples += 1
        }
      }
      let meanL = lumaSum / Float(max(1, samples))
      if meanL > 1e-4 {
        exposureScale = min(18.0, max(0.25, 0.18 / meanL))
      }
    }

    var rgba = Data(count: tw * th * 4)
    rgba.withUnsafeMutableBytes { raw in
      let dst = raw.bindMemory(to: UInt8.self)
      for y in 0..<th {
        let sy = min(frame.h - 1, Int((Double(y) + 0.5) / scale))
        for x in 0..<tw {
          let sx = min(frame.w - 1, Int((Double(x) + 0.5) / scale))
          let v = frame[sy * frame.w + sx]
          let o = (y * tw + x) * 4
          if isLinearRaw {
            let r = linearToQuickDisplay(v.x * exposureScale)
            let g = linearToQuickDisplay(v.y * exposureScale)
            let b = linearToQuickDisplay(v.z * exposureScale)
            dst[o] = UInt8(min(255, max(0, Int((r * 255).rounded()))))
            dst[o + 1] = UInt8(min(255, max(0, Int((g * 255).rounded()))))
            dst[o + 2] = UInt8(min(255, max(0, Int((b * 255).rounded()))))
          } else {
            dst[o] = UInt8(min(255, max(0, Int((linearToSRGB(v.x) * 255).rounded()))))
            dst[o + 1] = UInt8(min(255, max(0, Int((linearToSRGB(v.y) * 255).rounded()))))
            dst[o + 2] = UInt8(min(255, max(0, Int((linearToSRGB(v.z) * 255).rounded()))))
          }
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

  @inline(__always)
  static func sRGBToLinear(_ x: Float) -> Float {
    let c = min(max(x, 0), 1)
    return c <= 0.04045 ? (c / 12.92) : powf((c + 0.055) / 1.055, 2.4)
  }

  @inline(__always)
  static func linearToSRGB(_ x: Float) -> Float {
    let c = min(max(x, 0), 1)
    return c <= 0.0031308 ? (12.92 * c) : (1.055 * powf(c, 1.0 / 2.4) - 0.055)
  }

  @inline(__always)
  private static func linearToQuickDisplay(_ x: Float) -> Float {
    let m = max(0, x)
    let tone = m / (m + 0.5)
    return powf(min(1, max(0, tone)), 1.0 / 2.2)
  }

  private static func normalizeDepthPercentile(_ values: [Float]) -> [Float] {
    guard !values.isEmpty else { return [] }
    // Sample up to 4096 values for fast robust percentile estimation.
    let step = max(1, values.count / 4096)
    var sample: [Float] = []
    sample.reserveCapacity(min(values.count, 4096))
    for i in stride(from: 0, to: values.count, by: step) {
      let v = values[i]
      if v.isFinite { sample.append(v) }
    }
    guard !sample.isEmpty else { return [Float](repeating: 0.5, count: values.count) }
    sample.sort()
    let lo = sample[Int(Double(sample.count - 1) * 0.02)]
    let hi = sample[Int(Double(sample.count - 1) * 0.98)]
    let span = hi - lo
    if span <= 1e-6 { return [Float](repeating: 0.5, count: values.count) }
    return values.map { v in
      guard v.isFinite else { return 0 }
      return min(1, max(0, (v - lo) / span))
    }
  }

  private static func resampleFloatPlane(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
    guard srcW > 0, srcH > 0, dstW > 0, dstH > 0 else { return [] }
    if srcW == dstW && srcH == dstH { return src }
    var dst = [Float](repeating: 0, count: dstW * dstH)
    for y in 0..<dstH {
      let sy = (Float(y) + 0.5) * Float(srcH) / Float(dstH) - 0.5
      let y0 = max(0, min(srcH - 1, Int(floor(sy))))
      let y1 = min(srcH - 1, y0 + 1)
      let fy = max(0, min(1, sy - Float(y0)))
      for x in 0..<dstW {
        let sx = (Float(x) + 0.5) * Float(srcW) / Float(dstW) - 0.5
        let x0 = max(0, min(srcW - 1, Int(floor(sx))))
        let x1 = min(srcW - 1, x0 + 1)
        let fx = max(0, min(1, sx - Float(x0)))
        let v00 = src[y0 * srcW + x0]
        let v10 = src[y0 * srcW + x1]
        let v01 = src[y1 * srcW + x0]
        let v11 = src[y1 * srcW + x1]
        let top = v00 * (1 - fx) + v10 * fx
        let bot = v01 * (1 - fx) + v11 * fx
        dst[y * dstW + x] = top * (1 - fy) + bot * fy
      }
    }
    return dst
  }

  private static func separableBlurFloat(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
    guard r >= 1, w > 1, h > 1 else { return src }
    var temp = [Float](repeating: 0, count: w * h)
    var dst = [Float](repeating: 0, count: w * h)
    let inv = 1.0 / Float(2 * r + 1)
    for y in 0..<h {
      let row = y * w
      var sum = src[row] * Float(r + 1)
      for x in 1...r { sum += src[row + min(w - 1, x)] }
      for x in 0..<w {
        temp[row + x] = sum * inv
        sum += src[row + min(w - 1, x + r + 1)] - src[row + max(0, x - r)]
      }
    }
    for x in 0..<w {
      var sum = temp[x] * Float(r + 1)
      for y in 1...r { sum += temp[min(h - 1, y) * w + x] }
      for y in 0..<h {
        dst[y * w + x] = sum * inv
        sum += temp[min(h - 1, y + r + 1) * w + x] - temp[max(0, y - r) * w + x]
      }
    }
    return dst
  }

  private static func makeRGBA32FTexture(device: MTLDevice, width: Int, height: Int, usage: MTLTextureUsage) -> MTLTexture? {
    MetalTexturePool.shared.checkout(
      device: device,
      pixelFormat: .rgba32Float,
      width: width,
      height: height,
      usage: usage
    )
  }
}
