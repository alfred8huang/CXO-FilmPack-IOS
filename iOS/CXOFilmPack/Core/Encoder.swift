import Foundation
import ImageIO
import UniformTypeIdentifiers
import Photos
import CoreText
import UIKit

enum Encoder {
    static func encode(_ buffer: PixelBuffer, format: OutputFormat, quality: Int, properties: [String: Any], stripGPS: Bool = false) throws -> Data {
        guard let image = buffer.cgImage() else { throw AppError.message("无法生成图片") }
        let type = (format == .jpeg ? UTType.jpeg : UTType.tiff).identifier
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw AppError.message("无法创建输出文件")
        }
        var props = metadata(from: properties, stripGPS: stripGPS)
        if format == .jpeg { props[kCGImageDestinationLossyCompressionQuality as String] = Double(quality) / 100.0 }
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw AppError.message("编码失败") }
        return data as Data
    }

    /// Streams encoded image directly to `url` via `CGImageDestinationCreateWithURL` without buffering
    /// the entire output file in RAM (crucial for 48–61MP JPEG/TIFF exports on 8 GB iPads).
    /// Removes any partial/corrupt output file on error.
    static func encode(_ buffer: PixelBuffer, to url: URL, format: OutputFormat, quality: Int, properties: [String: Any], stripGPS: Bool = false) throws {
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: url)
            }
        }
        try autoreleasepool {
            guard let image = buffer.cgImage() else { throw AppError.message("无法生成图片") }
            let type = (format == .jpeg ? UTType.jpeg : UTType.tiff).identifier
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
                throw AppError.message("无法创建输出文件，请检查存储空间")
            }
            var props = metadata(from: properties, stripGPS: stripGPS)
            if format == .jpeg { props[kCGImageDestinationLossyCompressionQuality as String] = Double(quality) / 100.0 }
            CGImageDestinationAddImage(destination, image, props as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw AppError.message("编码失败，请检查可用存储空间")
            }
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw AppError.message("输出文件为空，请检查存储空间")
        }
        guard let size = encodedSize(url), size.width == buffer.width, size.height == buffer.height else {
            throw AppError.message("编码后尺寸与渲染结果不符，已停止导出")
        }
        succeeded = true
    }

    static func encodedSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int else { return nil }
        return (w, h)
    }

    /// Keeps EXIF/GPS/TIFF capture metadata; pixels are already upright, so orientation is reset.
    private static func metadata(from source: [String: Any], stripGPS: Bool = false) -> [String: Any] {
        var out: [String: Any] = [kCGImagePropertyOrientation as String: 1]
        if var exif = source[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension as String)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension as String)
            out[kCGImagePropertyExifDictionary as String] = exif
        }
        if var tiff = source[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation as String)
            out[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if !stripGPS, let gps = source[kCGImagePropertyGPSDictionary as String] { out[kCGImagePropertyGPSDictionary as String] = gps }
        return out
    }

    static func saveToPhotos(_ urls: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AppError.message("没有相册写入权限") }
        try await PHPhotoLibrary.shared().performChanges {
            for url in urls {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
            }
        }
    }

    /// Single photo inside a film-strip frame (135 with sprocket holes, or a 120 rebate). Like real film, the strip
    /// runs horizontally (sprockets top and bottom) and a portrait photo is turned 90 degrees clockwise into it;
    /// only an explicit "竖排" keeps the strip vertical.
    static func framed(_ src: PixelBuffer, is120: Bool, category: String, title: String, params: String = "", frame: Int,
                       orientation: StripOrientation = .auto) -> PixelBuffer {
        guard let image = src.cgImage() else { return src }
        let w = Double(src.width), h = Double(src.height)
        let portrait = w < h
        let landscape = orientation != .vertical   // strip runs horizontally; portrait photos are rotated into it
        let spec = FilmStripArt.Spec(is120: is120, slotW: max(w, h), slotH: min(w, h))
        let pad = (spec.slotW * 0.08).rounded()
        let lw = spec.stripWidth(frames: 1) + 2 * pad, lh = spec.stripH + 2 * pad
        let fw = Int((landscape ? lw : lh).rounded()), fh = Int((landscape ? lh : lw).rounded())
        guard let pixels = FilmArtRender.withProfile(p3: false, tenBit: false, {
            FilmStripArt.render(width: fw, height: fh, { ctx in
                ctx.setFillColor(FilmStripArt.paper)
                ctx.fill(CGRect(x: 0, y: 0, width: Double(fw), height: Double(fh)))
                if !landscape { ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: lw)) }
                FilmStripArt.drawStrip(ctx, spec: spec, x: pad, y: pad, process: .init(category: category), rowIndex: 0, centeredHoles: true,
                                    frames: [.init(image: image, name: title, params: params, number: frame, rotate: portrait)])
            })
        }) else { return src }
        return PixelBuffer(width: fw, height: fh, data: pixels, is16: false)
    }

    /// Lays the frames out as film strips (`columns` per strip) on paper, like a contact sheet. Portrait photos
    /// are turned sideways into the landscape window, as on a real contact sheet.
    static func contactSheet(_ frames: [(buffer: PixelBuffer, name: String, category: String, params: String, vertical: Bool, crop: SheetCrop)], is135: Bool,
                             columns: Int, cellEdge: Double, vertical: Bool = false) -> PixelBuffer? {
        guard !frames.isEmpty else { return nil }
        let cols = max(1, min(columns, frames.count))
        let rows = (frames.count + cols - 1) / cols
        let spec = FilmStripArt.Spec(is120: !is135, slotW: cellEdge, slotH: is135 ? (cellEdge / 1.5).rounded() : cellEdge)
        let margin = (cellEdge * 0.12).rounded(), rowGap = (cellEdge * 0.12).rounded()
        let sheetW = spec.stripWidth(frames: cols) + 2 * margin
        let sheetH = Double(rows) * spec.stripH + Double(rows - 1) * rowGap + 2 * margin
        let sw = Int(sheetW.rounded()), sh = Int(sheetH.rounded())
        let fw = vertical ? sh : sw, fh = vertical ? sw : sh        // vertical: the whole sheet is turned a quarter
        guard let pixels = FilmArtRender.withProfile(p3: false, tenBit: false, {
            FilmStripArt.render(width: fw, height: fh, { ctx in
                ctx.setFillColor(FilmStripArt.paper)
                ctx.fill(CGRect(x: 0, y: 0, width: Double(fw), height: Double(fh)))
                if vertical { ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: Double(sw))) }
                for r in 0..<rows {
                    let first = r * cols
                    let row = frames[first..<min(first + cols, frames.count)]
                    let items = row.enumerated().compactMap { (k, f) -> FilmStripArt.Frame? in
                        guard let image = f.buffer.cgImage() else { return nil }
                        // Landscape window. A portrait photo is turned a quarter to fit whole, unless it is set to stay upright
                        // (vertical), in which case it is centre-cropped into the window.
                        return .init(image: image, name: f.name, params: f.params, number: first + k + 1,
                                     rotate: f.buffer.height > f.buffer.width && !f.vertical, crop: f.crop)
                    }
                    FilmStripArt.drawStrip(ctx, spec: spec, x: margin, y: margin + Double(r) * (spec.stripH + rowGap),
                                        process: .init(category: row.first?.category ?? ""), rowIndex: r, centeredHoles: false, frames: items)
                }
            })
        }) else { return nil }
        return PixelBuffer(width: fw, height: fh, data: pixels, is16: false)
    }

    /// Applies the photo's watermark / framing via the unified `Watermarker` engine.
    static func watermarked(_ src: PixelBuffer, wm: Watermark?, info: WatermarkInfo) -> PixelBuffer {
        guard let wm else { return src }
        return Watermarker.apply(src, wm: wm, info: info)
    }
}

extension PixelBuffer {
    /// 8-bit sRGB copy of a CGImage.
    static func from(cgImage image: CGImage) -> PixelBuffer? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard var data = PixelBuffer.fileBackedBitmap(count: w * h * 4) else { return nil }
        let ok: Bool = data.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? PixelBuffer(width: w, height: h, data: data, is16: false) : nil
    }
}
