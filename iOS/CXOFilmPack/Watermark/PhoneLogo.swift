#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import CoreGraphics
import CoreText

// 手机品牌标：小米复用官方徕卡红标 PNG，苹果用 SF Symbol，华为/三星用克制的宽字距品牌字标。

enum PhoneLogo {
    enum Kind: CaseIterable {
        case xiaomi, apple, huawei, samsung
    }

    static func kind(make: String) -> Kind? {
        let m = make.lowercased()
        let table: [(String, Kind)] = [
            ("xiaomi", .xiaomi),
            ("apple", .apple),
            ("huawei", .huawei),
            ("samsung", .samsung),
        ]
        return table.first { m.contains($0.0) }?.1
    }

    static func form(_ k: Kind) -> LogoForm {
        switch k {
        case .xiaomi, .apple: return .emblem
        case .huawei, .samsung: return .wordmark
        }
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    /// 品牌字标排版参数（独立于正文 tracking / faux，避免被用户文字滑块破坏字标比例）
    private struct WordmarkSpec {
        let text: String
        let fontName: String
        let sizeRatio: Double
        let kernRatio: Double
        let brandColor: CGColor
    }

    private static func wordmarkSpec(_ k: Kind) -> WordmarkSpec? {
        switch k {
        case .huawei:
            return WordmarkSpec(
                text: "HUAWEI",
                fontName: "AvenirNext-Medium",
                sizeRatio: 0.56,
                kernRatio: 0.26,
                brandColor: rgb(0.78, 0.0, 0.06)
            )
        case .samsung:
            return WordmarkSpec(
                text: "SAMSUNG",
                fontName: "AvenirNext-DemiBold",
                sizeRatio: 0.52,
                kernRatio: 0.22,
                brandColor: rgb(0.08, 0.16, 0.63)
            )
        case .xiaomi, .apple:
            return nil
        }
    }

    private static func appleImage(h: Double, color: CGColor) -> CGImage? {
        #if canImport(UIKit)
        let cfg = UIImage.SymbolConfiguration(pointSize: CGFloat(h * 0.88), weight: .regular)
        guard let img = UIImage(systemName: "applelogo", withConfiguration: cfg)?
            .withTintColor(UIColor(cgColor: color), renderingMode: .alwaysOriginal) else { return nil }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: img.size, format: fmt).image { _ in img.draw(at: .zero) }.cgImage
        #else
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(h * 0.88), weight: .regular)
        guard let base = NSImage(systemSymbolName: "applelogo", accessibilityDescription: nil)?.withSymbolConfiguration(cfg),
              let cg = base.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = Int(ceil(base.size.width)), hh = Int(ceil(base.size.height))
        guard w > 0, hh > 0,
              let ctx = CGContext(data: nil, width: w, height: hh, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let r = CGRect(x: 0, y: 0, width: w, height: hh)
        ctx.clip(to: r, mask: cg)
        ctx.setFillColor(color)
        ctx.fill(r)
        return ctx.makeImage()
        #endif
    }

    /// 品牌字标测量（不受正文 tracking 影响，且去除尾随 kern 空白）
    static func measureWordmark(_ text: String, fontName: String, size: Double, kern: Double) -> Double {
        let font = ctFont(fontName, size)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        let line = CTLineCreateWithAttributedString(trackedAttributedString(text, attributes: attrs, kern: kern))
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    /// 品牌字标绘制：垂直居中在 cy，x 按 anchor 对齐（0 左、0.5 中、1 右），返回宽度
    @discardableResult
    static func drawWordmark(_ ctx: CGContext, _ text: String, fontName: String, size: Double, kern: Double,
                             color: CGColor, x: Double, cy: Double, anchor: Double) -> Double {
        let font = ctFont(fontName, size)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(trackedAttributedString(text, attributes: attrs, kern: kern))
        let w = CTLineGetTypographicBounds(line, nil, nil, nil)
        let capH = Double(CTFontGetCapHeight(font))
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x - w * anchor, y: cy + capH / 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return w
    }

    /// 标的宽度（高度是 h）
    static func width(_ k: Kind, h: Double) -> Double {
        switch k {
        case .xiaomi:
            return LogoLibrary.camera("cam:leica")?.width(h: h) ?? h
        case .apple:
            return appleImage(h: h, color: CGColor(gray: 0, alpha: 1)).map { Double($0.width) } ?? h * 0.85
        case .huawei, .samsung:
            guard let s = wordmarkSpec(k) else { return h }
            let sz = h * s.sizeRatio
            return measureWordmark(s.text, fontName: s.fontName, size: sz, kern: sz * s.kernRatio)
        }
    }

    /// 画在自上而下的 context 里：垂直居中在 cy，高 h；x 按 anchor 对齐（0 左、0.5 中、1 右）。返回宽度。
    /// 严格遵守 tone 与 onDark：深色背景切纯白，浅色背景切纯黑/品牌色。
    @discardableResult
    static func draw(_ ctx: CGContext, _ k: Kind, x: Double, cy: Double, h: Double,
                     onDark: Bool, tone: LogoTone = LogoSource.tone, anchor: Double = 0) -> Double {
        switch k {
        case .xiaomi:
            // 小米联名红标统一复用 BrandLogos/徕卡/Leica-*.png
            if let leica = LogoLibrary.camera("cam:leica") {
                return leica.draw(ctx, x: x, cy: cy, h: h, onDark: onDark, tone: tone, anchor: anchor)
            }
            return h
        case .apple:
            let color: CGColor
            switch tone {
            case .white: color = CGColor(gray: 1, alpha: 1)
            case .black: color = CGColor(gray: 0.06, alpha: 1)
            case .auto, .original: color = CGColor(gray: onDark ? 0.96 : 0.10, alpha: 1)
            }
            if let img = appleImage(h: h, color: color) {
                let w = Double(img.width), hh = Double(img.height)
                PhoneMark.drawUpright(ctx, img, CGRect(x: x - w * anchor, y: cy - hh / 2, width: w, height: hh))
                return w
            }
            return h * 0.85
        case .huawei, .samsung:
            guard let s = wordmarkSpec(k) else { return h }
            let color: CGColor
            switch tone {
            case .white:
                color = CGColor(gray: 1, alpha: 1)
            case .black:
                color = CGColor(gray: 0.06, alpha: 1)
            case .auto:
                color = CGColor(gray: onDark ? 0.96 : 0.10, alpha: 1)
            case .original:
                color = onDark ? CGColor(gray: 0.96, alpha: 1) : s.brandColor
            }
            let sz = h * s.sizeRatio
            return drawWordmark(ctx, s.text, fontName: s.fontName, size: sz, kern: sz * s.kernRatio,
                                color: color, x: x, cy: cy, anchor: anchor)
        }
    }
}
