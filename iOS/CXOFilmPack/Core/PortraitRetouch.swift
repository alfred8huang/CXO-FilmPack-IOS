import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import Metal
import Vision
import simd
#if canImport(UIKit)
import UIKit
#endif

/// Geometry fingerprint so cached Vision face/body landmarks stay valid across color/portrait/bokeh edits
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

/// Normalized [0, 1] top-left body pose keypoints from `VNDetectHumanBodyPoseRequest`.
struct PortraitBodyGeometry: Sendable {
  let nose: SIMD2<Float>?
  let neck: SIMD2<Float>?
  let leftShoulder: SIMD2<Float>?
  let rightShoulder: SIMD2<Float>?
  let leftElbow: SIMD2<Float>?
  let rightElbow: SIMD2<Float>?
  let leftWrist: SIMD2<Float>?
  let rightWrist: SIMD2<Float>?
  let root: SIMD2<Float>?
  let leftHip: SIMD2<Float>?
  let rightHip: SIMD2<Float>?
  let leftKnee: SIMD2<Float>?
  let rightKnee: SIMD2<Float>?
  let leftAnkle: SIMD2<Float>?
  let rightAnkle: SIMD2<Float>?

  var hasUsableSkeleton: Bool {
    let hasTorso = (leftShoulder != nil || rightShoulder != nil || neck != nil)
      && (leftHip != nil || rightHip != nil || root != nil)
    let hasArm = (leftShoulder != nil && leftElbow != nil) || (rightShoulder != nil && rightElbow != nil)
    let hasLeg = (leftHip != nil && leftKnee != nil) || (rightHip != nil && rightKnee != nil)
    let hasHeadNeck = neck != nil && (leftShoulder != nil || rightShoulder != nil)
    return hasTorso || hasArm || hasLeg || hasHeadNeck
  }
}

/// Compact 8-bit single-channel mask plane (top-left origin, [0, 255]).
struct PortraitMaskPlane: Sendable {
  let width: Int
  let height: Int
  let bytes: [UInt8]
  let isAccurate: Bool
}

/// Cached Vision face + body + person segmentation + optional BiSeNet analysis stored on `Photo`.
struct PortraitFaceAnalysis: Sendable {
  let analysisID: UUID = UUID()
  let faces: [PortraitFaceGeometry]
  let bodies: [PortraitBodyGeometry]
  let personMask: PortraitMaskPlane?
  let biSeNetSkinMask: PortraitMaskPlane?
  let biSeNetLipMask: PortraitMaskPlane?
  let geometryKey: PortraitGeometryKey

  var faceCount: Int { faces.count }
  var bodyCount: Int { bodies.count }
  var hasBodyPose: Bool { !bodies.isEmpty }
  var usedBiSeNet: Bool { biSeNetSkinMask != nil }
}

enum PortraitRetouch {
  // MARK: - GPU Structs (Exact 16-byte aligned match with PortraitRetouch.metal)

  private struct BlemishSpotGPU {
    var center: SIMD2<Float>
    var radius: Float
    var aspect: Float
  }

  private struct WarpPointGPU {
    var anchor: SIMD2<Float>
    var delta: SIMD2<Float>
    var radius: Float
    var aspect: Float
    var kind: UInt32
    var pad: Float = 0
  }

  private struct BodyBoneGPU {
    var p0: SIMD2<Float>
    var p1: SIMD2<Float>
    var radius: Float
    var strength: Float
    var aspect: Float
    var kind: UInt32
  }

  private struct LegBandGPU {
    var hipY: Float
    var ankleY: Float
    var strength: Float
    var pad: Float = 0
  }

  private struct FaceSkinAnchorGPU {
    var refLch: SIMD4<Float>
    var centerAndSize: SIMD4<Float>
  }

  private struct UniformsGPU {
    var tileWidth: UInt32
    var tileHeight: UInt32
    var fullWidth: UInt32
    var fullHeight: UInt32
    var tileTop: Int32
    var srcTop: Int32
    var srcHeight: UInt32
    var smoothMode: UInt32
    var blemishSpotCount: UInt32
    var faceWarpCount: UInt32
    var bodyBoneCount: UInt32
    var legBandCount: UInt32
    var acne: Float
    var freckles: Float
    var deShine: Float
    var wrinkles: Float
    var darkCircles: Float
    var smileLines: Float
    var smooth: Float
    var texture: Float
    var skinTone: Float
    var skinEven: Float
    var skinSatEven: Float
    var skinShadowLift: Float
    var skinRosy: Float
    var eyeBrighten: Float
    var teethWhiten: Float
    var lipTint: Float
    var filterRadiusPx: Float
    var sigmaColor: Float
    var hasLowFreq: Float = 0
    var faceAnchorCount: UInt32 = 0
    var refSkinChroma: SIMD4<Float>
  }

  private final class GPUState: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let blemishPipeline: MTLComputePipelineState?
    let skinFilterHPipeline: MTLComputePipelineState?
    let skinFilterVPipeline: MTLComputePipelineState?
    let retouchPipeline: MTLComputePipelineState
    let faceWarpPipeline: MTLComputePipelineState?
    let bgExtrapolatePipeline: MTLComputePipelineState?
    let bodyWarpPipeline: MTLComputePipelineState?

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
      self.blemishPipeline = lib.makeFunction(name: "cxoPortraitBlemish").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
      self.skinFilterHPipeline = lib.makeFunction(name: "cxoPortraitSkinFilterH").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
      self.skinFilterVPipeline = lib.makeFunction(name: "cxoPortraitSkinFilterV").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
      self.faceWarpPipeline = lib.makeFunction(name: "cxoPortraitFaceWarp").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
      self.bgExtrapolatePipeline = lib.makeFunction(name: "cxoPortraitBgExtrapolate").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
      self.bodyWarpPipeline = lib.makeFunction(name: "cxoPortraitBodyWarp").flatMap {
        try? device.makeComputePipelineState(function: $0)
      }
    }
  }

  private static let gpuState = GPUState()

  // MARK: - Optional External BiSeNet 19-Class Face Parsing Cache

  private final class BiSeNetCache: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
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

    func loadModel() -> MLModel? {
      lock.lock()
      let loadGen = generation
      lock.unlock()

      guard let resolved = ModelSpec.resolve(file: "face_parsing_512.mlpackage") else {
        invalidate(ifGeneration: loadGen)
        return nil
      }
      lock.lock()
      guard generation == loadGen else {
        lock.unlock()
        return nil
      }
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
        guard let tmp = try? MLModel.compileModel(at: resolved.url) else { return nil }
        compiledURL = tmp
        ownsCompiled = tmp
      }
      guard let model = try? MLModel(contentsOf: compiledURL, configuration: cfg) else {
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
      cachedURL = resolved.url
      cachedModel = model
      tempCompiledURL = ownsCompiled
      lock.unlock()
      if let oldTemp, oldTemp != ownsCompiled {
        try? FileManager.default.removeItem(at: oldTemp)
      }
      return model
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
      cachedURL = nil
      cachedModel = nil
      tempCompiledURL = nil
      lock.unlock()
      if let oldTemp { try? FileManager.default.removeItem(at: oldTemp) }
    }
  }

  private static let biSeNetCache = BiSeNetCache()

  // MARK: - Optional External AI Skin Retouch Cache (skin_retouch_512.mlpackage)

  private final class SkinRetouchCache: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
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

    func loadModel() -> MLModel? {
      lock.lock()
      let loadGen = generation
      lock.unlock()

      guard let resolved = ModelSpec.resolve(file: "skin_retouch_512.mlpackage") else {
        invalidate(ifGeneration: loadGen)
        return nil
      }
      lock.lock()
      guard generation == loadGen else {
        lock.unlock()
        return nil
      }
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
        guard let tmp = try? MLModel.compileModel(at: resolved.url) else { return nil }
        compiledURL = tmp
        ownsCompiled = tmp
      }
      guard let model = try? MLModel(contentsOf: compiledURL, configuration: cfg) else {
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
      cachedURL = resolved.url
      cachedModel = model
      tempCompiledURL = ownsCompiled
      lock.unlock()
      if let oldTemp, oldTemp != ownsCompiled {
        try? FileManager.default.removeItem(at: oldTemp)
      }
      return model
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
      cachedURL = nil
      cachedModel = nil
      tempCompiledURL = nil
      lock.unlock()
      if let oldTemp { try? FileManager.default.removeItem(at: oldTemp) }
    }
  }

  private static let skinRetouchCache = SkinRetouchCache()

  static func invalidateExternalModels() {
    biSeNetCache.invalidate()
    skinRetouchCache.invalidate()
  }

  // MARK: - Vision Multi-Face + 19-Point Body Pose + Person Segmentation + Optional BiSeNet

  static func detectFaces(
    in frame: LinearFrame,
    geometryKey: PortraitGeometryKey,
    interactive: Bool = false
  ) -> PortraitFaceAnalysis {
    guard let cg = makeDisplayCGImage(from: frame, maxEdge: 1024) else {
      return PortraitFaceAnalysis(
        faces: [], bodies: [], personMask: nil,
        biSeNetSkinMask: nil, biSeNetLipMask: nil, geometryKey: geometryKey
      )
    }

    let faceReq = VNDetectFaceLandmarksRequest()
    let bodyReq = VNDetectHumanBodyPoseRequest()
    let segReq = VNGeneratePersonSegmentationRequest()
    segReq.qualityLevel = interactive ? .balanced : .accurate
    segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8

    let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
    do {
      try handler.perform([faceReq, bodyReq, segReq])
    } catch {
      // Fallback: try face landmarks alone if combined request fails on older hardware.
      try? handler.perform([faceReq])
    }

    let faces = extractFaces(from: faceReq.results ?? [])
    let bodies = extractBodies(from: bodyReq.results ?? [])
    let personMask = extractPersonMask(from: segReq.results?.first, isAccurate: !interactive)

    // Optional external BiSeNet 19-class face semantic parsing (auto-fallback to Vision polygon when absent).
    var biSeNetSkin: PortraitMaskPlane? = nil
    var biSeNetLip: PortraitMaskPlane? = nil
    if !faces.isEmpty, let model = biSeNetCache.loadModel() {
      let maskScale = min(1.0, 512.0 / Double(max(frame.w, frame.h)))
      let mw = max(64, Int((Double(frame.w) * maskScale).rounded()))
      let mh = max(64, Int((Double(frame.h) * maskScale).rounded()))
      if let parsed = runBiSeNetParsing(model: model, cgImage: cg, faces: faces, maskW: mw, maskH: mh) {
        biSeNetSkin = parsed.skin
        biSeNetLip = parsed.lips
      }
    }

    return PortraitFaceAnalysis(
      faces: faces,
      bodies: bodies,
      personMask: personMask,
      biSeNetSkinMask: biSeNetSkin,
      biSeNetLipMask: biSeNetLip,
      geometryKey: geometryKey
    )
  }

  /// Upgrades cached balanced person segmentation mask to `.accurate` when exporting with body slimming active.
  static func upgradePersonMaskIfNeeded(
    _ analysis: PortraitFaceAnalysis,
    frame: LinearFrame,
    config: PortraitConfig,
    interactive: Bool
  ) -> PortraitFaceAnalysis {
    let needAccurateMask = (config.hasBodyWork && analysis.hasBodyPose) || (config.hasSkinWork && !analysis.faces.isEmpty)
    guard !interactive, needAccurateMask else { return analysis }
    if let pm = analysis.personMask, pm.isAccurate { return analysis }
    guard let cg = makeDisplayCGImage(from: frame, maxEdge: 1024) else { return analysis }
    let segReq = VNGeneratePersonSegmentationRequest()
    segReq.qualityLevel = .accurate
    segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8
    let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
    try? handler.perform([segReq])
    guard let accurateMask = extractPersonMask(from: segReq.results?.first, isAccurate: true) else {
      return analysis
    }
    return PortraitFaceAnalysis(
      faces: analysis.faces,
      bodies: analysis.bodies,
      personMask: accurateMask,
      biSeNetSkinMask: analysis.biSeNetSkinMask,
      biSeNetLipMask: analysis.biSeNetLipMask,
      geometryKey: analysis.geometryKey
    )
  }

  private static func extractFaces(from observations: [VNFaceObservation]) -> [PortraitFaceGeometry] {
    observations.compactMap { obs in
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
  }

  private static func extractBodies(from observations: [VNHumanBodyPoseObservation]) -> [PortraitBodyGeometry] {
    observations.compactMap { obs in
      guard let pts = try? obs.recognizedPoints(.all) else { return nil }
      func pt(_ key: VNHumanBodyPoseObservation.JointName, minConf: Float = 0.22) -> SIMD2<Float>? {
        guard let p = pts[key], p.confidence >= minConf else { return nil }
        let x = Float(min(1, max(0, p.location.x)))
        let y = Float(min(1, max(0, 1.0 - p.location.y)))
        return SIMD2<Float>(x, y)
      }
      let geom = PortraitBodyGeometry(
        nose: pt(.nose),
        neck: pt(.neck),
        leftShoulder: pt(.leftShoulder),
        rightShoulder: pt(.rightShoulder),
        leftElbow: pt(.leftElbow),
        rightElbow: pt(.rightElbow),
        leftWrist: pt(.leftWrist),
        rightWrist: pt(.rightWrist),
        root: pt(.root),
        leftHip: pt(.leftHip),
        rightHip: pt(.rightHip),
        leftKnee: pt(.leftKnee),
        rightKnee: pt(.rightKnee),
        leftAnkle: pt(.leftAnkle),
        rightAnkle: pt(.rightAnkle)
      )
      return geom.hasUsableSkeleton ? geom : nil
    }
  }

  private static func extractPersonMask(
    from observation: VNPixelBufferObservation?,
    isAccurate: Bool
  ) -> PortraitMaskPlane? {
    guard let pb = observation?.pixelBuffer else { return nil }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    guard w > 4, h > 4 else { return nil }

    var bytes = [UInt8](repeating: 0, count: w * h)
    let src = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<h {
      let srcRow = y * bpr
      let dstRow = y * w
      for x in 0..<w {
        bytes[dstRow + x] = src[srcRow + x]
      }
    }
    return PortraitMaskPlane(width: w, height: h, bytes: bytes, isAccurate: isAccurate)
  }

  /// Runs optional external BiSeNet 19-class face semantic parsing on 1.8x expanded crops around each face.
  /// Merges classes: skin(1), l_ear(7), r_ear(8), nose(10), neck(14), excluding hair(17), eye_g(6), eyes(4,5), brows(2,3), lips(12,13), mouth(11), hat(18).
  private static func runBiSeNetParsing(
    model: MLModel,
    cgImage: CGImage,
    faces: [PortraitFaceGeometry],
    maskW: Int,
    maskH: Int
  ) -> (skin: PortraitMaskPlane, lips: PortraitMaskPlane)? {
    guard let inputDesc = model.modelDescription.inputDescriptionsByName.first else { return nil }
    let inputName = inputDesc.key
    let inputSize = 512

    var skinPlane = [UInt8](repeating: 0, count: maskW * maskH)
    var lipPlane = [UInt8](repeating: 0, count: maskW * maskH)
    var parsedAny = false

    let imgW = CGFloat(cgImage.width)
    let imgH = CGFloat(cgImage.height)

    for face in faces.prefix(6) {
      let cx = face.bounds.midX
      let cy = face.bounds.midY
      let side = max(face.bounds.width, face.bounds.height) * 1.8
      let cropNorm = CGRect(
        x: max(0, cx - side * 0.5),
        y: max(0, cy - side * 0.48),
        width: min(1.0 - max(0, cx - side * 0.5), side),
        height: min(1.0 - max(0, cy - side * 0.48), side)
      )
      guard cropNorm.width > 0.02, cropNorm.height > 0.02 else { continue }

      let cropPx = CGRect(
        x: (cropNorm.minX * imgW).rounded(.down),
        y: (cropNorm.minY * imgH).rounded(.down),
        width: max(8, (cropNorm.width * imgW).rounded(.up)),
        height: max(8, (cropNorm.height * imgH).rounded(.up))
      ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
      guard let cropped = cgImage.cropping(to: cropPx) else { continue }

      // Render 512x512 RGB buffer for BiSeNet input.
      var rgba = [UInt8](repeating: 0, count: inputSize * inputSize * 4)
      let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
      let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(
          data: raw.baseAddress,
          width: inputSize, height: inputSize,
          bitsPerComponent: 8, bytesPerRow: inputSize * 4,
          space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: inputSize, height: inputSize))
        return true
      }
      guard ok else { continue }

      // Build MLFeatureProvider supporting either MLMultiArray [1,3,512,512] or CVPixelBuffer image input.
      let provider: MLFeatureProvider
      if inputDesc.value.type == .multiArray {
        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: inputSize), NSNumber(value: inputSize)], dataType: .float32) else {
          continue
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        let planeCount = inputSize * inputSize
        let mean: (Float, Float, Float) = (0.485, 0.456, 0.406)
        let std: (Float, Float, Float) = (0.229, 0.224, 0.225)
        for i in 0..<planeCount {
          let o = i * 4
          ptr[i] = (Float(rgba[o]) / 255.0 - mean.0) / std.0
          ptr[planeCount + i] = (Float(rgba[o + 1]) / 255.0 - mean.1) / std.1
          ptr[planeCount * 2 + i] = (Float(rgba[o + 2]) / 255.0 - mean.2) / std.2
        }
        guard let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)]) else {
          continue
        }
        provider = p
      } else if inputDesc.value.type == .image {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
          kCFAllocatorDefault, inputSize, inputSize, kCVPixelFormatType_32BGRA,
          [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
          &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else { continue }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let dstBase = CVPixelBufferGetBaseAddress(pixelBuffer) {
          let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
          let dst = dstBase.assumingMemoryBound(to: UInt8.self)
          for y in 0..<inputSize {
            for x in 0..<inputSize {
              let s = (y * inputSize + x) * 4
              let d = y * bpr + x * 4
              dst[d] = rgba[s + 2]
              dst[d + 1] = rgba[s + 1]
              dst[d + 2] = rgba[s]
              dst[d + 3] = 255
            }
          }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        guard let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]) else {
          continue
        }
        provider = p
      } else {
        continue
      }

      guard let out = try? model.prediction(from: provider) else { continue }
      // Locate first multiArray output (expected [1, 19, H, W] logits or [1, H, W] class IDs).
      guard let outArr = out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
        continue
      }

      let shape = outArr.shape.map(\.intValue)
      var outH = inputSize
      var outW = inputSize
      var classMap = [UInt8](repeating: 0, count: inputSize * inputSize)

      if shape.count == 4, shape[1] >= 15 {
        let classes = shape[1]
        outH = shape[2]
        outW = shape[3]
        classMap = [UInt8](repeating: 0, count: outW * outH)
        let strideC = outArr.strides[1].intValue
        let strideY = outArr.strides[2].intValue
        let strideX = outArr.strides[3].intValue
        if outArr.dataType == .float32 {
          let ptr = outArr.dataPointer.assumingMemoryBound(to: Float.self)
          for y in 0..<outH {
            for x in 0..<outW {
              let baseIdx = y * strideY + x * strideX
              var bestC: UInt8 = 0
              var bestV = -Float.greatestFiniteMagnitude
              for c in 0..<classes {
                let v = ptr[c * strideC + baseIdx]
                if v > bestV { bestV = v; bestC = UInt8(c) }
              }
              classMap[y * outW + x] = bestC
            }
          }
        } else {
          for y in 0..<outH {
            for x in 0..<outW {
              var bestC: UInt8 = 0
              var bestV = -Double.greatestFiniteMagnitude
              for c in 0..<classes {
                let v = outArr[[0, NSNumber(value: c), NSNumber(value: y), NSNumber(value: x)]].doubleValue
                if v > bestV { bestV = v; bestC = UInt8(c) }
              }
              classMap[y * outW + x] = bestC
            }
          }
        }
      } else if shape.count >= 2 {
        outH = shape[shape.count - 2]
        outW = shape[shape.count - 1]
        classMap = [UInt8](repeating: 0, count: outW * outH)
        for y in 0..<outH {
          for x in 0..<outW {
            let idx = y * outW + x
            classMap[idx] = UInt8(min(255, max(0, outArr[idx].intValue)))
          }
        }
      } else {
        continue
      }

      // Composite parsed classes back into full-frame mask coordinates.
      let x0 = max(0, Int((cropNorm.minX * CGFloat(maskW)).rounded(.down)))
      let x1 = min(maskW - 1, Int((cropNorm.maxX * CGFloat(maskW)).rounded(.up)))
      let y0 = max(0, Int((cropNorm.minY * CGFloat(maskH)).rounded(.down)))
      let y1 = min(maskH - 1, Int((cropNorm.maxY * CGFloat(maskH)).rounded(.up)))
      guard x1 > x0, y1 > y0 else { continue }

      for my in y0...y1 {
        let ny = (CGFloat(my) + 0.5) / CGFloat(maskH)
        let ly = (ny - cropNorm.minY) / cropNorm.height
        let py = min(outH - 1, max(0, Int((ly * CGFloat(outH)).rounded(.down))))
        for mx in x0...x1 {
          let nx = (CGFloat(mx) + 0.5) / CGFloat(maskW)
          let lx = (nx - cropNorm.minX) / cropNorm.width
          let px = min(outW - 1, max(0, Int((lx * CGFloat(outW)).rounded(.down))))
          let cls = classMap[py * outW + px]
          // CelebAMask-HQ 19-class IDs:
          // 1:skin, 7:l_ear, 8:r_ear, 10:nose, 14:neck -> skin
          // 12:u_lip, 13:l_lip -> lips
          // 2,3:brows, 4,5:eyes, 6:eye_g(glasses), 11:mouth, 17:hair, 18:hat -> excluded
          if cls == 1 || cls == 7 || cls == 8 || cls == 10 || cls == 14 {
            skinPlane[my * maskW + mx] = 255
          } else if cls == 12 || cls == 13 {
            lipPlane[my * maskW + mx] = 255
          }
        }
      }
      parsedAny = true
    }

    guard parsedAny else { return nil }
    let softSkin = boxBlur(skinPlane, width: maskW, height: maskH, radius: 2)
    let softLip = boxBlur(lipPlane, width: maskW, height: maskH, radius: 1)
    return (
      PortraitMaskPlane(width: maskW, height: maskH, bytes: softSkin, isAccurate: true),
      PortraitMaskPlane(width: maskW, height: maskH, bytes: softLip, isAccurate: true)
    )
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

  // MARK: - Main 4-Pass Retouch Pipeline (Runs after film dev & geometry, before film grain)

  static func apply(
    _ frame: LinearFrame,
    config: PortraitConfig,
    analysis: PortraitFaceAnalysis,
    interactive: Bool = false,
    progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    let hasFaces = !analysis.faces.isEmpty
    let hasBodies = !analysis.bodies.isEmpty
    let hasManualSpots = !config.blemishSpots.isEmpty
    guard config.isActive, (hasFaces || (hasBodies && config.hasBodyWork) || hasManualSpots) else {
      return frame
    }
    guard let state = gpuState else { return frame }

    try progress(0.05)

    // Rasterize compact 512px RGBA8 facial/body protection & regional masks once per render.
    let maskScale = min(1.0, 512.0 / Double(max(frame.w, frame.h)))
    let mw = max(64, Int((Double(frame.w) * maskScale).rounded()))
    let mh = max(64, Int((Double(frame.h) * maskScale).rounded()))
    let (maskABytes, maskBBytes, maskCBytes) = buildMasks(
      faces: analysis.faces,
      personMask: analysis.personMask,
      biSeNetSkin: analysis.biSeNetSkinMask,
      biSeNetLips: analysis.biSeNetLipMask,
      width: mw,
      height: mh
    )

    guard let maskATex = makeRGBA8Texture(device: state.device, width: mw, height: mh, bytes: maskABytes),
          let maskBTex = makeRGBA8Texture(device: state.device, width: mw, height: mh, bytes: maskBBytes),
          let maskCTex = makeRGBA8Texture(device: state.device, width: mw, height: mh, bytes: maskCBytes)
    else { return frame }
    defer {
      MetalTexturePool.shared.checkin(maskATex)
      MetalTexturePool.shared.checkin(maskBTex)
      MetalTexturePool.shared.checkin(maskCTex)
    }

    // Prepare control point buffers for Pass 1 (blemish spots), Pass 3 (face warp), Pass 4 (body warp).
    let aspect = Float(frame.w) / max(1, Float(frame.h))
    let blemishSpotsGPU: [BlemishSpotGPU] = config.blemishSpots.prefix(64).map { sp in
      BlemishSpotGPU(center: SIMD2<Float>(sp.x, sp.y), radius: max(0.003, sp.radius), aspect: aspect)
    }
    let faceWarpsGPU = hasFaces ? buildFaceWarpPoints(faces: analysis.faces, config: config, width: frame.w, height: frame.h) : []
    let bodyBonesGPU = hasBodies ? buildBodyBones(bodies: analysis.bodies, faces: analysis.faces, config: config, width: frame.w, height: frame.h) : []
    let legBandsGPU = hasBodies ? buildLegBands(bodies: analysis.bodies, config: config) : []

    let useBlemishPass = state.blemishPipeline != nil && (
      (hasFaces && (config.acne > 0.001 || config.freckles > 0.001 || config.deShine > 0.001 || config.wrinkles > 0.001))
      || !blemishSpotsGPU.isEmpty
    )
    let useSkinPass = hasFaces && (
      config.smooth > 0.001 || abs(config.skinTone) > 0.001 || config.skinEven > 0.001 ||
      config.skinSatEven > 0.001 || config.skinShadowLift > 0.001 ||
      config.skinRosy > 0.001 || config.darkCircles > 0.001 || config.smileLines > 0.001 ||
      config.eyeBrighten > 0.001 || config.teethWhiten > 0.001 || config.lipTint > 0.001
    )
    let useFaceWarp = !faceWarpsGPU.isEmpty && state.faceWarpPipeline != nil
    let useBodyWarp = (!bodyBonesGPU.isEmpty || !legBandsGPU.isEmpty) && state.bodyWarpPipeline != nil && state.bgExtrapolatePipeline != nil

    guard useBlemishPass || useSkinPass || useFaceWarp || useBodyWarp else { return frame }

    // Compute bilateral / neutral-gray filter radius scaled to detected face width.
    let avgFaceWidth: Float = hasFaces
      ? (analysis.faces.map { Float($0.bounds.width) }.reduce(0, +) / Float(analysis.faces.count))
      : 0.18
    let facePx = max(32.0, avgFaceWidth * Float(frame.w))
    let filterRadiusPx = min(32.0, max(2.5, facePx * 0.030))
    let needSkinAnchor = hasFaces && (
      config.smooth > 0.001 || config.skinEven > 0.001 || config.skinSatEven > 0.001 ||
      config.skinShadowLift > 0.001 || abs(config.skinTone) > 0.001 || config.skinRosy > 0.001
    )
    let faceAnchorsGPU: [FaceSkinAnchorGPU] = needSkinAnchor
      ? sampleFaceSkinAnchors(frame: frame, faces: analysis.faces)
      : []
    let refSkinChroma = (faceAnchorsGPU.count == 1) ? faceAnchorsGPU[0].refLch : SIMD4<Float>(0, 0, 0, 0)
    let hasInvalidAnchor = faceAnchorsGPU.isEmpty || faceAnchorsGPU.contains(where: { $0.refLch.w < 0.5 })
    let needsFallbackReference = hasInvalidAnchor && (config.skinEven > 0.001 || config.skinSatEven > 0.001)
    let needLowFreq = config.smooth > 0.001 || config.skinShadowLift > 0.001 ||
      config.darkCircles > 0.001 || config.smileLines > 0.001 || needsFallbackReference

    // Execute Pass 1..3 (face/skin/blemish/faceWarp) in one tiled sweep, then Pass 4 (bodyWarp) if active.
    var working = frame

    // Optional external AI skin retouch channel (low-frequency residual backfill preserving 48MP pores).
    if hasFaces && !interactive && config.acne > 0.001, let skinModel = skinRetouchCache.loadModel() {
      try progress(0.06)
      working = try applyAISkinRetouchResidual(
        working,
        faces: analysis.faces,
        maskABytes: maskABytes,
        maskW: mw,
        maskH: mh,
        acneStrength: config.acne,
        model: skinModel
      )
    }
    let hasStage123 = useBlemishPass || useSkinPass || useFaceWarp
    let stage123ProgressSpan = useBodyWarp ? 0.55 : 0.88
    let maxTilePixels = 2_000_000

    if hasStage123 {
      let filterPad = (useSkinPass && needLowFreq) ? Int(ceil(filterRadiusPx * 2.15)) + 2 : 0
      let blemishAutoPad = (useBlemishPass && hasFaces && (config.acne > 0.001 || config.freckles > 0.001 || config.deShine > 0.001 || config.wrinkles > 0.001))
        ? Int(ceil(max(2.2, filterRadiusPx * 1.45))) + 2 : 0
      let maxManualSpotRad = blemishSpotsGPU.map(\.radius).max() ?? 0
      let manualSpotPad = maxManualSpotRad > 0 ? Int(ceil(maxManualSpotRad * 1.78 * aspect * Float(working.h))) + 2 : 0
      let blemishPad = max(blemishAutoPad, manualSpotPad)
      let warpPad = useFaceWarp ? Int(ceil(facePx * 0.06)) + 8 : 0
      let pad = min(working.h / 2, filterPad + blemishPad + warpPad + 4)
      let tileH = min(working.h, 1024, max(1, maxTilePixels / max(1, working.w)))

      let spotBuffer = makeBuffer(device: state.device, array: blemishSpotsGPU)
      let faceWarpBuffer = makeBuffer(device: state.device, array: faceWarpsGPU)
      let faceAnchorBuffer = makeBuffer(device: state.device, array: faceAnchorsGPU)
      guard (blemishSpotsGPU.isEmpty || spotBuffer != nil),
            (faceWarpsGPU.isEmpty || faceWarpBuffer != nil),
            (faceAnchorsGPU.isEmpty || faceAnchorBuffer != nil)
      else { throw HookError.storage }

      let dst = try LinearFrame(working.w, working.h)
      var rowUpload = [Float](repeating: 0, count: working.w * min(working.h, tileH + pad * 2) * 4)
      var rowDownload = [Float](repeating: 0, count: working.w * tileH * 4)

      let totalTiles = (working.h + tileH - 1) / tileH
      var tileIdx = 0

      for tileTop in stride(from: 0, to: working.h, by: tileH) {
        try progress(0.08 + stage123ProgressSpan * Double(tileIdx) / Double(max(1, totalTiles)))
        let curH = min(tileH, working.h - tileTop)
        let srcTop = max(0, tileTop - pad)
        let srcBot = min(working.h, tileTop + curH + pad)
        let srcH = srcBot - srcTop

        try autoreleasepool {
          var checkedOut: [MTLTexture] = []
          defer {
            for tex in checkedOut {
              MetalTexturePool.shared.checkin(tex)
            }
          }
          func checkout(height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
            guard let tex = makeRGBA32FTexture(device: state.device, width: working.w, height: height, usage: usage) else {
              throw HookError.storage
            }
            checkedOut.append(tex)
            return tex
          }

          if rowUpload.count < working.w * srcH * 4 {
            rowUpload = [Float](repeating: 0, count: working.w * srcH * 4)
          }
          uploadSlice(frame: working, srcTop: srcTop, srcH: srcH, scratch: &rowUpload)
          let srcTex = try checkout(height: srcH, usage: [.shaderRead])
          let dstTex = try checkout(height: curH, usage: [.shaderWrite])
          replaceRGBA32F(srcTex, width: working.w, height: srcH, bytes: rowUpload)

          var currentTex: MTLTexture = srcTex

          var u = makeUniforms(
            tileWidth: working.w, tileHeight: curH, fullWidth: working.w, fullHeight: working.h,
            tileTop: tileTop, srcTop: srcTop, srcHeight: srcH,
            config: config, filterRadiusPx: filterRadiusPx, refSkinChroma: refSkinChroma,
            faceAnchorCount: faceAnchorsGPU.count,
            blemishSpotCount: blemishSpotsGPU.count, faceWarpCount: faceWarpsGPU.count,
            bodyBoneCount: 0, legBandCount: 0
          )

          guard let cmd = state.queue.makeCommandBuffer() else { throw HookError.storage }

          // Pass 1: Blemish / Acne / Freckles / DeShine / Wrinkles / Manual Spots (BEFORE smoothing)
          if useBlemishPass, let pipe = state.blemishPipeline {
            let bTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
            guard let enc = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
            enc.setComputePipelineState(pipe)
            enc.setTexture(currentTex, index: 0)
            enc.setTexture(maskATex, index: 1)
            enc.setTexture(maskCTex, index: 2)
            enc.setTexture(bTex, index: 3)
            enc.setBytes(&u, length: MemoryLayout<UniformsGPU>.stride, index: 0)
            if let spotBuffer {
              enc.setBuffer(spotBuffer, offset: 0, index: 1)
            } else {
              var dummy = BlemishSpotGPU(center: .zero, radius: 0, aspect: 1)
              enc.setBytes(&dummy, length: MemoryLayout<BlemishSpotGPU>.stride, index: 1)
            }
            dispatch2D(enc, pipeline: pipe, width: working.w, height: srcH)
            enc.endEncoding()
            currentTex = bTex
          }

          if useSkinPass {
            let targetH = useFaceWarp ? srcH : curH
            var uSkin = u
            uSkin.hasLowFreq = needLowFreq ? 1 : 0
            if useFaceWarp {
              uSkin.tileTop = Int32(srcTop)
              uSkin.tileHeight = UInt32(srcH)
            }

            var lowTex: MTLTexture = currentTex
            var macroTex: MTLTexture = currentTex
            if needLowFreq {
              guard let hPipe = state.skinFilterHPipeline,
                    let vPipe = state.skinFilterVPipeline
              else { throw HookError.storage }
              let lowHTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
              let macroHTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
              let outLowTex = try checkout(height: targetH, usage: [.shaderRead, .shaderWrite])
              let outMacroTex = try checkout(height: targetH, usage: [.shaderRead, .shaderWrite])
              guard let encH = cmd.makeComputeCommandEncoder() else { throw HookError.storage }

              encH.setComputePipelineState(hPipe)
              encH.setTexture(currentTex, index: 0)
              encH.setTexture(lowHTex, index: 1)
              encH.setTexture(macroHTex, index: 2)
              encH.setBytes(&uSkin, length: MemoryLayout<UniformsGPU>.stride, index: 0)
              dispatch2D(encH, pipeline: hPipe, width: working.w, height: srcH)
              encH.endEncoding()

              guard let encV = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
              encV.setComputePipelineState(vPipe)
              encV.setTexture(currentTex, index: 0)
              encV.setTexture(lowHTex, index: 1)
              encV.setTexture(macroHTex, index: 2)
              encV.setTexture(outLowTex, index: 3)
              encV.setTexture(outMacroTex, index: 4)
              encV.setBytes(&uSkin, length: MemoryLayout<UniformsGPU>.stride, index: 0)
              dispatch2D(encV, pipeline: vPipe, width: working.w, height: targetH)
              encV.endEncoding()

              lowTex = outLowTex
              macroTex = outMacroTex
            }

            if useFaceWarp, let warpPipe = state.faceWarpPipeline, let faceWarpBuffer {
              let skinTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
              guard let encSkin = cmd.makeComputeCommandEncoder() else { throw HookError.storage }

              encSkin.setComputePipelineState(state.retouchPipeline)
              encSkin.setTexture(currentTex, index: 0)
              encSkin.setTexture(lowTex, index: 1)
              encSkin.setTexture(macroTex, index: 2)
              encSkin.setTexture(maskATex, index: 3)
              encSkin.setTexture(maskBTex, index: 4)
              encSkin.setTexture(maskCTex, index: 5)
              encSkin.setTexture(skinTex, index: 6)
              encSkin.setBytes(&uSkin, length: MemoryLayout<UniformsGPU>.stride, index: 0)
              if let faceAnchorBuffer {
                encSkin.setBuffer(faceAnchorBuffer, offset: 0, index: 1)
              } else {
                var dummy = FaceSkinAnchorGPU(refLch: .zero, centerAndSize: .zero)
                encSkin.setBytes(&dummy, length: MemoryLayout<FaceSkinAnchorGPU>.stride, index: 1)
              }
              dispatch2D(encSkin, pipeline: state.retouchPipeline, width: working.w, height: srcH)
              encSkin.endEncoding()

              var uWarp = u
              uWarp.srcTop = Int32(srcTop)
              uWarp.srcHeight = UInt32(srcH)
              let wTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
              guard let encWarp = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
              encWarp.setComputePipelineState(warpPipe)
              encWarp.setTexture(skinTex, index: 0)
              encWarp.setTexture(maskBTex, index: 1)
              encWarp.setTexture(wTex, index: 2)
              encWarp.setBytes(&uWarp, length: MemoryLayout<UniformsGPU>.stride, index: 0)
              encWarp.setBuffer(faceWarpBuffer, offset: 0, index: 1)
              dispatch2D(encWarp, pipeline: warpPipe, width: working.w, height: srcH)
              encWarp.endEncoding()

              cmd.commit()
              cmd.waitUntilCompleted()
              guard cmd.status == .completed else { throw HookError.storage }

              downloadSlice(tex: wTex, yOffset: tileTop - srcTop, width: working.w, curH: curH, tileTop: tileTop, scratch: &rowDownload, into: dst)
            } else {
              guard let encSkin = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
              encSkin.setComputePipelineState(state.retouchPipeline)
              encSkin.setTexture(currentTex, index: 0)
              encSkin.setTexture(lowTex, index: 1)
              encSkin.setTexture(macroTex, index: 2)
              encSkin.setTexture(maskATex, index: 3)
              encSkin.setTexture(maskBTex, index: 4)
              encSkin.setTexture(maskCTex, index: 5)
              encSkin.setTexture(dstTex, index: 6)
              encSkin.setBytes(&uSkin, length: MemoryLayout<UniformsGPU>.stride, index: 0)
              if let faceAnchorBuffer {
                encSkin.setBuffer(faceAnchorBuffer, offset: 0, index: 1)
              } else {
                var dummy = FaceSkinAnchorGPU(refLch: .zero, centerAndSize: .zero)
                encSkin.setBytes(&dummy, length: MemoryLayout<FaceSkinAnchorGPU>.stride, index: 1)
              }
              dispatch2D(encSkin, pipeline: state.retouchPipeline, width: working.w, height: curH)
              encSkin.endEncoding()

              cmd.commit()
              cmd.waitUntilCompleted()
              guard cmd.status == .completed else { throw HookError.storage }

              downloadSlice(tex: dstTex, yOffset: 0, width: working.w, curH: curH, tileTop: tileTop, scratch: &rowDownload, into: dst)
            }
          } else if useFaceWarp, let warpPipe = state.faceWarpPipeline, let faceWarpBuffer {
            let wTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
            guard let encWarp = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
            encWarp.setComputePipelineState(warpPipe)
            encWarp.setTexture(currentTex, index: 0)
            encWarp.setTexture(maskBTex, index: 1)
            encWarp.setTexture(wTex, index: 2)
            encWarp.setBytes(&u, length: MemoryLayout<UniformsGPU>.stride, index: 0)
            encWarp.setBuffer(faceWarpBuffer, offset: 0, index: 1)
            dispatch2D(encWarp, pipeline: warpPipe, width: working.w, height: srcH)
            encWarp.endEncoding()

            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { throw HookError.storage }

            downloadSlice(tex: wTex, yOffset: tileTop - srcTop, width: working.w, curH: curH, tileTop: tileTop, scratch: &rowDownload, into: dst)
          } else {
            // Only Pass 1 (blemish) ran into currentTex (srcH).
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { throw HookError.storage }

            downloadSlice(tex: currentTex, yOffset: tileTop - srcTop, width: working.w, curH: curH, tileTop: tileTop, scratch: &rowDownload, into: dst)
          }
        }
        tileIdx += 1
      }
      working = dst
    }

    // Pass 4: Skeleton-Driven Body Slimming + Leg Lengthen + Background Anti-Warp Protection
    if useBodyWarp, let bgPipe = state.bgExtrapolatePipeline, let bodyPipe = state.bodyWarpPipeline {
      let baseProgress = hasStage123 ? 0.65 : 0.10
      let spanProgress = hasStage123 ? 0.32 : 0.85

      // Vertical padding covers leg lengthening (~10% height) + background extrapolation (~5% width).
      let vPad = max(48, Int(ceil(Float(working.h) * (legBandsGPU.isEmpty ? 0.05 : 0.12))))
      let tileH = min(working.h, 1024, max(1, maxTilePixels / max(1, working.w)))

      let boneBuffer = makeBuffer(device: state.device, array: bodyBonesGPU)
      let legBuffer = makeBuffer(device: state.device, array: legBandsGPU)
      guard (bodyBonesGPU.isEmpty || boneBuffer != nil),
            (legBandsGPU.isEmpty || legBuffer != nil)
      else { throw HookError.storage }

      let dst = try LinearFrame(working.w, working.h)
      var rowUpload = [Float](repeating: 0, count: working.w * min(working.h, tileH + vPad * 2) * 4)
      var rowDownload = [Float](repeating: 0, count: working.w * tileH * 4)

      let totalTiles = (working.h + tileH - 1) / tileH
      var tileIdx = 0

      for tileTop in stride(from: 0, to: working.h, by: tileH) {
        try progress(baseProgress + spanProgress * Double(tileIdx) / Double(max(1, totalTiles)))
        let curH = min(tileH, working.h - tileTop)
        let srcTop = max(0, tileTop - vPad)
        let srcBot = min(working.h, tileTop + curH + vPad)
        let srcH = srcBot - srcTop

        try autoreleasepool {
          var checkedOut: [MTLTexture] = []
          defer {
            for tex in checkedOut {
              MetalTexturePool.shared.checkin(tex)
            }
          }
          func checkout(height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
            guard let tex = makeRGBA32FTexture(device: state.device, width: working.w, height: height, usage: usage) else {
              throw HookError.storage
            }
            checkedOut.append(tex)
            return tex
          }

          if rowUpload.count < working.w * srcH * 4 {
            rowUpload = [Float](repeating: 0, count: working.w * srcH * 4)
          }
          uploadSlice(frame: working, srcTop: srcTop, srcH: srcH, scratch: &rowUpload)
          let srcTex = try checkout(height: srcH, usage: [.shaderRead])
          let bgTex = try checkout(height: srcH, usage: [.shaderRead, .shaderWrite])
          let dstTex = try checkout(height: curH, usage: [.shaderWrite])
          replaceRGBA32F(srcTex, width: working.w, height: srcH, bytes: rowUpload)

          var u = makeUniforms(
            tileWidth: working.w, tileHeight: curH, fullWidth: working.w, fullHeight: working.h,
            tileTop: tileTop, srcTop: srcTop, srcHeight: srcH,
            config: config, filterRadiusPx: filterRadiusPx, refSkinChroma: refSkinChroma,
            faceAnchorCount: 0,
            blemishSpotCount: 0, faceWarpCount: 0,
            bodyBoneCount: bodyBonesGPU.count, legBandCount: legBandsGPU.count
          )

          guard let cmd = state.queue.makeCommandBuffer(),
                let encBg = cmd.makeComputeCommandEncoder()
          else { throw HookError.storage }

          // 4A: Extrapolate clean background into person rim strip.
          encBg.setComputePipelineState(bgPipe)
          encBg.setTexture(srcTex, index: 0)
          encBg.setTexture(maskCTex, index: 1)
          encBg.setTexture(bgTex, index: 2)
          encBg.setBytes(&u, length: MemoryLayout<UniformsGPU>.stride, index: 0)
          dispatch2D(encBg, pipeline: bgPipe, width: working.w, height: srcH)
          encBg.endEncoding()

          // 4B: Skeleton body warp + anti-warp background composite.
          guard let encBody = cmd.makeComputeCommandEncoder() else { throw HookError.storage }
          encBody.setComputePipelineState(bodyPipe)
          encBody.setTexture(srcTex, index: 0)
          encBody.setTexture(bgTex, index: 1)
          encBody.setTexture(maskCTex, index: 2)
          encBody.setTexture(dstTex, index: 3)
          encBody.setBytes(&u, length: MemoryLayout<UniformsGPU>.stride, index: 0)
          if let boneBuffer {
            encBody.setBuffer(boneBuffer, offset: 0, index: 1)
          } else {
            var dummy = BodyBoneGPU(p0: .zero, p1: .zero, radius: 0, strength: 0, aspect: 1, kind: 0)
            encBody.setBytes(&dummy, length: MemoryLayout<BodyBoneGPU>.stride, index: 1)
          }
          if let legBuffer {
            encBody.setBuffer(legBuffer, offset: 0, index: 2)
          } else {
            var dummy = LegBandGPU(hipY: 0, ankleY: 0, strength: 0)
            encBody.setBytes(&dummy, length: MemoryLayout<LegBandGPU>.stride, index: 2)
          }
          dispatch2D(encBody, pipeline: bodyPipe, width: working.w, height: curH)
          encBody.endEncoding()

          cmd.commit()
          cmd.waitUntilCompleted()
          guard cmd.status == .completed else { throw HookError.storage }

          downloadSlice(tex: dstTex, yOffset: 0, width: working.w, curH: curH, tileTop: tileTop, scratch: &rowDownload, into: dst)
        }
        tileIdx += 1
      }
      working = dst
    }

    try progress(1.0)
    return working
  }

  // MARK: - Reference Cheek Skin Sampling (Oklch Robust Trimmed Median)

  private static func srgbToLinearChannel(_ v: Float) -> Float {
    let c = min(1, max(0, v))
    return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
  }

  private static func srgbToOklch(_ c: SIMD3<Float>) -> SIMD3<Float> {
    let r = srgbToLinearChannel(c.x)
    let g = srgbToLinearChannel(c.y)
    let b = srgbToLinearChannel(c.z)
    let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
    let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
    let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
    let l_ = cbrt(max(0, l))
    let m_ = cbrt(max(0, m))
    let s_ = cbrt(max(0, s))
    let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
    let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
    let bLab = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
    let C = hypot(a, bLab)
    let h = atan2(bLab, a)
    return SIMD3<Float>(L, C, h)
  }

  private static func trimmedMean(_ values: [Float]) -> Float {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let n = sorted.count
    if n < 6 { return sorted[n / 2] }
    let lo = n / 5
    let hi = n - lo
    var sum: Float = 0
    for i in lo..<hi { sum += sorted[i] }
    return sum / Float(max(1, hi - lo))
  }

  private static func sampleSingleFaceCheekSkin(frame: LinearFrame, face: PortraitFaceGeometry) -> SIMD4<Float> {
    var lSamples: [Float] = []
    var cSamples: [Float] = []
    var cosHSamples: [Float] = []
    var sinHSamples: [Float] = []
    lSamples.reserveCapacity(75)
    cSamples.reserveCapacity(75)
    cosHSamples.reserveCapacity(75)
    sinHSamples.reserveCapacity(75)

    let cx = Float(face.bounds.midX)
    let cy = Float(face.bounds.midY)
    let fw = Float(face.bounds.width)
    let fh = Float(face.bounds.height)
    let samplePoints = [
      SIMD2<Float>(cx - fw * 0.24, cy + fh * 0.06),
      SIMD2<Float>(cx + fw * 0.24, cy + fh * 0.06),
      SIMD2<Float>(cx, cy - fh * 0.28)
    ]
    for pt in samplePoints {
      let px = min(frame.w - 1, max(0, Int(pt.x * Float(frame.w))))
      let py = min(frame.h - 1, max(0, Int(pt.y * Float(frame.h))))
      for dy in -2...2 {
        let sy = min(frame.h - 1, max(0, py + dy * 2))
        for dx in -2...2 {
          let sx = min(frame.w - 1, max(0, px + dx * 2))
          let c = frame[sy * frame.w + sx]
          let y = 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
          guard y > 0.20 && y < 0.86 && c.x > c.z else { continue }
          let lch = srgbToOklch(SIMD3<Float>(c.x, c.y, c.z))
          // Exclude specular whiteouts, deep shadows, and extreme non-skin chroma outliers.
          guard lch.x > 0.30 && lch.x < 0.90 && lch.y > 0.015 && lch.y < 0.22 else { continue }
          lSamples.append(lch.x)
          cSamples.append(lch.y)
          cosHSamples.append(cos(lch.z))
          sinHSamples.append(sin(lch.z))
        }
      }
    }
    guard lSamples.count >= 6 else { return SIMD4<Float>(0, 0, 0, 0) }
    let lRef = trimmedMean(lSamples)
    let cRef = trimmedMean(cSamples)
    let cosAvg = trimmedMean(cosHSamples)
    let sinAvg = trimmedMean(sinHSamples)
    guard hypot(cosAvg, sinAvg) > 1e-4 else { return SIMD4<Float>(0, 0, 0, 0) }
    let hRef = atan2(sinAvg, cosAvg)
    return SIMD4<Float>(lRef, cRef, hRef, 1.0)
  }

  private static func sampleFaceSkinAnchors(frame: LinearFrame, faces: [PortraitFaceGeometry]) -> [FaceSkinAnchorGPU] {
    var anchors: [FaceSkinAnchorGPU] = []
    anchors.reserveCapacity(faces.count)
    for face in faces {
      // Preserve spatial slot for every Vision-masked face (even when cheek sampling fails, refLch.w == 0)
      // so another person's anchor never bleeds onto this face in large group portraits (> 6 faces).
      let refLch = sampleSingleFaceCheekSkin(frame: frame, face: face)
      let centerAndSize = SIMD4<Float>(
        Float(face.bounds.midX),
        Float(face.bounds.midY),
        max(0.04, Float(face.bounds.width)),
        max(0.04, Float(face.bounds.height))
      )
      anchors.append(FaceSkinAnchorGPU(refLch: refLch, centerAndSize: centerAndSize))
    }
    return anchors
  }

  // MARK: - Facial & Body Mask Rasterization

  /// Builds three RGBA8 mask buffers at compact resolution:
  /// - maskA: R = skin (BiSeNet or Vision polygon + soft neck extension), G = darkCircles, B = smileLines, A = eyeIris
  /// - maskB: R = teeth, G = sclera, B = face slimGuard, A = lips
  /// - maskC: R = wrinkles (forehead + crow's feet), G = personMask, B = bodySkinAllow, A = 0
  private static func buildMasks(
    faces: [PortraitFaceGeometry],
    personMask: PortraitMaskPlane?,
    biSeNetSkin: PortraitMaskPlane?,
    biSeNetLips: PortraitMaskPlane?,
    width w: Int,
    height h: Int
  ) -> ([UInt8], [UInt8], [UInt8]) {
    let count = w * h
    var skin = [UInt8](repeating: 0, count: count)
    var darkCircles = [UInt8](repeating: 0, count: count)
    var smileLines = [UInt8](repeating: 0, count: count)
    var iris = [UInt8](repeating: 0, count: count)
    var teeth = [UInt8](repeating: 0, count: count)
    var sclera = [UInt8](repeating: 0, count: count)
    var slimGuard = [UInt8](repeating: 0, count: count)
    var lips = [UInt8](repeating: 0, count: count)
    var wrinkles = [UInt8](repeating: 0, count: count)
    var person = [UInt8](repeating: 0, count: count)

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

    let avgFaceW = faces.isEmpty
      ? CGFloat(w) * 0.2
      : faces.map { CGFloat($0.bounds.width) * CGFloat(w) }.reduce(0, +) / CGFloat(faces.count)
    let skinBlur = max(2, min(14, Int((avgFaceW * 0.045).rounded())))

    // Hard protection cut on eyes/lips so feathering never bleeds blur onto eyelashes or lip borders.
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

    // 1. Skin mask: prefer BiSeNet 19-class semantic parsing when available; otherwise Vision polygon + soft neck extension.
    if let biSkin = biSeNetSkin {
      skin = resamplePlane(biSkin, toWidth: w, toHeight: h)
    } else if !faces.isEmpty {
      let rawSkin = renderGray { ctx in
        for face in faces {
          let fw = CGFloat(face.bounds.width) * CGFloat(w)
          let fh = CGFloat(face.bounds.height) * CGFloat(h)
          ctx.setFillColor(gray: 1, alpha: 1)

          if face.faceContour.count >= 5 {
            var contour = toCG(face.faceContour)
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

          // Soft downward neck extension below chin so face-to-neck retouching transitions naturally.
          let neckRect = CGRect(
            x: CGFloat(face.bounds.midX) * CGFloat(w) - fw * 0.28,
            y: CGFloat(face.bounds.maxY) * CGFloat(h) - fh * 0.08,
            width: fw * 0.56,
            height: fh * 0.42
          )
          ctx.setFillColor(gray: 0.72, alpha: 1)
          ctx.fillEllipse(in: neckRect)

          // Strict exclusion: eyes (expanded for eyelashes), eyebrows, lips, nostrils.
          ctx.setFillColor(gray: 0, alpha: 1)
          ctx.setStrokeColor(gray: 0, alpha: 1)
          ctx.setLineJoin(.round)
          ctx.setLineCap(.round)

          let eyeStroke = max(2.0, fw * 0.048)
          for eye in [face.leftEye, face.rightEye] where eye.count >= 3 {
            let pts = toCG(eye)
            addPolygon(ctx, pts); ctx.fillPath()
            addPolygon(ctx, pts); ctx.setLineWidth(eyeStroke); ctx.strokePath()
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
            addPolygon(ctx, pts); ctx.fillPath()
            addPolygon(ctx, pts); ctx.setLineWidth(max(1.5, fw * 0.028)); ctx.strokePath()
          }

          if face.nose.count >= 3 {
            let pts = toCG(face.nose)
            addPolygon(ctx, pts, close: false)
            ctx.setLineWidth(max(1.5, fw * 0.03))
            ctx.strokePath()
          }
        }
      }
      skin = boxBlur(rawSkin, width: w, height: h, radius: skinBlur)
    }

    for i in 0..<count {
      let keep = 255 - Int(protectBlur[i])
      skin[i] = UInt8((Int(skin[i]) * keep) / 255)
    }

    if !faces.isEmpty {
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

      // 3. Nasolabial smile line capsules.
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
          ctx.setLineWidth(max(2.0, fw * 0.055))
          ctx.beginPath()
          ctx.move(to: CGPoint(x: noseL.x - fw * 0.025, y: noseL.y + fw * 0.01))
          ctx.addLine(to: CGPoint(x: lipL.x - fw * 0.035, y: lipL.y + fw * 0.02))
          ctx.strokePath()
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
              center = CGPoint(
                x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count),
                y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count)
              )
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

      // 5. Open-mouth teeth region & lip tint region.
      let rawTeeth = renderGray { ctx in
        ctx.setFillColor(gray: 1, alpha: 1)
        for face in faces where face.innerLips.count >= 4 {
          let pts = toCG(face.innerLips)
          let minY = pts.map(\.y).min() ?? 0
          let maxY = pts.map(\.y).max() ?? 0
          let fh = CGFloat(face.bounds.height) * CGFloat(h)
          if (maxY - minY) > max(2.0, fh * 0.03) {
            addPolygon(ctx, pts)
            ctx.fillPath()
          }
        }
      }
      teeth = boxBlur(rawTeeth, width: w, height: h, radius: 1)

      if let biLips = biSeNetLips {
        lips = resamplePlane(biLips, toWidth: w, toHeight: h)
      } else {
        let rawLips = renderGray { ctx in
          for face in faces where face.outerLips.count >= 3 {
            ctx.setFillColor(gray: 1, alpha: 1)
            addPolygon(ctx, toCG(face.outerLips))
            ctx.fillPath()
            if face.innerLips.count >= 3 {
              ctx.setFillColor(gray: 0, alpha: 1)
              addPolygon(ctx, toCG(face.innerLips))
              ctx.fillPath()
            }
          }
        }
        lips = boxBlur(rawLips, width: w, height: h, radius: 1)
      }

      // 6. Forehead + crow's feet wrinkle mask.
      let rawWrinkles = renderGray { ctx in
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineCap(.round)
        for face in faces {
          let fw = CGFloat(face.bounds.width) * CGFloat(w)
          let fh = CGFloat(face.bounds.height) * CGFloat(h)
          // Forehead horizontal band above eyebrows.
          let brows = toCG(face.leftEyebrow + face.rightEyebrow)
          let browTop = brows.map(\.y).min() ?? (CGFloat(face.bounds.minY) * CGFloat(h) + fh * 0.18)
          let foreheadBand = CGRect(
            x: CGFloat(face.bounds.minX) * CGFloat(w) + fw * 0.14,
            y: max(0, browTop - fh * 0.24),
            width: fw * 0.72,
            height: fh * 0.20
          )
          ctx.fillEllipse(in: foreheadBand)

          // Crow's feet outer eye corner fans.
          if face.leftEye.count >= 3 {
            let pts = toCG(face.leftEye)
            if let outer = pts.min(by: { $0.x < $1.x }) {
              let r = max(3.0, fw * 0.085)
              ctx.fillEllipse(in: CGRect(x: outer.x - r * 1.4, y: outer.y - r * 0.75, width: r * 1.4, height: r * 1.5))
            }
          }
          if face.rightEye.count >= 3 {
            let pts = toCG(face.rightEye)
            if let outer = pts.max(by: { $0.x < $1.x }) {
              let r = max(3.0, fw * 0.085)
              ctx.fillEllipse(in: CGRect(x: outer.x, y: outer.y - r * 0.75, width: r * 1.4, height: r * 1.5))
            }
          }
        }
      }
      wrinkles = boxBlur(rawWrinkles, width: w, height: h, radius: max(2, min(10, Int((avgFaceW * 0.035).rounded()))))
      for i in 0..<count {
        wrinkles[i] = UInt8((Int(wrinkles[i]) * Int(skin[i])) / 255)
      }

      // 7. Cheek/jaw interior slim guard (prevents background straight lines outside the face from bending).
      let rawSlim = renderGray { ctx in
        ctx.setFillColor(gray: 1, alpha: 1)
        for face in faces {
          let fw = CGFloat(face.bounds.width) * CGFloat(w)
          let fh = CGFloat(face.bounds.height) * CGFloat(h)
          if face.faceContour.count >= 5 {
            addPolygon(ctx, toCG(face.faceContour))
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
    }

    // 8. Person segmentation mask (for Pass 4 body slimming background anti-warp protection).
    if let pm = personMask {
      person = resamplePlane(pm, toWidth: w, toHeight: h)
    }

    var bodySkinAllow = [UInt8](repeating: 0, count: count)
    if !faces.isEmpty, personMask != nil {
      let bodyProtect = renderGray { ctx in
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        for face in faces {
          let fw = CGFloat(face.bounds.width) * CGFloat(w)
          for eye in [face.leftEye, face.rightEye] where eye.count >= 3 {
            let pts = toCG(eye)
            addPolygon(ctx, pts); ctx.fillPath()
            addPolygon(ctx, pts); ctx.setLineWidth(max(2.0, fw * 0.048)); ctx.strokePath()
          }
          for brow in [face.leftEyebrow, face.rightEyebrow] where brow.count >= 2 {
            addPolygon(ctx, toCG(brow), close: false)
            ctx.setLineWidth(max(2.0, fw * 0.055))
            ctx.strokePath()
          }
          if face.outerLips.count >= 3 {
            let pts = toCG(face.outerLips)
            addPolygon(ctx, pts); ctx.fillPath()
            addPolygon(ctx, pts); ctx.setLineWidth(max(1.5, fw * 0.028)); ctx.strokePath()
          }
          if face.nose.count >= 3 {
            addPolygon(ctx, toCG(face.nose), close: false)
            ctx.setLineWidth(max(1.5, fw * 0.030))
            ctx.strokePath()
          }
        }
      }
      let faceInterior = renderGray { ctx in
        ctx.setFillColor(gray: 1, alpha: 1)
        for face in faces {
          let fw = CGFloat(face.bounds.width) * CGFloat(w)
          let fh = CGFloat(face.bounds.height) * CGFloat(h)
          if face.faceContour.count >= 5 {
            var contour = toCG(face.faceContour)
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
        }
      }
      let bodyProtectBlur = boxBlur(bodyProtect, width: w, height: h, radius: max(1, skinBlur / 2))
      let faceInteriorBlur = boxBlur(faceInterior, width: w, height: h, radius: max(2, skinBlur / 2))
      for i in 0..<count {
        let exclude = max(Int(bodyProtectBlur[i]), Int(faceInteriorBlur[i]))
        let keep = 255 - exclude
        bodySkinAllow[i] = UInt8((Int(person[i]) * keep) / 255)
      }
    }

    var maskA = [UInt8](repeating: 0, count: count * 4)
    var maskB = [UInt8](repeating: 0, count: count * 4)
    var maskC = [UInt8](repeating: 0, count: count * 4)
    for i in 0..<count {
      let o = i * 4
      maskA[o] = skin[i]
      maskA[o + 1] = darkCircles[i]
      maskA[o + 2] = smileLines[i]
      maskA[o + 3] = iris[i]

      maskB[o] = teeth[i]
      maskB[o + 1] = sclera[i]
      maskB[o + 2] = slimGuard[i]
      maskB[o + 3] = lips[i]

      maskC[o] = wrinkles[i]
      maskC[o + 1] = person[i]
      maskC[o + 2] = bodySkinAllow[i]
      maskC[o + 3] = 0
    }
    return (maskA, maskB, maskC)
  }

  private static func resamplePlane(_ src: PortraitMaskPlane, toWidth w: Int, toHeight h: Int) -> [UInt8] {
    if src.width == w && src.height == h { return src.bytes }
    var dst = [UInt8](repeating: 0, count: w * h)
    let sxScale = Float(src.width - 1) / Float(max(1, w - 1))
    let syScale = Float(src.height - 1) / Float(max(1, h - 1))
    for y in 0..<h {
      let fy = Float(y) * syScale
      let y0 = Int(fy)
      let y1 = min(src.height - 1, y0 + 1)
      let wy = fy - Float(y0)
      for x in 0..<w {
        let fx = Float(x) * sxScale
        let x0 = Int(fx)
        let x1 = min(src.width - 1, x0 + 1)
        let wx = fx - Float(x0)
        let c00 = Float(src.bytes[y0 * src.width + x0])
        let c10 = Float(src.bytes[y0 * src.width + x1])
        let c01 = Float(src.bytes[y1 * src.width + x0])
        let c11 = Float(src.bytes[y1 * src.width + x1])
        let top = c00 + (c10 - c00) * wx
        let bot = c01 + (c11 - c01) * wx
        dst[y * w + x] = UInt8(min(255, max(0, Int((top + (bot - top) * wy).rounded()))))
      }
    }
    return dst
  }

  /// Fast 2-pass separable box blur on a single-channel UInt8 plane.
  private static func boxBlur(_ src: [UInt8], width w: Int, height h: Int, radius r: Int) -> [UInt8] {
    guard r >= 1, w > 1, h > 1 else { return src }
    var temp = [UInt8](repeating: 0, count: w * h)
    var dst = [UInt8](repeating: 0, count: w * h)
    let win = 2 * r + 1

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

  // MARK: - Pass 3 Control Points: Multi-Point Face Contour Reshape + Eye Enlarge

  private static func buildFaceWarpPoints(
    faces: [PortraitFaceGeometry],
    config: PortraitConfig,
    width: Int,
    height: Int
  ) -> [WarpPointGPU] {
    let slimS = min(1, max(0, config.faceSlim))
    let vFaceS = min(1, max(0, config.vFace))
    let cheekS = min(1, max(0, config.cheekboneSlim))
    let eyeS = min(1, max(0, config.eyeEnlarge))
    guard slimS > 0.001 || vFaceS > 0.001 || cheekS > 0.001 || eyeS > 0.001 else { return [] }

    let aspect = Float(width) / max(1, Float(height))
    var out: [WarpPointGPU] = []

    for face in faces.prefix(6) {
      let fw = Float(face.bounds.width)
      let fh = Float(face.bounds.height)
      let cx = Float(face.bounds.midX)
      let cy = Float(face.bounds.midY)
      let contour = face.faceContour

      func contourPt(_ frac: Double, fallback: SIMD2<Float>) -> SIMD2<Float> {
        guard contour.count >= 7 else { return fallback }
        let idx = max(0, min(contour.count - 1, Int((Double(contour.count - 1) * frac).rounded())))
        return contour[idx]
      }

      func appendPair(left: SIMD2<Float>, right: SIMD2<Float>, target: SIMD2<Float>, push: Float, rad: Float) {
        guard push > 1e-5 else { return }
        let vL = target - left
        let vR = target - right
        let dirL = simd_length(vL) > 1e-4 ? simd_normalize(vL) : SIMD2<Float>(1, 0)
        let dirR = simd_length(vR) > 1e-4 ? simd_normalize(vR) : SIMD2<Float>(-1, 0)
        out.append(WarpPointGPU(anchor: left, delta: dirL * push, radius: rad, aspect: aspect, kind: 0))
        out.append(WarpPointGPU(anchor: right, delta: dirR * push, radius: rad, aspect: aspect, kind: 0))
      }

      // 1. Cheekbone contour (upper outer face)
      if cheekS > 0.001 {
        let pL = contourPt(0.10, fallback: SIMD2<Float>(cx - fw * 0.48, cy - fh * 0.04))
        let pR = contourPt(0.90, fallback: SIMD2<Float>(cx + fw * 0.48, cy - fh * 0.04))
        appendPair(
          left: pL, right: pR,
          target: SIMD2<Float>(cx, cy - fh * 0.02),
          push: fw * 0.042 * cheekS,
          rad: max(fw * aspect, fh) * 0.28
        )
      }

      // 2. Smooth multi-point face slimming (mid cheek + mid-lower jawline)
      if slimS > 0.001 {
        let pL1 = contourPt(0.19, fallback: SIMD2<Float>(cx - fw * 0.44, cy + fh * 0.12))
        let pR1 = contourPt(0.81, fallback: SIMD2<Float>(cx + fw * 0.44, cy + fh * 0.12))
        appendPair(
          left: pL1, right: pR1,
          target: SIMD2<Float>(cx, cy + fh * 0.10),
          push: fw * 0.052 * slimS,
          rad: max(fw * aspect, fh) * 0.30
        )

        let pL2 = contourPt(0.29, fallback: SIMD2<Float>(cx - fw * 0.36, cy + fh * 0.26))
        let pR2 = contourPt(0.71, fallback: SIMD2<Float>(cx + fw * 0.36, cy + fh * 0.26))
        appendPair(
          left: pL2, right: pR2,
          target: SIMD2<Float>(cx, cy + fh * 0.22),
          push: fw * 0.046 * slimS,
          rad: max(fw * aspect, fh) * 0.28
        )
      }

      // 3. Lower jaw angle / V-face taper toward chin
      if vFaceS > 0.001 {
        let pL = contourPt(0.36, fallback: SIMD2<Float>(cx - fw * 0.26, cy + fh * 0.36))
        let pR = contourPt(0.64, fallback: SIMD2<Float>(cx + fw * 0.26, cy + fh * 0.36))
        appendPair(
          left: pL, right: pR,
          target: SIMD2<Float>(cx, cy + fh * 0.34),
          push: fw * 0.048 * vFaceS,
          rad: max(fw * aspect, fh) * 0.26
        )
      }

      // 4. Natural eye enlargement (capped <= 12% to prevent uncanny distortion)
      if eyeS > 0.001 {
        let strength = min(0.12, eyeS * 0.12)
        let pairs: [([SIMD2<Float>], SIMD2<Float>?)] = [
          (face.leftEye, face.leftPupil),
          (face.rightEye, face.rightPupil)
        ]
        for (eye, pupil) in pairs where eye.count >= 3 {
          let minX = eye.map(\.x).min() ?? cx
          let maxX = eye.map(\.x).max() ?? cx
          let ew = max(fw * 0.14, maxX - minX)
          let center: SIMD2<Float>
          if let pupil {
            center = pupil
          } else {
            let sx = eye.map(\.x).reduce(0, +) / Float(eye.count)
            let sy = eye.map(\.y).reduce(0, +) / Float(eye.count)
            center = SIMD2<Float>(sx, sy)
          }
          let rad = ew * aspect * 1.15
          out.append(WarpPointGPU(
            anchor: center,
            delta: SIMD2<Float>(strength, 0),
            radius: rad,
            aspect: aspect,
            kind: 1
          ))
        }
      }
    }
    return out
  }

  // MARK: - Pass 4 Control Fields: Skeleton-Driven Body Slimming, Head Shrink & Leg Lengthen

  private static func buildBodyBones(
    bodies: [PortraitBodyGeometry],
    faces: [PortraitFaceGeometry],
    config: PortraitConfig,
    width: Int,
    height: Int
  ) -> [BodyBoneGPU] {
    let bodyS = min(1, max(0, config.bodySlim))
    let effWaist = min(1, max(0, config.waistSlim + bodyS * 0.85))
    let effLimb = min(1, max(0, config.limbSlim + bodyS * 0.70))
    let effHead = min(1, max(0, config.headShrink))
    guard effWaist > 0.001 || effLimb > 0.001 || effHead > 0.001 else { return [] }

    let aspect = Float(width) / max(1, Float(height))
    var out: [BodyBoneGPU] = []

    for body in bodies.prefix(4) {
      let shoulderMid: SIMD2<Float>? = {
        if let l = body.leftShoulder, let r = body.rightShoulder { return (l + r) * 0.5 }
        return body.neck ?? body.leftShoulder ?? body.rightShoulder
      }()
      let hipMid: SIMD2<Float>? = {
        if let l = body.leftHip, let r = body.rightHip { return (l + r) * 0.5 }
        return body.root ?? body.leftHip ?? body.rightHip
      }()

      let shoulderSpan: Float = {
        if let l = body.leftShoulder, let r = body.rightShoulder {
          let d = l - r
          return max(0.06, simd_length(SIMD2<Float>(d.x * aspect, d.y)))
        }
        if let s = shoulderMid, let h = hipMid {
          let d = h - s
          return max(0.06, simd_length(SIMD2<Float>(d.x * aspect, d.y)) * 0.65)
        }
        return 0.14
      }()

      // 1. Waist Slimming: 40% - 75% segment along shoulderMid -> hipMid
      if effWaist > 0.001, let sMid = shoulderMid, let hMid = hipMid {
        let p0 = sMid + (hMid - sMid) * 0.40
        let p1 = sMid + (hMid - sMid) * 0.78
        out.append(BodyBoneGPU(
          p0: p0,
          p1: p1,
          radius: shoulderSpan * 0.72,
          strength: effWaist * 0.16,
          aspect: aspect,
          kind: 0
        ))
      }

      // 2. Limb Slimming: upper arms, forearms, thighs, calves
      if effLimb > 0.001 {
        let armRadius = shoulderSpan * 0.30
        let thighRadius = shoulderSpan * 0.38
        let calfRadius = shoulderSpan * 0.30
        let armStr = effLimb * 0.13
        let legStr = effLimb * 0.14

        if let a = body.leftShoulder, let b = body.leftElbow {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: armRadius, strength: armStr, aspect: aspect, kind: 0))
        }
        if let a = body.rightShoulder, let b = body.rightElbow {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: armRadius, strength: armStr, aspect: aspect, kind: 0))
        }
        if let a = body.leftElbow, let b = body.leftWrist {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: armRadius * 0.82, strength: armStr * 0.85, aspect: aspect, kind: 0))
        }
        if let a = body.rightElbow, let b = body.rightWrist {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: armRadius * 0.82, strength: armStr * 0.85, aspect: aspect, kind: 0))
        }
        if let a = body.leftHip, let b = body.leftKnee {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: thighRadius, strength: legStr, aspect: aspect, kind: 0))
        }
        if let a = body.rightHip, let b = body.rightKnee {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: thighRadius, strength: legStr, aspect: aspect, kind: 0))
        }
        if let a = body.leftKnee, let b = body.leftAnkle {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: calfRadius, strength: legStr * 0.90, aspect: aspect, kind: 0))
        }
        if let a = body.rightKnee, let b = body.rightAnkle {
          out.append(BodyBoneGPU(p0: a, p1: b, radius: calfRadius, strength: legStr * 0.90, aspect: aspect, kind: 0))
        }
      }

      // 3. Natural Head Shrink anchored at neck (capped <= 8%)
      if effHead > 0.001, let neck = body.neck {
        let headCenter: SIMD2<Float>
        let headRadius: Float
        if let matchingFace = faces.min(by: {
          simd_distance(SIMD2<Float>(Float($0.bounds.midX), Float($0.bounds.midY)), neck) <
          simd_distance(SIMD2<Float>(Float($1.bounds.midX), Float($1.bounds.midY)), neck)
        }) {
          headCenter = SIMD2<Float>(Float(matchingFace.bounds.midX), Float(matchingFace.bounds.midY))
          headRadius = max(Float(matchingFace.bounds.width) * aspect, Float(matchingFace.bounds.height)) * 0.95
        } else if let nose = body.nose {
          headCenter = nose
          headRadius = shoulderSpan * 0.65
        } else {
          headCenter = SIMD2<Float>(neck.x, max(0, neck.y - shoulderSpan * 0.42))
          headRadius = shoulderSpan * 0.62
        }
        out.append(BodyBoneGPU(
          p0: headCenter,
          p1: neck,
          radius: headRadius,
          strength: min(0.08, effHead * 0.08),
          aspect: aspect,
          kind: 1
        ))
      }
    }
    return out
  }

  private static func buildLegBands(
    bodies: [PortraitBodyGeometry],
    config: PortraitConfig
  ) -> [LegBandGPU] {
    let legS = min(1, max(0, config.legLengthen))
    guard legS > 0.001 else { return [] }

    // Find primary subject with hip + knee/ankle joints.
    for body in bodies {
      let hipY: Float? = {
        if let l = body.leftHip, let r = body.rightHip { return (l.y + r.y) * 0.5 }
        return body.root?.y ?? body.leftHip?.y ?? body.rightHip?.y
      }()
      let ankleY: Float? = {
        if let l = body.leftAnkle, let r = body.rightAnkle { return max(l.y, r.y) }
        if let a = body.leftAnkle ?? body.rightAnkle { return a.y }
        // If ankles are cropped off, extend to bottom edge when knees are visible.
        if body.leftKnee != nil || body.rightKnee != nil { return 0.98 }
        return nil
      }()
      if let hY = hipY, let aY = ankleY, aY - hY > 0.08 {
        return [LegBandGPU(hipY: min(0.92, max(0.05, hY)), ankleY: min(0.99, aY), strength: legS)]
      }
    }
    return []
  }

  // MARK: - GPU Helpers

  private static func makeUniforms(
    tileWidth: Int,
    tileHeight: Int,
    fullWidth: Int,
    fullHeight: Int,
    tileTop: Int,
    srcTop: Int,
    srcHeight: Int,
    config: PortraitConfig,
    filterRadiusPx: Float,
    refSkinChroma: SIMD4<Float>,
    faceAnchorCount: Int,
    blemishSpotCount: Int,
    faceWarpCount: Int,
    bodyBoneCount: Int,
    legBandCount: Int
  ) -> UniformsGPU {
    UniformsGPU(
      tileWidth: UInt32(tileWidth),
      tileHeight: UInt32(tileHeight),
      fullWidth: UInt32(fullWidth),
      fullHeight: UInt32(fullHeight),
      tileTop: Int32(tileTop),
      srcTop: Int32(srcTop),
      srcHeight: UInt32(srcHeight),
      smoothMode: config.smoothMode == .neutralGray ? 0 : 1,
      blemishSpotCount: UInt32(blemishSpotCount),
      faceWarpCount: UInt32(faceWarpCount),
      bodyBoneCount: UInt32(bodyBoneCount),
      legBandCount: UInt32(legBandCount),
      acne: min(1, max(0, config.acne)),
      freckles: min(1, max(0, config.freckles)),
      deShine: min(1, max(0, config.deShine)),
      wrinkles: min(1, max(0, config.wrinkles)),
      darkCircles: min(1, max(0, config.darkCircles)),
      smileLines: min(1, max(0, config.smileLines)),
      smooth: min(1, max(0, config.smooth)),
      texture: min(1, max(0, config.texture)),
      skinTone: min(1, max(-1, config.skinTone)),
      skinEven: min(1, max(0, config.skinEven)),
      skinSatEven: min(1, max(0, config.skinSatEven)),
      skinShadowLift: min(1, max(0, config.skinShadowLift)),
      skinRosy: min(1, max(0, config.skinRosy)),
      eyeBrighten: min(1, max(0, config.eyeBrighten)),
      teethWhiten: min(1, max(0, config.teethWhiten)),
      lipTint: min(1, max(0, config.lipTint)),
      filterRadiusPx: filterRadiusPx,
      sigmaColor: 0.13,
      hasLowFreq: 0,
      faceAnchorCount: UInt32(faceAnchorCount),
      refSkinChroma: refSkinChroma
    )
  }

  private static func makeBuffer<T>(device: MTLDevice, array: [T]) -> MTLBuffer? {
    guard !array.isEmpty else { return nil }
    return array.withUnsafeBytes { raw in
      device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
    }
  }

  private static func dispatch2D(
    _ enc: MTLComputeCommandEncoder,
    pipeline: MTLComputePipelineState,
    width: Int,
    height: Int
  ) {
    let tw = pipeline.threadExecutionWidth
    let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
    enc.dispatchThreads(
      MTLSize(width: width, height: height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1)
    )
  }

  private static func uploadSlice(frame: LinearFrame, srcTop: Int, srcH: Int, scratch: inout [Float]) {
    for y in 0..<srcH {
      let srcRow = (srcTop + y) * frame.w * 3
      let dstRow = y * frame.w * 4
      for x in 0..<frame.w {
        scratch[dstRow + x * 4] = frame.data[srcRow + x * 3]
        scratch[dstRow + x * 4 + 1] = frame.data[srcRow + x * 3 + 1]
        scratch[dstRow + x * 4 + 2] = frame.data[srcRow + x * 3 + 2]
        scratch[dstRow + x * 4 + 3] = 1
      }
    }
  }

  private static func replaceRGBA32F(_ tex: MTLTexture, width: Int, height: Int, bytes: [Float]) {
    bytes.withUnsafeBytes { raw in
      tex.replace(
        region: MTLRegionMake2D(0, 0, width, height),
        mipmapLevel: 0,
        withBytes: raw.baseAddress!,
        bytesPerRow: width * 16
      )
    }
  }

  private static func downloadSlice(
    tex: MTLTexture,
    yOffset: Int,
    width: Int,
    curH: Int,
    tileTop: Int,
    scratch: inout [Float],
    into dst: LinearFrame
  ) {
    scratch.withUnsafeMutableBytes { raw in
      tex.getBytes(
        raw.baseAddress!,
        bytesPerRow: width * 16,
        from: MTLRegionMake2D(0, yOffset, width, curH),
        mipmapLevel: 0
      )
    }
    for y in 0..<curH {
      let srcRow = y * width * 4
      let dstRow = (tileTop + y) * width * 3
      for x in 0..<width {
        dst.data[dstRow + x * 3] = scratch[srcRow + x * 4]
        dst.data[dstRow + x * 3 + 1] = scratch[srcRow + x * 4 + 1]
        dst.data[dstRow + x * 3 + 2] = scratch[srcRow + x * 4 + 2]
      }
    }
  }

  private static func makeRGBA8Texture(device: MTLDevice, width: Int, height: Int, bytes: [UInt8]) -> MTLTexture? {
    guard let tex = MetalTexturePool.shared.checkout(
      device: device,
      pixelFormat: .rgba8Unorm,
      width: width,
      height: height,
      usage: [.shaderRead]
    ) else { return nil }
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
    MetalTexturePool.shared.checkout(
      device: device,
      pixelFormat: .rgba32Float,
      width: width,
      height: height,
      usage: usage
    )
  }

  // MARK: - Optional External AI Skin Retouch (48MP Sharpness-Preserving Low-Frequency Residual)

  /// Runs `skin_retouch_512.mlpackage` on a 1.45× square ROI per face, computes `delta = aiClean - aiInput`
  /// at 512×512, smoothly upsamples the residual back to full resolution, and applies it strictly inside `skinMask`.
  /// Never overwrites original pixels with 512×512 AI output; healthy skin retains 100% original pores.
  private static func applyAISkinRetouchResidual(
    _ frame: LinearFrame,
    faces: [PortraitFaceGeometry],
    maskABytes: [UInt8],
    maskW: Int,
    maskH: Int,
    acneStrength: Float,
    model: MLModel
  ) throws -> LinearFrame {
    // The old exporter exposed a neutral-gray adjustment map as if it were a photo.
    let description = model.modelDescription
    guard description.metadata[.description] as? String != "ModelScope cv_unet_skin-retouching FP16 512x512 for CXO-FilmPack-iOS",
          description.inputDescriptionsByName.count == 1,
          description.outputDescriptionsByName.count == 1,
          let inputDesc = description.inputDescriptionsByName.first else { return frame }
    let inputName = inputDesc.key
    let inputSize = 512
    let planeCount = inputSize * inputSize

    // Copy frame only if at least one face succeeds.
    var outputFrame: LinearFrame? = nil
    let w = frame.w
    let h = frame.h

    for face in faces.prefix(6) {
      autoreleasepool {
        // Compute 1.45× square ROI in pixel space centered on the detected face.
        let facePxW = Float(face.bounds.width) * Float(w)
        let facePxH = Float(face.bounds.height) * Float(h)
        let sidePx = max(32.0, max(facePxW, facePxH) * 1.45)
        let cxPx = Float(face.bounds.midX) * Float(w)
        let cyPx = Float(face.bounds.midY) * Float(h)

        let x0 = max(0, Int(floor(cxPx - sidePx * 0.5)))
        let y0 = max(0, Int(floor(cyPx - sidePx * 0.5)))
        let x1 = min(w, Int(ceil(cxPx + sidePx * 0.5)))
        let y1 = min(h, Int(ceil(cyPx + sidePx * 0.5)))
        let roiW = x1 - x0
        let roiH = y1 - y0
        guard roiW >= 16, roiH >= 16 else { return }

        let srcRef = outputFrame ?? frame

        // Bilinearly sample ROI into 512×512 sRGB float [0, 1] buffer (HWC packed).
        var aiInput = [Float](repeating: 0, count: planeCount * 3)
        for py in 0..<inputSize {
          let sy = Float(y0) + (Float(py) + 0.5) * Float(roiH) / Float(inputSize) - 0.5
          let iy0 = min(h - 1, max(0, Int(floor(sy))))
          let iy1 = min(h - 1, iy0 + 1)
          let fy = max(0, min(1, sy - Float(iy0)))
          for px in 0..<inputSize {
            let sx = Float(x0) + (Float(px) + 0.5) * Float(roiW) / Float(inputSize) - 0.5
            let ix0 = min(w - 1, max(0, Int(floor(sx))))
            let ix1 = min(w - 1, ix0 + 1)
            let fx = max(0, min(1, sx - Float(ix0)))

            let c00 = srcRef[iy0 * w + ix0]
            let c10 = srcRef[iy0 * w + ix1]
            let c01 = srcRef[iy1 * w + ix0]
            let c11 = srcRef[iy1 * w + ix1]
            let top = c00 + (c10 - c00) * fx
            let bot = c01 + (c11 - c01) * fx
            let col = top + (bot - top) * fy
            let idx = (py * inputSize + px) * 3
            aiInput[idx] = min(1, max(0, col.x))
            aiInput[idx + 1] = min(1, max(0, col.y))
            aiInput[idx + 2] = min(1, max(0, col.z))
          }
        }

        // Build CoreML input supporting both MLMultiArray [1, 3, 512, 512] and CVPixelBuffer image input.
        let provider: MLFeatureProvider
        if inputDesc.value.type == .multiArray {
          guard let constraint = inputDesc.value.multiArrayConstraint,
                let arr = try? MLMultiArray(shape: constraint.shape, dataType: constraint.dataType),
                let layout = RGBLayout(arr, size: inputSize) else { return }
          func write<T: BinaryFloatingPoint>(_ type: T.Type) {
            let ptr = arr.dataPointer.assumingMemoryBound(to: T.self)
            layout.forEach { packed, offset in ptr[offset] = T(aiInput[packed]) }
          }
          switch arr.dataType {
          case .float16: write(Float16.self)
          case .float32: write(Float.self)
          default: return
          }
          guard let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)]) else {
            return
          }
          provider = p
        } else if inputDesc.value.type == .image {
          var pb: CVPixelBuffer?
          let status = CVPixelBufferCreate(
            kCFAllocatorDefault, inputSize, inputSize, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb
          )
          guard status == kCVReturnSuccess, let pixelBuffer = pb else { return }
          guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
          do {
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            guard let dstBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let dst = dstBase.assumingMemoryBound(to: UInt8.self)
            for y in 0..<inputSize {
              for x in 0..<inputSize {
                let s = (y * inputSize + x) * 3
                let d = y * bpr + x * 4
                dst[d] = UInt8(min(255, max(0, Int((aiInput[s + 2] * 255).rounded()))))
                dst[d + 1] = UInt8(min(255, max(0, Int((aiInput[s + 1] * 255).rounded()))))
                dst[d + 2] = UInt8(min(255, max(0, Int((aiInput[s] * 255).rounded()))))
                dst[d + 3] = 255
              }
            }
          }
          guard let p = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]) else {
            return
          }
          provider = p
        } else {
          return
        }

        guard let out = try? model.prediction(from: provider) else { return }
        guard let aiClean = extractRGB512(from: out, expectedSize: inputSize) else { return }

        // Compute low-frequency residual delta = aiClean - aiInput at 512×512.
        var rawDelta = [Float](repeating: 0, count: planeCount * 3)
        // Measure in display RGB before filtering or scaling by the slider.
        var total = 0.0, error = 0.0, inputContrast = 0.0, outputContrast = 0.0
        for y in 0..<inputSize {
          let sy = Float(y0) + (Float(y) + 0.5) * Float(roiH) / Float(inputSize)
          let my = min(maskH - 1, Int(sy * Float(maskH) / Float(h)))
          for x in 0..<inputSize {
            let sx = Float(x0) + (Float(x) + 0.5) * Float(roiW) / Float(inputSize)
            let mx = min(maskW - 1, Int(sx * Float(maskW) / Float(w)))
            let weight = Double(maskABytes[(my * maskW + mx) * 4])
            total += weight * 3
            for c in 0..<3 {
              let i = (y * inputSize + x) * 3 + c
              guard aiClean[i].isFinite, (0...1).contains(aiClean[i]) else { return }
              rawDelta[i] = aiClean[i] - aiInput[i]
              error += weight * Double(abs(rawDelta[i]))
              inputContrast += weight * Double(abs(aiInput[i] - 0.5))
              outputContrast += weight * Double(abs(aiClean[i] - 0.5))
            }
          }
        }
        // A midtone face can collapse to neutral gray even below the MAE threshold.
        guard total > 0, error <= 0.22 * total, outputContrast >= 0.25 * inputContrast else { return }

        // Smooth delta with a 3×3 tent kernel to guarantee artifact-free upsampling back to 48MP.
        var delta = [Float](repeating: 0, count: planeCount * 3)
        for y in 0..<inputSize {
          let ym = max(0, y - 1)
          let yp = min(inputSize - 1, y + 1)
          for x in 0..<inputSize {
            let xm = max(0, x - 1)
            let xp = min(inputSize - 1, x + 1)
            let o = (y * inputSize + x) * 3
            let idx00 = (ym * inputSize + xm) * 3
            let idx10 = (ym * inputSize + x) * 3
            let idx20 = (ym * inputSize + xp) * 3
            let idx01 = (y * inputSize + xm) * 3
            let idx21 = (y * inputSize + xp) * 3
            let idx02 = (yp * inputSize + xm) * 3
            let idx12 = (yp * inputSize + x) * 3
            let idx22 = (yp * inputSize + xp) * 3
            for c in 0..<3 {
              let v = (
                rawDelta[idx00 + c] + rawDelta[idx20 + c] + rawDelta[idx02 + c] + rawDelta[idx22 + c]
                + 2.0 * (rawDelta[idx10 + c] + rawDelta[idx01 + c] + rawDelta[idx21 + c] + rawDelta[idx12 + c])
                + 4.0 * rawDelta[o + c]
              ) * (1.0 / 16.0)
              delta[o + c] = v
            }
          }
        }

        // Lazily materialize destination frame copy on first valid face output.
        if outputFrame == nil {
          guard let copy = try? LinearFrame(w, h) else { return }
          copy.data.update(from: frame.data, count: w * h * 3)
          outputFrame = copy
        }
        guard let dst = outputFrame else { return }

        // Upsample residual back to full-res ROI, gated by skinMask + ROI edge feather.
        func feather(_ length: Int) -> [Float] {
          let band = Float(length) * 0.12
          return (0..<length).map { i in
            let t = min(1, Float(min(i, length - 1 - i)) / band)
            return 0.5 - 0.5 * cos(Float.pi * t)
          }
        }
        let wx = feather(roiW), wy = feather(roiH)
        for y in y0..<y1 {
          let vNorm = (Float(y - y0) + 0.5) / Float(roiH)
          let dy = vNorm * Float(inputSize) - 0.5
          let dy0 = min(inputSize - 1, max(0, Int(floor(dy))))
          let dy1 = min(inputSize - 1, dy0 + 1)
          let ty = max(0, min(1, dy - Float(dy0)))

          let my = min(maskH - 1, max(0, Int(((Float(y) + 0.5) / Float(h)) * Float(maskH))))
          for x in x0..<x1 {
            let mx = min(maskW - 1, max(0, Int(((Float(x) + 0.5) / Float(w)) * Float(maskW))))
            let skinM = Float(maskABytes[(my * maskW + mx) * 4]) / 255.0
            if skinM <= 0.004 { continue }

            let weight = skinM * wx[x - x0] * wy[y - y0] * acneStrength
            if weight <= 0.001 { continue }

            let uNorm = (Float(x - x0) + 0.5) / Float(roiW)
            let dx = uNorm * Float(inputSize) - 0.5
            let dx0 = min(inputSize - 1, max(0, Int(floor(dx))))
            let dx1 = min(inputSize - 1, dx0 + 1)
            let tx = max(0, min(1, dx - Float(dx0)))

            let i00 = (dy0 * inputSize + dx0) * 3
            let i10 = (dy0 * inputSize + dx1) * 3
            let i01 = (dy1 * inputSize + dx0) * 3
            let i11 = (dy1 * inputSize + dx1) * 3

            let dR = (delta[i00] + (delta[i10] - delta[i00]) * tx) * (1 - ty)
                   + (delta[i01] + (delta[i11] - delta[i01]) * tx) * ty
            let dG = (delta[i00 + 1] + (delta[i10 + 1] - delta[i00 + 1]) * tx) * (1 - ty)
                   + (delta[i01 + 1] + (delta[i11 + 1] - delta[i01 + 1]) * tx) * ty
            let dB = (delta[i00 + 2] + (delta[i10 + 2] - delta[i00 + 2]) * tx) * (1 - ty)
                   + (delta[i01 + 2] + (delta[i11 + 2] - delta[i01 + 2]) * tx) * ty

            let baseCol = srcRef[y * w + x]
            let outCol = RGB(
              min(1, max(0, baseCol.x + dR * weight)),
              min(1, max(0, baseCol.y + dG * weight)),
              min(1, max(0, baseCol.z + dB * weight))
            )
            dst[y * w + x] = outCol
          }
        }
      }
    }

    return outputFrame ?? frame
  }

  private struct RGBLayout {
    let size, channel, row, column: Int

    init?(_ array: MLMultiArray, size: Int) {
      self.size = size
      let shape = array.shape.map(\.intValue)
      let strides = array.strides.map(\.intValue)
      if shape == [1, 3, size, size] {
        (channel, row, column) = (strides[1], strides[2], strides[3])
      } else if shape == [1, size, size, 3] {
        (channel, row, column) = (strides[3], strides[1], strides[2])
      } else { return nil }
    }

    func forEach(_ visit: (Int, Int) -> Void) {
      for y in 0..<size {
        for x in 0..<size {
          let packed = (y * size + x) * 3
          let offset = y * row + x * column
          for c in 0..<3 { visit(packed + c, offset + c * channel) }
        }
      }
    }
  }

  private static func extractRGB512(from out: MLFeatureProvider, expectedSize: Int) -> [Float]? {
    let area = expectedSize * expectedSize
    if let arr = out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first {
      guard let layout = RGBLayout(arr, size: expectedSize) else { return nil }
      var rgb = [Float](repeating: 0, count: area * 3)
      func read<T: BinaryFloatingPoint>(_ type: T.Type) {
        let ptr = arr.dataPointer.assumingMemoryBound(to: T.self)
        layout.forEach { packed, offset in rgb[packed] = Float(ptr[offset]) }
      }
      switch arr.dataType {
      case .float16: read(Float16.self)
      case .float32: read(Float.self)
      default: return nil
      }
      return rgb
    }
    if let pb = out.featureNames.compactMap({ out.featureValue(for: $0)?.imageBufferValue }).first {
      guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
      defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(pb),
            CVPixelBufferGetWidth(pb) == expectedSize,
            CVPixelBufferGetHeight(pb) == expectedSize
      else { return nil }
      let bpr = CVPixelBufferGetBytesPerRow(pb)
      let fmt = CVPixelBufferGetPixelFormatType(pb)
      let src = base.assumingMemoryBound(to: UInt8.self)
      var rgb = [Float](repeating: 0, count: area * 3)
      guard fmt == kCVPixelFormatType_32BGRA || fmt == kCVPixelFormatType_32RGBA else { return nil }
      let isBGRA = (fmt == kCVPixelFormatType_32BGRA)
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
    return nil
  }
}
