import Foundation
import Darwin
import CoreGraphics
import CoreImage
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 预分配 mmap 虚拟内存映射缓冲（防 48MP 水印合成 SIGBUS / OOM）

enum FileBackedBitmap {
    static func makeData(byteCount: Int) -> (data: Data, pointer: UnsafeMutableRawPointer)? {
        guard byteCount > 0 else { return nil }
        let template = (NSTemporaryDirectory() as NSString).appendingPathComponent("cxo-wm-mmap-XXXXXX")
        var pathBytes = Array(template.utf8CString)
        let fd = pathBytes.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return mkstemp(base)
        }
        guard fd >= 0 else { return nil }
        unlink(String(cString: pathBytes))

        var reservation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                   fst_offset: 0, fst_length: off_t(byteCount), fst_bytesalloc: 0)
        guard fcntl(fd, F_PREALLOCATE, &reservation) == 0,
              ftruncate(fd, off_t(byteCount)) == 0 else {
            close(fd)
            return nil
        }

        let mapped = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        close(fd)
        guard mapped != MAP_FAILED, let ptr = mapped else { return nil }

        let data = Data(bytesNoCopy: ptr, count: byteCount, deallocator: .custom { rawPtr, size in
            munmap(rawPtr, size)
        })
        return (data, ptr)
    }
}

// MARK: - 轻量 Core Image 桥接（供毛玻璃背景模糊使用）

enum WatermarkCI {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func cgImage(_ image: CIImage, p3: Bool, tenBit: Bool) -> CGImage? {
        let ext = image.extent.integral
        guard ext.width > 0, ext.height > 0 else { return nil }
        let cs = CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let fmt: CIFormat = tenBit ? .RGBA16 : .RGBA8
        return context.createCGImage(image, from: ext, format: fmt, colorSpace: cs)
    }
}

// MARK: - CXO 水印管线统一入口

enum Watermarker {
    /// 直接对 CGImage 渲染水印（预览、缩略图、导出共用）
    static func apply(_ src: CGImage, wm: Watermark, info: WatermarkInfo, p3: Bool = false, tenBit: Bool = false) -> CGImage? {
        FilmArtRender.withProfile(p3: p3, tenBit: tenBit) {
            let out = FilmArt.watermarked(src, wm: wm, info: info)
            return FilmArtRender.didFailAllocation ? nil : out
        }
    }

    /// 对 CXO PixelBuffer 渲染水印，保持 sRGB 及 8-bit/16-bit 位深一致
    static func apply(_ src: PixelBuffer, wm: Watermark, info: WatermarkInfo) -> PixelBuffer {
        guard let cg = src.cgImage(),
              let outCG = apply(cg, wm: wm, info: info, p3: false, tenBit: src.is16) else {
            return src
        }
        return pixelBuffer(from: outCG, is16: src.is16) ?? src
    }

    #if canImport(UIKit)
    /// 对 UIImage 渲染水印（用于画布实时预览与样式缩略图）
    static func apply(_ src: UIImage, wm: Watermark, info: WatermarkInfo) -> UIImage {
        guard let cg = src.cgImage,
              let outCG = apply(cg, wm: wm, info: info, p3: false, tenBit: false) else {
            return src
        }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }
    #endif

    /// 将水印渲染出的 CGImage 转为 CXO PixelBuffer（保持 8-bit / 16-bit 及文件映射内存安全）
    private static func pixelBuffer(from image: CGImage, is16: Bool) -> PixelBuffer? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bpp = is16 ? 8 : 4
        let (pxCount, ov1) = w.multipliedReportingOverflow(by: h)
        guard !ov1 else { return nil }
        let (byteCount, ov2) = pxCount.multipliedReportingOverflow(by: bpp)
        guard !ov2, var data = PixelBuffer.fileBackedBitmap(count: byteCount) else { return nil }
        let bitmapInfo: UInt32 = is16
            ? (CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let ok: Bool = data.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(
                data: p.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: is16 ? 16 : 8,
                bytesPerRow: w * bpp,
                space: cs,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? PixelBuffer(width: w, height: h, data: data, is16: is16) : nil
    }
}
