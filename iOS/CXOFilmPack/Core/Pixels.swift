import Foundation
import Darwin
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers
import CxoShared
#if canImport(CxoRaw)
import CxoRaw
#endif

struct LinearRawMeta: Sendable {
    let sourceId: String
    let temperatureKelvin: Float
    let exposureBiasEv: Float
    let decoderRecoveryEv: Float
    let sampleRgbaFloat: Data?
    let sampleWidth: Int
    let sampleHeight: Int
}

/// Tightly packed RGBA. Apple linear RAW uses Float32 ROMM RGB. Other paths use RGB8 or RGB16.
struct PixelBuffer: @unchecked Sendable {
    let width: Int
    let height: Int
    let data: Data
    let is16: Bool
    var isFloat = false
    var cameraRaw: CameraRawSource? = nil
    var linearRaw: LinearRawMeta? = nil
    var cacheBacked = false

    /// Large exports use a file-backed bitmap so the OS can reclaim completed pages under memory pressure.
    static func fileBackedBitmap(count: Int) -> Data? {
        if count <= 64 * 1024 * 1024 { return Data(count: count) }
        var template = FileManager.default.temporaryDirectory
            .appendingPathComponent("cxo-export-bitmap-XXXXXX").path.utf8CString
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard template.withUnsafeBufferPointer({ unlink($0.baseAddress!) }) == 0 else { return nil }
        var reservation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                   fst_offset: 0, fst_length: off_t(count), fst_bytesalloc: 0)
        _ = fcntl(fd, F_PREALLOCATE, &reservation)
        guard ftruncate(fd, off_t(count)) == 0,
              let mapped = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else { return nil }
        return Data(bytesNoCopy: mapped, count: count, deallocator: .custom { pointer, length in
            munmap(pointer, length)
        })
    }

    func bandData(top: Int, rows: Int) throws -> Data {
        guard !cacheBacked else { throw AppError.message("RGB16 缓存需要按 RAW 分带读取") }
        return data.subdata(in: (top * width * bytesPerPixel)..<((top + rows) * width * bytesPerPixel))
    }

    var supportsAIDenoise: Bool { cameraRaw?.isSingleFrame == true && linearRaw == nil }

    var bytesPerPixel: Int { isFloat ? 16 : (is16 ? 8 : 4) }

    func cgImage() -> CGImage? {
        guard cameraRaw == nil && !isFloat else { return nil }
        guard let provider = CGDataProvider(data: data as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        if is16 {
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                           space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func uiImage() -> UIImage? { cgImage().map { UIImage(cgImage: $0) } }

    /// 8-bit copy whose longest edge is at most `maxEdge`.
    func downscaled(maxEdge: Int) -> PixelBuffer? {
        guard let cg = cgImage(), let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1.0, Double(maxEdge) / Double(max(width, height)))
        let w = max(1, Int((Double(width) * scale).rounded())), h = max(1, Int((Double(height) * scale).rounded()))
        var out = Data(count: w * h * 4)
        let ok: Bool = out.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? PixelBuffer(width: w, height: h, data: out, is16: false) : nil
    }
}

/// Shared ownership keeps the cache alive until the last queued band has finished.
final class CameraRawSource: @unchecked Sendable {
    let cacheURL: URL
    let width: Int, height: Int
    let model: String, make: String
    let rawBps: Int32, maximumAfterProcess: Int32
    let camMul: [Float]
    let isSingleFrame: Bool

#if canImport(CxoRaw)
    init(cacheURL: URL, info: cxo_raw_info) {
        self.cacheURL = cacheURL
        width = Int(info.width); height = Int(info.height)
        isSingleFrame = info.raw_count == 1
        var modelBytes = info.model, makeBytes = info.make
        model = withUnsafeBytes(of: &modelBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        make = withUnsafeBytes(of: &makeBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        rawBps = info.raw_bps; maximumAfterProcess = Int32(info.maximum_after_process)
        camMul = [info.cam_mul.0, info.cam_mul.1, info.cam_mul.2, info.cam_mul.3]
    }
#else
    private init() {
        cacheURL = URL(fileURLWithPath: "/dev/null")
        width = 0; height = 0; model = ""; make = ""
        rawBps = 0; maximumAfterProcess = 0; camMul = [1, 1, 1, 1]
    }
#endif

    deinit { try? FileManager.default.removeItem(at: cacheURL) }
}

/// An opened photograph, kept on disk (memory-mapped on demand) so many photos can be open at once.
/// Camera RAW uses LibRaw + body calibration; ProRAW/linear DNG always use Core Image.
/// Mutable decode state is accessed exclusively on RenderQueue.
final class SourceImage: @unchecked Sendable {
    let url: URL
    let isRaw: Bool
    let properties: [String: Any]
    let pixelSize: (width: Int, height: Int)
    private var bitmapPreview: PixelBuffer?
    private var cameraCache: CameraRawSource?
    private var rawBuffers: [Int: PixelBuffer] = [:]
    private var linearBuffers: [Int: PixelBuffer] = [:]
    private var linearSample: (data: Data, width: Int, height: Int, temperature: Float)?
    private var indigoChecked = false
    private var indigoProfile: DNGProfile?



    private let ownsCopy: Bool

    deinit { if ownsCopy { try? FileManager.default.removeItem(at: url) } }

    // Never synthesize a thumbnail from the full RAW on the copy worker.
    func embeddedPreview() -> UIImage? {
        guard isRaw, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    init(url: URL, ownsCopy: Bool = false) throws {
        self.ownsCopy = ownsCopy
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)
        let type = src.flatMap { CGImageSourceGetType($0) as String? }
        let props = src.flatMap { CGImageSourceGetCount($0) > 0
            ? CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] : nil } ?? [:]
        var w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0
        var h = props[kCGImagePropertyPixelHeight as String] as? Int ?? 0
        if w <= 0 || h <= 0 {
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            w = exif?[kCGImagePropertyExifPixelXDimension as String] as? Int ?? 0
            h = exif?[kCGImagePropertyExifPixelYDimension as String] as? Int ?? 0
        }
        var raw = type.flatMap { UTType($0) }?.conforms(to: .rawImage) == true
        if w > 0 && h > 0 {
            let orientation = props[kCGImagePropertyOrientation as String] as? Int ?? 1
            if orientation >= 5 { swap(&w, &h) }
            if let extType = UTType(filenameExtension: url.pathExtension), extType.conforms(to: .rawImage) {
                raw = true
            }
        } else {
            #if canImport(CxoRaw)
            // LibRaw already applies display orientation. Do not swap a second time.
            var width: Int32 = 0, height: Int32 = 0
            if cxo_raw_probe_size(url.path, &width, &height) != 0 {
                w = Int(width)
                h = Int(height)
                raw = true
            }
            #endif
        }
        let isDNG = type == "com.adobe.raw-image" || url.pathExtension.lowercased() == "dng"
        if isDNG, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
           let profile = DNGProfile.parse(data), let rawSize = profile.rawDisplaySize,
           rawSize.width * rawSize.height > w * h {
            w = rawSize.width
            h = rawSize.height
        }
        guard w > 0, h > 0 else { throw AppError.message("无法读取这张照片的尺寸") }
        self.url = url
        self.properties = props
        self.pixelSize = (w, h)
        self.isRaw = raw || isDNG
    }

    /// Decode only on the single render worker.
    /// Camera RAW stays on LibRaw, independently of legacy stored settings.
    func makeBuffer(maxEdge: Int, runtime: FilmRuntime, pipeline: RawPipeline) throws -> PixelBuffer {
        let longest = max(pixelSize.width, pixelSize.height)
        let edge = max(16, min(maxEdge, longest))
        if isRaw {
            let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let make = tiff?[kCGImagePropertyTIFFMake as String] as? String ?? ""
            let apple = make.lowercased().contains("apple")
            if !indigoChecked {
                indigoChecked = true
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   ((CGImageSourceGetType(src) as String?) == "com.adobe.raw-image" || url.pathExtension.lowercased() == "dng"),
                   let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                   let profile = DNGProfile.parse(data), profile.needsAdobeRender {
                    if apple || profile.isIndigo { indigoProfile = profile }
                }
            }
            if indigoProfile != nil || apple {
                guard let result = try linearRawBuffer(edge: edge, longest: longest) else {
                    throw AppError.message("无法解码手机 RAW，请检查 DNG 配置和系统版本")
                }
                return result
            }
        }
        #if canImport(CxoRaw)
        if isRaw {
            var librawError: Error?
            if cameraCache == nil {
                // decode_camera checks CFA and dimensions before unpack. Avoid opening the file twice.
                var info = cxo_raw_info()
                var error = [CChar](repeating: 0, count: 512)
                let cache = FileManager.default.temporaryDirectory.appendingPathComponent("cxo-raw-\(UUID().uuidString).rgb16")
                let status = cxo_raw_decode_camera(url.path, cache.path, &info, &error, Int32(error.count))
                if status == 0 {
                    let raw = CameraRawSource(cacheURL: cache, info: info)
                    if (try? IosBridgeKt.rawSupportsCamera(engine: runtime.engine, model: raw.model, make: raw.make)) == true {
                        cameraCache = raw
                    } else {
                        librawError = AppError.message("尚无 \(raw.make) \(raw.model) 的机身标定")
                    }
                } else {
                    librawError = AppError.message(String(cString: error))
                }
            }
            if let raw = cameraCache {
                let fullEdge = max(raw.width, raw.height)
                if maxEdge >= fullEdge {
                    return PixelBuffer(width: raw.width, height: raw.height, data: Data(), is16: true,
                                       cameraRaw: raw, cacheBacked: true)
                }
                if let cached = rawBuffers[maxEdge] { return cached }
                var w: Int32 = 0, h: Int32 = 0
                guard cxo_raw_load_scaled(raw.cacheURL.path, Int32(raw.width), Int32(raw.height), Int32(maxEdge), nil, &w, &h) == 0 else {
                    throw AppError.message("RAW 缩放失败")
                }
                var data = Data(count: Int(w) * Int(h) * 8)
                let status = data.withUnsafeMutableBytes { bytes in
                    cxo_raw_load_scaled(raw.cacheURL.path, Int32(raw.width), Int32(raw.height), Int32(maxEdge),
                                        bytes.baseAddress!.assumingMemoryBound(to: UInt16.self), &w, &h)
                }
                guard status == 0 else { throw AppError.message("RAW 缓存读取失败") }
                let buffer = PixelBuffer(width: Int(w), height: Int(h), data: data, is16: true, cameraRaw: raw)
                if maxEdge == 180 || maxEdge == 360 || maxEdge == 1024 || maxEdge == 2000 { rawBuffers[maxEdge] = buffer }
                return buffer
            }
            // Fallback for linear DNGs, compressed RAWs, or uncalibrated cameras supported by Apple RAW.
            if let fallback = try? linearRawBuffer(edge: edge, longest: longest) {
                return fallback
            }
            if let librawError { throw librawError }
        }
        #endif
        if isRaw {
            if let fallback = try linearRawBuffer(edge: edge, longest: longest) {
                return fallback
            }
            throw AppError.message("LibRaw 不支持该格式或缺少机身标定")
        }
        if maxEdge == 1024, let bitmapPreview { return bitmapPreview }
        let bitmap = try bitmapBuffer(edge: edge)
        if maxEdge == 1024 { bitmapPreview = bitmap }
        return bitmap
    }

    private static let linearProPhotoSpace = CGColorSpace(name: CGColorSpace.rommrgb)
        .flatMap { CGColorSpaceCreateLinearized($0) }
    private static let linearRawContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAf.rawValue,
        .cacheIntermediates: false,
    ])
    private static let rawDecoderExposure: Float = -2.0

    private static func highestDecoderVersion(for filter: CIRAWFilter) -> CIRAWDecoderVersion? {
        filter.supportedDecoderVersions.max { a, b in
            let na = Double(a.rawValue.prefix { $0.isNumber || $0 == "." }) ?? 0
            let nb = Double(b.rawValue.prefix { $0.isNumber || $0 == "." }) ?? 0
            if na != nb { return na < nb }
            return a.rawValue < b.rawValue
        }
    }

    /// Scale a normalized (0,0)-origin CIImage down so its longest edge fits `targetEdge`.
    /// Never uses `CIRAWFilter.scaleFactor < 1.0`, which causes partial crops on Apple ProRAW (FB23076984).
    private static func scaledLinearImage(_ image: CIImage, targetEdge: Int) -> CIImage {
        let ext = image.extent.integral
        let nativeLong = max(ext.width, ext.height)
        guard nativeLong > 0 else { return image }
        let normalized = (ext.minX == 0 && ext.minY == 0)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        guard targetEdge > 0, CGFloat(targetEdge) < nativeLong else { return normalized }
        let scale = CGFloat(targetEdge) / nativeLong
        let scaled = normalized.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1.0
        ])
        let sExt = scaled.extent
        let outW = max(1, Int((ext.width * scale).rounded()))
        let outH = max(1, Int((ext.height * scale).rounded()))
        let aligned = (sExt.minX == 0 && sExt.minY == 0)
            ? scaled
            : scaled.transformed(by: CGAffineTransform(translationX: -sExt.minX, y: -sExt.minY))
        return aligned.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
    }

    /// Decode the main image and analysis sample with the same linear exposure and RAW settings.
    private func linearRawBuffer(edge: Int, longest: Int) throws -> PixelBuffer? {
        if let cached = linearBuffers[edge] { return cached }
        defer { Self.linearRawContext.clearCaches() }
        return try autoreleasepool {
            guard let filter = CIRAWFilter(imageURL: url) else { return nil }
            if let best = Self.highestDecoderVersion(for: filter) {
                filter.decoderVersion = best
            }
            let adobe = indigoProfile
            filter.isGamutMappingEnabled = true
            filter.baselineExposure = Float(adobe?.baselineExposure ?? 0)
            if adobe != nil { filter.orientation = .up }
            filter.boostAmount = 0
            filter.boostShadowAmount = 0
            filter.localToneMapAmount = 0
            filter.extendedDynamicRangeAmount = 0
            filter.exposure = Self.rawDecoderExposure
            // Always decode at native scaleFactor = 1.0 and downscale via Core Image:
            // CIRAWFilter.scaleFactor < 1.0 can crop Apple ProRAW to a partial corner (FB23076984)
            // and mutating scaleFactor on a reused CIRAWFilter can retain stale extents.
            filter.scaleFactor = 1.0

            guard let rawOut = filter.outputImage else { return nil }
            let rawExt = rawOut.extent.integral
            guard rawExt.width > 0, rawExt.height > 0 else { return nil }
            let normalizedRaw = (rawExt.minX == 0 && rawExt.minY == 0)
                ? rawOut
                : rawOut.transformed(by: CGAffineTransform(translationX: -rawExt.minX, y: -rawExt.minY))

            func buildImage(targetEdge: Int) -> CIImage? {
                if let adobe {
                    // Scale in sensor space before IndigoRender (GainMap/Masks use normalized 0..1 coords),
                    // then IndigoRender restores EXIF orientation at the end.
                    let sized = Self.scaledLinearImage(normalizedRaw, targetEdge: targetEdge)
                    let base = sized.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -Self.rawDecoderExposure])
                    return IndigoRender.process(base, profile: adobe)
                } else {
                    return Self.scaledLinearImage(normalizedRaw, targetEdge: targetEdge)
                }
            }

            let rawTemp = filter.neutralTemperature
            let tempKelvin: Float = (rawTemp.isFinite && rawTemp > 0) ? min(max(rawTemp, 2000), 15000) : 5500

            // Cache a lightweight 256px linear sample once for RawColorIntentEstimator
            if linearSample == nil {
                let sampleEdge = min(256, Int(max(rawExt.width, rawExt.height).rounded()))
                guard let sImg = buildImage(targetEdge: sampleEdge),
                      let sBuf = try renderLinearProPhotoFloat(sImg) else { return nil }
                linearSample = (sBuf.data, sBuf.width, sBuf.height, tempKelvin)
            }

            let nativeLongest = Int(max(rawExt.width, rawExt.height).rounded())
            let targetEdge = edge >= longest ? nativeLongest : min(edge, nativeLongest)
            guard let image = buildImage(targetEdge: targetEdge),
                  var buffer = try renderLinearProPhotoFloat(image) else { return nil }
            let sample = linearSample
            let recovery: Float = adobe == nil ? -Self.rawDecoderExposure : 0
            // Neutral engine default until there is a measured, device-specific calibration.
            let model = (properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFModel as String] as? String ?? ""
            let family = adobe == nil ? "proraw" : "indigo"
            let bias: Float = 0.84
            buffer.linearRaw = LinearRawMeta(
                sourceId: "\(family):\(model):\(url.path)",
                temperatureKelvin: sample?.temperature ?? tempKelvin,
                exposureBiasEv: bias + recovery,
                decoderRecoveryEv: recovery,
                sampleRgbaFloat: sample?.data,
                sampleWidth: sample?.width ?? 0,
                sampleHeight: sample?.height ?? 0
            )
            if edge == 180 || edge == 360 || edge == 1024 || edge == 2000 { linearBuffers[edge] = buffer }
            return buffer
        }
    }

    private func renderLinearProPhotoFloat(_ image: CIImage) throws -> PixelBuffer? {
        guard let cs = Self.linearProPhotoSpace else { return nil }
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0, extent.width < 32768, extent.height < 32768 else {
            return nil
        }
        let w = Int(extent.width), h = Int(extent.height)
        let rowBytes = w * 16
        let count = rowBytes * h
        guard var out = PixelBuffer.fileBackedBitmap(count: count) else {
            throw AppError.message("无法分配 RAW 浮点缓存")
        }
        try out.withUnsafeMutableBytes { p in
            let destination = CIRenderDestination(bitmapData: p.baseAddress!, width: w, height: h,
                                                  bytesPerRow: rowBytes, format: .RGBAf)
            destination.colorSpace = cs
            let task = try Self.linearRawContext.startTask(toRender: image, from: extent, to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
            // A decoded opaque RAW must have real alpha, even for a black frame.
            let rgba = p.bindMemory(to: Float.self)
            guard rgba[((h/2)*w + w/2)*4+3] > 0 else { throw AppError.message("系统未返回有效 RAW 像素") }
        }
        return PixelBuffer(width: w, height: h, data: out, is16: false, isFloat: true)
    }

    private func bitmapBuffer(edge: Int) throws -> PixelBuffer {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw AppError.message("无法读取这张照片") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw AppError.message("解码失败") }
        let w = cg.width, h = cg.height
        var out = Data(count: w * h * 4)
        let ok: Bool = out.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)   // transparency is composited over white, as in FilmPack
            ctx.fill(rect)
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: rect)
            return true
        }
        guard ok else { throw AppError.message("解码失败") }
        return PixelBuffer(width: w, height: h, data: out, is16: false)
    }
}

enum TextureLoader {
    /// Bundled PNG → straight-alpha RGBA, long edge ≤ 1024, as the film engine expects.
    static func load(path: String, root: String) -> Texture {
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return blank() }
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = pixels.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return blank() }
        var i = 0
        while i < pixels.count {
            let a = Int(pixels[i + 3])
            if a > 0 && a < 255 {
                for k in 0..<3 { pixels[i + k] = UInt8(min(255, (Int(pixels[i + k]) * 255 + a / 2) / a)) }
            }
            i += 4
        }
        return (try? IosBridgeKt.makeTexture(rgba: Data(pixels), width: Int32(w), height: Int32(h))) ?? blank()
    }

    private static func blank() -> Texture {
        // 1x1 fully transparent; cannot fail for valid sizes.
        return try! IosBridgeKt.makeTexture(rgba: Data([0, 0, 0, 0]), width: 1, height: 1)
    }
}
