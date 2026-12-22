import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import Foundation
import Metal
import simd
import UIKit

/// Planned export dimensions for PurePhoto-SPAN AI Super-Resolution.
struct SuperResPlan: Equatable, Sendable {
    let inputWidth: Int
    let inputHeight: Int
    let outputWidth: Int
    let outputHeight: Int
    let requestedScale: SuperResScale
    let effectiveScale: Double
    let bypassedBecauseAlreadyHighRes: Bool

    var inputMegapixels: Double { Double(inputWidth) * Double(inputHeight) / 1_000_000.0 }
    var outputMegapixels: Double { Double(outputWidth) * Double(outputHeight) / 1_000_000.0 }

    /// Backward-compatible passes hint (1 for ~2×, 2 for >2.5×).
    var passes: Int {
        guard !bypassedBecauseAlreadyHighRes, effectiveScale > 1.01 else { return 0 }
        return effectiveScale > 2.5 ? 2 : 1
    }
}

/// PurePhoto-SPAN 16-bit Display P3 AI Super-Resolution engine (export-only, 50MP safety cap).
///
/// Architecture:
/// 1. Loads `PurePhoto_SPAN_x4.mlpackage` (FP16 `MLMultiArray`) from `Documents/Models/` or app bundle.
/// 2. Preserves 16-bit linear / Display P3 wide gamut and `>1.0` RAW highlight headroom via
///    linear luminance detail transfer (`srDetailTransferPass` in `SuperRes.metal`):
///    - Tiled FP16/FP32 `MLMultiArray` inference with edge-clamp replication (zero-ringing borders).
///    - Decodes SR RGB back to linear space to compute true luminance (`0.2126R + 0.7152G + 0.0722B`),
///      then re-encodes into a `.L16` (`UInt16`) perceptual luminance buffer (2 bytes/px).
///    - Large luminance buffers (`>= 16 MiB`) are backed by `FileBackedBitmap` mmap for M1 iPad / 120MP safety.
///    - Metal `srDetailTransferPass` transfers only luminance ratio onto the Lanczos-upscaled linear frame
///      with black-floor guard (`< 0.005`) and HDR highlight guard (`0.88...1.12`).
enum SuperRes {
    /// Strict 50MP output cap to stay well within M1 iPad / iPhone Jetsam limits.
    static let maxOutputPixels = 50_000_000
    /// Minimum luminance buffer size that switches to `FileBackedBitmap` mmap (16 MiB).
    private static let mmapThresholdBytes = 16 * 1024 * 1024

    /// Candidate model stems in priority order (PurePhoto-SPAN family).
    private static let candidateNames: [String] = [
        "PurePhoto_SPAN_x4",
        "PurePhoto_SPAN",
        "4x_PurePhoto_SPAN",
        "SPAN_x4",
        "PurePhoto_SPAN_x2",
        "SPAN_x2",
        "PurePhoto_RealPLKSR_x4",
        "RealPLKSR_x4",
    ]

    // MARK: - Model Descriptor & Cache

    private enum InputKind {
        case multiArray(MLMultiArrayDataType)
        case image
    }

    private struct LoadedModel: @unchecked Sendable {
        let stem: String
        let model: MLModel
        let inputName: String
        let outputName: String
        let inputKind: InputKind
        let tileSize: Int
        let scale: Int
        let outputMax: Float
    }

    private final class ModelCache: @unchecked Sendable {
        static let shared = ModelCache()
        private let lock = NSLock()
        private var cached: LoadedModel?
        private var generation: UInt64 = 0

        func invalidate() {
            lock.lock()
            cached = nil
            generation &+= 1
            lock.unlock()
        }

        func getOrLoad() throws -> LoadedModel {
            lock.lock()
            if let existing = cached {
                lock.unlock()
                return existing
            }
            let expectedGen = generation
            lock.unlock()

            guard let found = SuperRes.locateModelFile() else {
                throw AppError.message("未找到超分模型（PurePhoto_SPAN_x4.mlpackage）")
            }

            let compiledURL: URL
            if found.url.pathExtension == "mlmodelc" {
                compiledURL = found.url
            } else {
                compiledURL = try MLModel.compileModel(at: found.url)
            }

            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndGPU
            let mlModel = try MLModel(contentsOf: compiledURL, configuration: config)
            let loaded = try SuperRes.inspectModel(mlModel, stem: found.stem)

            lock.lock()
            if generation == expectedGen {
                cached = loaded
            }
            lock.unlock()
            return loaded
        }
    }

    static func invalidateModelCache() {
        ModelCache.shared.invalidate()
    }

    /// Searches `Documents/Models/` first (user imported/downloaded), then `Bundle/Assets/`, then Bundle root.
    private static func locateModelFile() -> (stem: String, url: URL)? {
        let fm = FileManager.default
        let searchRoots: [URL] = [
            ModelSpec.externalModelsDirectory,
            ModelSpec.bundledModelsDirectory,
            Bundle.main.bundleURL,
        ]
        for stem in candidateNames {
            for root in searchRoots {
                for ext in ["mlmodelc", "mlpackage"] {
                    let candidate = root.appendingPathComponent("\(stem).\(ext)")
                    if fm.fileExists(atPath: candidate.path) {
                        return (stem, candidate)
                    }
                }
            }
        }
        return nil
    }

    static var isModelAvailable: Bool {
        locateModelFile() != nil
    }

    static var activeModelName: String? {
        locateModelFile()?.stem
    }

    static var activeModelDisplayName: String {
        guard let stem = activeModelName else { return "未安装模型" }
        switch stem {
        case "PurePhoto_SPAN_x4", "PurePhoto_SPAN", "4x_PurePhoto_SPAN", "SPAN_x4":
            return "PurePhoto-SPAN 4×"
        case "PurePhoto_SPAN_x2", "SPAN_x2":
            return "PurePhoto-SPAN 2×"
        case "PurePhoto_RealPLKSR_x4", "RealPLKSR_x4":
            return "PurePhoto-RealPLKSR 4×"
        default:
            return stem
        }
    }

    private static func inspectModel(_ model: MLModel, stem: String) throws -> LoadedModel {
        let desc = model.modelDescription
        guard let (inName, inDesc) = desc.inputDescriptionsByName.first else {
            throw AppError.message("超分模型缺少输入描述")
        }
        guard let (outName, outDesc) = desc.outputDescriptionsByName.first else {
            throw AppError.message("超分模型缺少输出描述")
        }

        let inputKind: InputKind
        let inTile: Int
        if let ma = inDesc.multiArrayConstraint {
            inputKind = .multiArray(ma.dataType)
            let shape = ma.shape.map { $0.intValue }
            inTile = shape.count >= 4 ? max(64, shape[2]) : 512
        } else if let img = inDesc.imageConstraint {
            inputKind = .image
            inTile = max(64, img.pixelsWide)
        } else {
            throw AppError.message("不支持的超分模型输入格式")
        }

        var outTile = inTile * 4
        if let ma = outDesc.multiArrayConstraint {
            let shape = ma.shape.map { $0.intValue }
            if shape.count >= 4, shape[2] > 0 { outTile = shape[2] }
        } else if let img = outDesc.imageConstraint, img.pixelsWide > 0 {
            outTile = img.pixelsWide
        }

        let scale = max(2, min(4, outTile / max(1, inTile)))
        let userMeta = desc.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        let metaMax = userMeta["CXO.outputMax"] ?? userMeta["FilmEdit.outputMax"]
        let outputMax: Float = (metaMax == "255") ? 255.0 : 1.0

        return LoadedModel(
            stem: stem,
            model: model,
            inputName: inName,
            outputName: outName,
            inputKind: inputKind,
            tileSize: inTile,
            scale: scale,
            outputMax: outputMax
        )
    }

    // MARK: - Resolution Plan

    static func plan(width: Int, height: Int, requestedScale: SuperResScale = .x2) -> SuperResPlan {
        let w = max(1, width)
        let h = max(1, height)
        let inPixels = Double(w) * Double(h)

        if requestedScale == .off {
            return SuperResPlan(
                inputWidth: w, inputHeight: h,
                outputWidth: w, outputHeight: h,
                requestedScale: .off,
                effectiveScale: 1.0,
                bypassedBecauseAlreadyHighRes: false
            )
        }

        if inPixels >= Double(maxOutputPixels) {
            return SuperResPlan(
                inputWidth: w, inputHeight: h,
                outputWidth: w, outputHeight: h,
                requestedScale: requestedScale,
                effectiveScale: 1.0,
                bypassedBecauseAlreadyHighRes: true
            )
        }

        let targetScale = Double(requestedScale.factor)
        let maxAllowedScale = sqrt(Double(maxOutputPixels) / inPixels)
        let effScale = min(targetScale, maxAllowedScale)
        if effScale <= 1.02 {
            return SuperResPlan(
                inputWidth: w, inputHeight: h,
                outputWidth: w, outputHeight: h,
                requestedScale: requestedScale,
                effectiveScale: 1.0,
                bypassedBecauseAlreadyHighRes: true
            )
        }

        let outW = max(w, Int((Double(w) * effScale).rounded()))
        let outH = max(h, Int((Double(h) * effScale).rounded()))
        return SuperResPlan(
            inputWidth: w, inputHeight: h,
            outputWidth: outW, outputHeight: outH,
            requestedScale: requestedScale,
            effectiveScale: Double(outW) / Double(w),
            bypassedBecauseAlreadyHighRes: false
        )
    }

    static func formattedSummary(width: Int, height: Int, requestedScale: SuperResScale = .x2) -> String {
        let p = plan(width: width, height: height, requestedScale: requestedScale)
        if p.requestedScale == .off {
            return String(format: "%d×%d (%.1f MP)", p.inputWidth, p.inputHeight, p.inputMegapixels)
        }
        if p.bypassedBecauseAlreadyHighRes {
            return String(format: "%d×%d (%.1f MP · 已达 50MP 上限)", p.inputWidth, p.inputHeight, p.inputMegapixels)
        }
        return String(format: "%d×%d → %d×%d (%.1f MP)", p.inputWidth, p.inputHeight, p.outputWidth, p.outputHeight, p.outputMegapixels)
    }

    // MARK: - Main Export Entry Point (16-bit Linear / Display P3 Luminance Detail Transfer)

    /// Upscales `frame` in-place via 16-bit linear luminance detail transfer.
    /// - Parameters:
    ///   - frame: Source `LinearFrame` (3-float RGB).
    ///   - config: Super-resolution scale & detail transfer strength.
    ///   - isLinearSpace: `true` when `frame` is linear scene-referred RGB (RAW pre-film or linearized Display RGB);
    ///     `false` when `frame` is already perceptually gamma-encoded.
    ///   - interactive: Never runs on interactive previews.
    ///   - progress: Progress callback `(0...1)`.
    static func apply(
        _ frame: LinearFrame,
        config: SuperResConfig,
        isLinearSpace: Bool = true,
        interactive: Bool,
        progress: ((Double) throws -> Void)? = nil
    ) throws -> LinearFrame {
        guard !interactive, config.isActive else { return frame }
        let p = plan(width: frame.w, height: frame.h, requestedScale: config.scale)
        guard !p.bypassedBecauseAlreadyHighRes, p.outputWidth > frame.w || p.outputHeight > frame.h else {
            return frame
        }

        let loaded = try ModelCache.shared.getOrLoad()
        try progress?(0.02)

        // 1. Prepare sRGB [0, 1] working copy for neural network input (model operates in sRGB [0, 1]).
        let srcW = frame.w
        let srcH = frame.h
        let outW = p.outputWidth
        let outH = p.outputHeight

        // 2. Run tiled CoreML inference -> .L16 (UInt16) perceptual luminance buffer (mmap-backed for large sizes).
        var lumaRes = try inferLuminanceL16(
            from: frame,
            isLinearInput: isLinearSpace,
            loaded: loaded,
            targetWidth: outW,
            targetHeight: outH,
            progress: { frac in try progress?(0.05 + frac * 0.65) }
        )

        // If a 2× legacy model was used for a 4× request, run a second pass on the upscaled frame.
        if loaded.scale == 2 && p.effectiveScale > 2.15 {
            let midBase = try upscaleLinearFrame(frame, toWidth: lumaRes.width, toHeight: lumaRes.height)
            let midCombined = try applyDetailTransfer(
                base: midBase,
                srLumaL16: lumaRes.data,
                srWidth: lumaRes.width,
                srHeight: lumaRes.height,
                isLinearSpace: isLinearSpace,
                strength: config.detail
            )
            lumaRes = try inferLuminanceL16(
                from: midCombined,
                isLinearInput: isLinearSpace,
                loaded: loaded,
                targetWidth: outW,
                targetHeight: outH,
                progress: { frac in try progress?(0.70 + frac * 0.15) }
            )
        }

        // Resample .L16 luminance buffer to exact (outW, outH) when model scale > effectiveScale (e.g. 4× model for 2× output or 50MP cap).
        let finalLuma: Data
        if lumaRes.width != outW || lumaRes.height != outH {
            finalLuma = try resampleL16(
                lumaRes.data,
                fromWidth: lumaRes.width, fromHeight: lumaRes.height,
                toWidth: outW, toHeight: outH
            )
        } else {
            finalLuma = lumaRes.data
        }
        try progress?(0.86)

        // 3. High-quality Lanczos / Catmull-Rom upscale of the full-gamut LinearFrame (preserves P3 & >1.0 highlights).
        let baseUp = try upscaleLinearFrame(frame, toWidth: outW, toHeight: outH)
        try progress?(0.92)

        // 4. Metal `srDetailTransferPass` (with exact CPU fallback) transfers linear luminance detail onto `baseUp`.
        let result = try applyDetailTransfer(
            base: baseUp,
            srLumaL16: finalLuma,
            srWidth: outW,
            srHeight: outH,
            isLinearSpace: isLinearSpace,
            strength: config.detail
        )
        try progress?(1.0)
        return result
    }

    // MARK: - Local Patch Comparison for SRCompareView

    /// Renders a centered local crop pair `(baseBicubic, srDetailTransfer)` for interactive split-curtain inspection.
    static func upscalePatch(
        sourceCGImage: CGImage,
        center: CGPoint,
        scale: SuperResScale,
        detail: Float,
        progress: ((Double) -> Void)? = nil
    ) throws -> (base: CGImage, sr: CGImage, modelName: String) {
        let effectiveScale: SuperResScale = (scale == .off) ? .x2 : scale
        let loaded = try ModelCache.shared.getOrLoad()
        let imgW = sourceCGImage.width
        let imgH = sourceCGImage.height
        let patchSide = min(384, min(imgW, imgH))
        guard patchSide >= 32 else { throw AppError.message("图像尺寸过小，无法局部对比") }

        let cx = max(0, min(imgW - patchSide, Int((center.x * CGFloat(imgW)).rounded()) - patchSide / 2))
        let cy = max(0, min(imgH - patchSide, Int((center.y * CGFloat(imgH)).rounded()) - patchSide / 2))
        let cropRect = CGRect(x: cx, y: cy, width: patchSide, height: patchSide)
        guard let cropped = sourceCGImage.cropping(to: cropRect) else {
            throw AppError.message("无法裁剪局部区域")
        }

        // Convert cropped CGImage into a LinearFrame (linearized sRGB/P3).
        let patchFrame = try linearFrameFromCGImage(cropped)
        let outSide = patchSide * effectiveScale.factor

        progress?(0.15)
        let baseFrame = try upscaleLinearFrame(patchFrame, toWidth: outSide, toHeight: outSide)
        progress?(0.30)

        let srFrame = try apply(
            patchFrame,
            config: SuperResConfig(scale: effectiveScale, detail: detail),
            isLinearSpace: true,
            interactive: false,
            progress: { p in progress?(0.30 + p * 0.65) }
        )

        let cs = sourceCGImage.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let baseCG = try cgImageFromLinearFrame(baseFrame, colorSpace: cs)
        let srCG = try cgImageFromLinearFrame(srFrame, colorSpace: cs)
        progress?(1.0)
        return (baseCG, srCG, activeModelDisplayName)
    }

    // MARK: - Tiled CoreML Inference -> .L16 Perceptual Luminance Buffer

    private static func allocateL16Buffer(pixelCount: Int) throws -> Data {
        let byteCount = pixelCount * MemoryLayout<UInt16>.size
        if byteCount >= mmapThresholdBytes, let mapped = FileBackedBitmap.makeData(byteCount: byteCount) {
            return mapped.data
        }
        return Data(count: byteCount)
    }

    private static func inferLuminanceL16(
        from frame: LinearFrame,
        isLinearInput: Bool,
        loaded: LoadedModel,
        targetWidth: Int,
        targetHeight: Int,
        progress: ((Double) throws -> Void)?
    ) throws -> (data: Data, width: Int, height: Int) {
        let srcW = frame.w
        let srcH = frame.h
        let scale = loaded.scale
        let outW = srcW * scale
        let outH = srcH * scale
        let tile = loaded.tileSize
        let pad = min(16, max(8, tile / 32))
        let step = max(16, tile - pad * 2)

        var lumaOut = try allocateL16Buffer(pixelCount: outW * outH)

        let cols = (srcW + step - 1) / step
        let rows = (srcH + step - 1) / step
        let totalTiles = max(1, cols * rows)
        var doneTiles = 0

        for ty in 0..<rows {
            let coreY0 = ty * step
            let coreY1 = min(srcH, coreY0 + step)
            let inY0 = coreY0 - pad

            for tx in 0..<cols {
                let coreX0 = tx * step
                let coreX1 = min(srcW, coreX0 + step)
                let inX0 = coreX0 - pad

                try autoreleasepool {
                    let outputProvider = try runSingleTile(
                        frame: frame,
                        isLinearInput: isLinearInput,
                        originX: inX0,
                        originY: inY0,
                        loaded: loaded
                    )
                    try writeTileLuminanceL16(
                        provider: outputProvider,
                        loaded: loaded,
                        inOriginX: inX0,
                        inOriginY: inY0,
                        coreX0: coreX0, coreX1: coreX1,
                        coreY0: coreY0, coreY1: coreY1,
                        outW: outW,
                        dest: &lumaOut
                    )
                }

                doneTiles += 1
                try progress?(Double(doneTiles) / Double(totalTiles))
            }
        }

        return (lumaOut, outW, outH)
    }

    private static func runSingleTile(
        frame: LinearFrame,
        isLinearInput: Bool,
        originX: Int,
        originY: Int,
        loaded: LoadedModel
    ) throws -> MLFeatureProvider {
        let tile = loaded.tileSize
        let srcW = frame.w
        let srcH = frame.h
        let planeStride = tile * tile

        let featureValue: MLFeatureValue
        switch loaded.inputKind {
        case .multiArray(let dataType):
            let effectiveType: MLMultiArrayDataType = (dataType == .float16 || dataType == .float32) ? dataType : .float32
            let array = try MLMultiArray(shape: [1, 3, NSNumber(value: tile), NSNumber(value: tile)], dataType: effectiveType)

            if effectiveType == .float16 {
                let dst = array.dataPointer.assumingMemoryBound(to: Float16.self)
                for y in 0..<tile {
                    // Edge-clamp replication eliminates border ringing on partial edge tiles.
                    let sy = min(srcH - 1, max(0, originY + y))
                    let rowBase = sy * srcW
                    let dstRow = y * tile
                    for x in 0..<tile {
                        let sx = min(srcW - 1, max(0, originX + x))
                        let idx = (rowBase + sx) * 3
                        let r = isLinearInput ? linearToSRGB(frame.data[idx]) : clamp01(frame.data[idx])
                        let g = isLinearInput ? linearToSRGB(frame.data[idx + 1]) : clamp01(frame.data[idx + 1])
                        let b = isLinearInput ? linearToSRGB(frame.data[idx + 2]) : clamp01(frame.data[idx + 2])
                        let p = dstRow + x
                        dst[p] = Float16(r)
                        dst[planeStride + p] = Float16(g)
                        dst[planeStride * 2 + p] = Float16(b)
                    }
                }
            } else {
                let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
                for y in 0..<tile {
                    let sy = min(srcH - 1, max(0, originY + y))
                    let rowBase = sy * srcW
                    let dstRow = y * tile
                    for x in 0..<tile {
                        let sx = min(srcW - 1, max(0, originX + x))
                        let idx = (rowBase + sx) * 3
                        let r = isLinearInput ? linearToSRGB(frame.data[idx]) : clamp01(frame.data[idx])
                        let g = isLinearInput ? linearToSRGB(frame.data[idx + 1]) : clamp01(frame.data[idx + 1])
                        let b = isLinearInput ? linearToSRGB(frame.data[idx + 2]) : clamp01(frame.data[idx + 2])
                        let p = dstRow + x
                        dst[p] = r
                        dst[planeStride + p] = g
                        dst[planeStride * 2 + p] = b
                    }
                }
            }
            featureValue = MLFeatureValue(multiArray: array)

        case .image:
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ]
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, tile, tile,
                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            )
            guard status == kCVReturnSuccess, let pixelBuffer = pb else {
                throw AppError.message("无法创建超分模型输入缓存")
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                throw AppError.message("超分输入缓存不可写")
            }
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<tile {
                let sy = min(srcH - 1, max(0, originY + y))
                let rowBase = sy * srcW
                let dstRow = y * bpr
                for x in 0..<tile {
                    let sx = min(srcW - 1, max(0, originX + x))
                    let idx = (rowBase + sx) * 3
                    let r = isLinearInput ? linearToSRGB(frame.data[idx]) : clamp01(frame.data[idx])
                    let g = isLinearInput ? linearToSRGB(frame.data[idx + 1]) : clamp01(frame.data[idx + 1])
                    let b = isLinearInput ? linearToSRGB(frame.data[idx + 2]) : clamp01(frame.data[idx + 2])
                    let p = dstRow + x * 4
                    bytes[p] = UInt8(min(255, max(0, Int((b * 255.0).rounded()))))
                    bytes[p + 1] = UInt8(min(255, max(0, Int((g * 255.0).rounded()))))
                    bytes[p + 2] = UInt8(min(255, max(0, Int((r * 255.0).rounded()))))
                    bytes[p + 3] = 255
                }
            }
            featureValue = MLFeatureValue(pixelBuffer: pixelBuffer)
        }

        let inputProvider = try MLDictionaryFeatureProvider(dictionary: [loaded.inputName: featureValue])
        return try loaded.model.prediction(from: inputProvider)
    }

    /// Decodes model sRGB output back to linear space, computes true linear luminance,
    /// and stores perceptual sRGB-encoded `.L16` (`UInt16`) into `dest`.
    private static func writeTileLuminanceL16(
        provider: MLFeatureProvider,
        loaded: LoadedModel,
        inOriginX: Int,
        inOriginY: Int,
        coreX0: Int, coreX1: Int,
        coreY0: Int, coreY1: Int,
        outW: Int,
        dest: inout Data
    ) throws {
        guard let outVal = provider.featureValue(for: loaded.outputName) else {
            throw AppError.message("超分模型未返回输出")
        }

        let scale = loaded.scale
        let outTile = loaded.tileSize * scale
        let invMax: Float = 1.0 / max(1e-6, loaded.outputMax)

        let localX0 = (coreX0 - inOriginX) * scale
        let localY0 = (coreY0 - inOriginY) * scale
        let copyW = (coreX1 - coreX0) * scale
        let copyH = (coreY1 - coreY0) * scale
        let dstX0 = coreX0 * scale
        let dstY0 = coreY0 * scale

        try dest.withUnsafeMutableBytes { rawDst in
            let dstPtr = rawDst.bindMemory(to: UInt16.self)

            if let array = outVal.multiArrayValue {
                let planeStride = outTile * outTile
                if array.dataType == .float16 {
                    let src = array.dataPointer.assumingMemoryBound(to: Float16.self)
                    for dy in 0..<copyH {
                        let sy = localY0 + dy
                        let srcRow = sy * outTile
                        let dstRow = (dstY0 + dy) * outW + dstX0
                        for dx in 0..<copyW {
                            let sp = srcRow + localX0 + dx
                            let r = sRGBToLinear(clamp01(Float(src[sp]) * invMax))
                            let g = sRGBToLinear(clamp01(Float(src[planeStride + sp]) * invMax))
                            let b = sRGBToLinear(clamp01(Float(src[planeStride * 2 + sp]) * invMax))
                            let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            let encY = linearToSRGB(linY)
                            dstPtr[dstRow + dx] = UInt16(min(65535, max(0, Int((encY * 65535.0).rounded()))))
                        }
                    }
                } else {
                    let src = array.dataPointer.assumingMemoryBound(to: Float.self)
                    for dy in 0..<copyH {
                        let sy = localY0 + dy
                        let srcRow = sy * outTile
                        let dstRow = (dstY0 + dy) * outW + dstX0
                        for dx in 0..<copyW {
                            let sp = srcRow + localX0 + dx
                            let r = sRGBToLinear(clamp01(src[sp] * invMax))
                            let g = sRGBToLinear(clamp01(src[planeStride + sp] * invMax))
                            let b = sRGBToLinear(clamp01(src[planeStride * 2 + sp] * invMax))
                            let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            let encY = linearToSRGB(linY)
                            dstPtr[dstRow + dx] = UInt16(min(65535, max(0, Int((encY * 65535.0).rounded()))))
                        }
                    }
                }
            } else if let pb = outVal.imageBufferValue {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(pb) else {
                    throw AppError.message("无法读取超分输出缓存")
                }
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                let src = base.assumingMemoryBound(to: UInt8.self)
                let inv255: Float = 1.0 / 255.0
                for dy in 0..<copyH {
                    let sy = localY0 + dy
                    let srcRow = sy * bpr
                    let dstRow = (dstY0 + dy) * outW + dstX0
                    for dx in 0..<copyW {
                        let p = srcRow + (localX0 + dx) * 4
                        let b = sRGBToLinear(Float(src[p]) * inv255)
                        let g = sRGBToLinear(Float(src[p + 1]) * inv255)
                        let r = sRGBToLinear(Float(src[p + 2]) * inv255)
                        let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        let encY = linearToSRGB(linY)
                        dstPtr[dstRow + dx] = UInt16(min(65535, max(0, Int((encY * 65535.0).rounded()))))
                    }
                }
            } else {
                throw AppError.message("不支持的超分模型输出格式")
            }
        }
    }

    // MARK: - Metal Detail Transfer Pass (`srDetailTransferPass` with exact CPU fallback)

    private struct SRDetailTransferUniforms {
        var baseOffset: SIMD2<Int32>
        var srOffset: SIMD2<Int32>
        var strength: Float
        var _pad0: Float
    }

    private final class MetalDetailTransfer: @unchecked Sendable {
        static let shared: MetalDetailTransfer? = MetalDetailTransfer()

        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLComputePipelineState

        private init?() {
            guard let dev = MTLCreateSystemDefaultDevice(),
                  let q = dev.makeCommandQueue(),
                  let lib = dev.makeDefaultLibrary(),
                  let fn = lib.makeFunction(name: "srDetailTransferPass"),
                  let pso = try? dev.makeComputePipelineState(function: fn)
            else { return nil }
            precondition(MemoryLayout<SRDetailTransferUniforms>.stride == 24)
            precondition(MemoryLayout<SRDetailTransferUniforms>.alignment == 8)
            self.device = dev
            self.queue = q
            self.pipeline = pso
        }

        func run(
            base: LinearFrame,
            srLumaL16: Data,
            strength: Float
        ) -> LinearFrame? {
            let w = base.w
            let h = base.h
            guard let outFrame = try? LinearFrame(w, h) else { return nil }

            // Process in bounded 512-row horizontal strips to keep GPU texture memory < 64 MiB even at 50MP.
            let stripHeight = min(h, max(64, (4 * 1024 * 1024) / max(1, w)))
            let maxTexDim = 16384
            guard w <= maxTexDim, stripHeight <= maxTexDim else { return nil }

            let rgbaDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: w, height: stripHeight, mipmapped: false
            )
            rgbaDesc.usage = [.shaderRead]
            rgbaDesc.storageMode = .shared

            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: w, height: stripHeight, mipmapped: false
            )
            outDesc.usage = [.shaderWrite]
            outDesc.storageMode = .shared

            let lumaDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Unorm, width: w, height: stripHeight, mipmapped: false
            )
            lumaDesc.usage = [.shaderRead]
            lumaDesc.storageMode = .shared

            guard let baseTex = device.makeTexture(descriptor: rgbaDesc),
                  let srTex = device.makeTexture(descriptor: lumaDesc),
                  let outTex = device.makeTexture(descriptor: outDesc)
            else { return nil }

            var rgbaScratch = [Float](repeating: 1.0, count: w * stripHeight * 4)

            let ok: Bool = srLumaL16.withUnsafeBytes { lumaRaw in
                guard let lumaBase = lumaRaw.baseAddress else { return false }
                for y0 in stride(from: 0, to: h, by: stripHeight) {
                    let rows = min(stripHeight, h - y0)
                    let pxCount = w * rows

                    // Pack RGB32F -> RGBA32F for Metal texture upload
                    let srcOff = y0 * w * 3
                    for i in 0..<pxCount {
                        rgbaScratch[i * 4] = base.data[srcOff + i * 3]
                        rgbaScratch[i * 4 + 1] = base.data[srcOff + i * 3 + 1]
                        rgbaScratch[i * 4 + 2] = base.data[srcOff + i * 3 + 2]
                        rgbaScratch[i * 4 + 3] = 1.0
                    }

                    let region = MTLRegionMake2D(0, 0, w, rows)
                    rgbaScratch.withUnsafeBytes { ptr in
                        baseTex.replace(region: region, mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: w * 16)
                    }
                    srTex.replace(
                        region: region, mipmapLevel: 0,
                        withBytes: lumaBase.advanced(by: y0 * w * 2),
                        bytesPerRow: w * 2
                    )

                    guard let cmd = queue.makeCommandBuffer(),
                          let enc = cmd.makeComputeCommandEncoder()
                    else { return false }

                    var uniforms = SRDetailTransferUniforms(
                        baseOffset: SIMD2<Int32>(0, 0),
                        srOffset: SIMD2<Int32>(0, 0),
                        strength: strength,
                        _pad0: 0
                    )
                    enc.setComputePipelineState(pipeline)
                    enc.setTexture(baseTex, index: 0)
                    enc.setTexture(srTex, index: 1)
                    enc.setTexture(outTex, index: 2)
                    enc.setBytes(&uniforms, length: MemoryLayout<SRDetailTransferUniforms>.stride, index: 0)

                    let tgW = min(16, pipeline.threadExecutionWidth)
                    let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
                    enc.dispatchThreads(
                        MTLSize(width: w, height: rows, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
                    )
                    enc.endEncoding()
                    cmd.commit()
                    cmd.waitUntilCompleted()
                    if cmd.status != .completed { return false }

                    rgbaScratch.withUnsafeMutableBytes { ptr in
                        outTex.getBytes(ptr.baseAddress!, bytesPerRow: w * 16, from: region, mipmapLevel: 0)
                    }
                    for i in 0..<pxCount {
                        outFrame.data[srcOff + i * 3] = rgbaScratch[i * 4]
                        outFrame.data[srcOff + i * 3 + 1] = rgbaScratch[i * 4 + 1]
                        outFrame.data[srcOff + i * 3 + 2] = rgbaScratch[i * 4 + 2]
                    }
                }
                return true
            }
            return ok ? outFrame : nil
        }
    }

    private static func applyDetailTransfer(
        base: LinearFrame,
        srLumaL16: Data,
        srWidth: Int,
        srHeight: Int,
        isLinearSpace: Bool,
        strength: Float
    ) throws -> LinearFrame {
        let k = min(1.0, max(0.0, strength))
        guard k > 1e-4, base.w == srWidth, base.h == srHeight else { return base }

        // Fast GPU Metal path when frame is in linear space (exact `srDetailTransferPass`).
        if isLinearSpace, let metal = MetalDetailTransfer.shared,
           let gpuOut = metal.run(base: base, srLumaL16: srLumaL16, strength: k) {
            return gpuOut
        }

        // Exact CPU fallback (identical math to `srDetailTransferPass`).
        let out = try LinearFrame(base.w, base.h)
        let count = base.w * base.h
        let inv65535: Float = 1.0 / 65535.0
        srLumaL16.withUnsafeBytes { raw in
            let srPtr = raw.bindMemory(to: UInt16.self)
            for i in 0..<count {
                let idx = i * 3
                let r0 = base.data[idx]
                let g0 = base.data[idx + 1]
                let b0 = base.data[idx + 2]

                let lr = isLinearSpace ? r0 : sRGBToLinear(r0)
                let lg = isLinearSpace ? g0 : sRGBToLinear(g0)
                let lb = isLinearSpace ? b0 : sRGBToLinear(b0)

                let baseY = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb
                if baseY <= 1e-4 {
                    out.data[idx] = r0
                    out.data[idx + 1] = g0
                    out.data[idx + 2] = b0
                    continue
                }

                let srLinY = sRGBToLinear(Float(srPtr[i]) * inv65535)
                let blackGuard = smoothstep(0.0005, 0.005, baseY)
                let hdrGuard = 1.0 - smoothstep(0.88, 1.12, baseY)
                let effStrength = k * blackGuard * hdrGuard

                let ratio = min(2.80, max(0.35, srLinY / baseY))
                let gain = 1.0 + (ratio - 1.0) * effStrength

                if isLinearSpace {
                    out.data[idx] = lr * gain
                    out.data[idx + 1] = lg * gain
                    out.data[idx + 2] = lb * gain
                } else {
                    out.data[idx] = linearToSRGB(lr * gain)
                    out.data[idx + 1] = linearToSRGB(lg * gain)
                    out.data[idx + 2] = linearToSRGB(lb * gain)
                }
            }
        }
        return out
    }

    // MARK: - High-Quality Separable Resampling (LinearFrame & .L16)

    /// Separable Catmull-Rom / Lanczos-2 upscale of a 3-float `LinearFrame` (preserves P3 & >1.0 highlights).
    private static func upscaleLinearFrame(_ src: LinearFrame, toWidth dstW: Int, toHeight dstH: Int) throws -> LinearFrame {
        if src.w == dstW && src.h == dstH { return src }
        let srcW = src.w
        let srcH = src.h

        // Horizontal pass into intermediate (dstW × srcH)
        let horiz = try LinearFrame(dstW, srcH)
        let scaleX = Double(srcW) / Double(dstW)
        var xIdx = [Int](repeating: 0, count: dstW * 4)
        var xWgt = [Float](repeating: 0, count: dstW * 4)
        for x in 0..<dstW {
            let fx = (Double(x) + 0.5) * scaleX - 0.5
            let ix = Int(floor(fx))
            let t = Float(fx - Double(ix))
            let w = catmullRomWeights(t)
            xIdx[x * 4 + 0] = min(srcW - 1, max(0, ix - 1))
            xIdx[x * 4 + 1] = min(srcW - 1, max(0, ix))
            xIdx[x * 4 + 2] = min(srcW - 1, max(0, ix + 1))
            xIdx[x * 4 + 3] = min(srcW - 1, max(0, ix + 2))
            xWgt[x * 4 + 0] = w.0
            xWgt[x * 4 + 1] = w.1
            xWgt[x * 4 + 2] = w.2
            xWgt[x * 4 + 3] = w.3
        }

        DispatchQueue.concurrentPerform(iterations: srcH) { y in
            let sRow = y * srcW * 3
            let dRow = y * dstW * 3
            for x in 0..<dstW {
                let k = x * 4
                let i0 = sRow + xIdx[k] * 3
                let i1 = sRow + xIdx[k + 1] * 3
                let i2 = sRow + xIdx[k + 2] * 3
                let i3 = sRow + xIdx[k + 3] * 3
                let w0 = xWgt[k], w1 = xWgt[k + 1], w2 = xWgt[k + 2], w3 = xWgt[k + 3]
                let d = dRow + x * 3
                horiz.data[d]     = src.data[i0] * w0 + src.data[i1] * w1 + src.data[i2] * w2 + src.data[i3] * w3
                horiz.data[d + 1] = src.data[i0 + 1] * w0 + src.data[i1 + 1] * w1 + src.data[i2 + 1] * w2 + src.data[i3 + 1] * w3
                horiz.data[d + 2] = src.data[i0 + 2] * w0 + src.data[i1 + 2] * w1 + src.data[i2 + 2] * w2 + src.data[i3 + 2] * w3
            }
        }

        // Vertical pass into final (dstW × dstH)
        let out = try LinearFrame(dstW, dstH)
        let scaleY = Double(srcH) / Double(dstH)
        DispatchQueue.concurrentPerform(iterations: dstH) { y in
            let fy = (Double(y) + 0.5) * scaleY - 0.5
            let iy = Int(floor(fy))
            let t = Float(fy - Double(iy))
            let (w0, w1, w2, w3) = catmullRomWeights(t)
            let r0 = min(srcH - 1, max(0, iy - 1)) * dstW * 3
            let r1 = min(srcH - 1, max(0, iy)) * dstW * 3
            let r2 = min(srcH - 1, max(0, iy + 1)) * dstW * 3
            let r3 = min(srcH - 1, max(0, iy + 2)) * dstW * 3
            let dRow = y * dstW * 3
            for i in 0..<(dstW * 3) {
                out.data[dRow + i] = horiz.data[r0 + i] * w0 + horiz.data[r1 + i] * w1 + horiz.data[r2 + i] * w2 + horiz.data[r3 + i] * w3
            }
        }
        return out
    }

    private static func resampleL16(
        _ src: Data,
        fromWidth srcW: Int, fromHeight srcH: Int,
        toWidth dstW: Int, toHeight dstH: Int
    ) throws -> Data {
        var dst = try allocateL16Buffer(pixelCount: dstW * dstH)
        let scaleX = Double(srcW) / Double(dstW)
        let scaleY = Double(srcH) / Double(dstH)

        src.withUnsafeBytes { rawSrc in
            dst.withUnsafeMutableBytes { rawDst in
                let sp = rawSrc.bindMemory(to: UInt16.self)
                let dp = rawDst.bindMemory(to: UInt16.self)
                DispatchQueue.concurrentPerform(iterations: dstH) { y in
                    let fy = (Double(y) + 0.5) * scaleY - 0.5
                    let y0 = min(srcH - 1, max(0, Int(floor(fy))))
                    let y1 = min(srcH - 1, y0 + 1)
                    let wy = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let r0 = y0 * srcW
                    let r1 = y1 * srcW
                    let dRow = y * dstW
                    for x in 0..<dstW {
                        let fx = (Double(x) + 0.5) * scaleX - 0.5
                        let x0 = min(srcW - 1, max(0, Int(floor(fx))))
                        let x1 = min(srcW - 1, x0 + 1)
                        let wx = Float(max(0.0, min(1.0, fx - Double(x0))))
                        let v00 = Float(sp[r0 + x0])
                        let v10 = Float(sp[r0 + x1])
                        let v01 = Float(sp[r1 + x0])
                        let v11 = Float(sp[r1 + x1])
                        let top = v00 + (v10 - v00) * wx
                        let bot = v01 + (v11 - v01) * wx
                        let val = top + (bot - top) * wy
                        dp[dRow + x] = UInt16(min(65535, max(0, Int(val.rounded()))))
                    }
                }
            }
        }
        return dst
    }

    // MARK: - CGImage Helpers for Patch Compare

    private static func linearFrameFromCGImage(_ cg: CGImage) throws -> LinearFrame {
        let w = cg.width
        let h = cg.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AppError.message("无法解码局部对比图块")
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let frame = try LinearFrame(w, h)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<(w * h) {
            frame.data[i * 3] = sRGBToLinear(Float(rgba[i * 4]) * inv255)
            frame.data[i * 3 + 1] = sRGBToLinear(Float(rgba[i * 4 + 1]) * inv255)
            frame.data[i * 3 + 2] = sRGBToLinear(Float(rgba[i * 4 + 2]) * inv255)
        }
        return frame
    }

    private static func cgImageFromLinearFrame(_ frame: LinearFrame, colorSpace: CGColorSpace) throws -> CGImage {
        let w = frame.w
        let h = frame.h
        var rgba = Data(count: w * h * 4)
        rgba.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) {
                p[i * 4]     = UInt8(min(255, max(0, Int((linearToSRGB(frame.data[i * 3]) * 255.0).rounded()))))
                p[i * 4 + 1] = UInt8(min(255, max(0, Int((linearToSRGB(frame.data[i * 3 + 1]) * 255.0).rounded()))))
                p[i * 4 + 2] = UInt8(min(255, max(0, Int((linearToSRGB(frame.data[i * 3 + 2]) * 255.0).rounded()))))
                p[i * 4 + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let cg = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              )
        else {
            throw AppError.message("无法生成局部对比图")
        }
        return cg
    }

    // MARK: - Math Utilities

    @inline(__always)
    private static func clamp01(_ x: Float) -> Float {
        min(1.0, max(0.0, x))
    }

    @inline(__always)
    private static func sRGBToLinear(_ c: Float) -> Float {
        let v = clamp01(c)
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    private static func linearToSRGB(_ c: Float) -> Float {
        let v = clamp01(c)
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(1.0, max(0.0, (x - edge0) / max(1e-6, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func catmullRomWeights(_ t: Float) -> (Float, Float, Float, Float) {
        let t2 = t * t
        let t3 = t2 * t
        let w0 = -0.5 * t3 + t2 - 0.5 * t
        let w1 =  1.5 * t3 - 2.5 * t2 + 1.0
        let w2 = -1.5 * t3 + 2.0 * t2 + 0.5 * t
        let w3 =  0.5 * t3 - 0.5 * t2
        return (w0, w1, w2, w3)
    }
}
