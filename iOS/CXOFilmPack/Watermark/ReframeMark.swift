#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import CoreGraphics
import CoreText
import CoreImage
import simd

// 相框与叠字精修内核（仅保留 3 款精品）：
// 1. frame        — 非对称画廊框（上/左/右等宽，底部 2.0× 重心留白；galleryAttributedString 衬线+宋体混排 + 极细机械 EXIF + 可选色卡）
// 2. frameOverlay — 画面叠字（废除粗描边，改用 0→18% 轻柔带状暗渐变；支持杂志风衬线/宋体 & 机械风 Oxanium/LG1056）
// 3. frameHassel  — 哈苏 Phocus 经典画框（官方矢量 HASSELBLAD 宽字距字标；黑框配经典暖铜 #9F795A）

enum FrameBackground: String, CaseIterable, Identifiable, Codable {
    case white = "白底"
    case warmPaper = "暖棉纸"
    case black = "黑底"
    case color = "取色"
    case blur = "模糊"           // 浅毛玻璃（向后兼容旧存档 "模糊"）
    case darkBlur = "暗毛玻璃"
    var id: String { rawValue }
    var isBlur: Bool { self == .blur || self == .darkBlur }
    var displayName: String {
        switch self {
        case .white: return "纯白"
        case .warmPaper: return "暖棉纸"
        case .black: return "炭黑"
        case .color: return "取色"
        case .blur: return "浅毛玻璃"
        case .darkBlur: return "暗毛玻璃"
        }
    }
}

enum FrameBlur: String, CaseIterable, Identifiable, Codable {
    case light = "轻", medium = "中", heavy = "重"
    var id: String { rawValue }
    /// 模糊半径，按画布长边的比例
    var sigma: Double {
        switch self { case .light: return 0.012; case .medium: return 0.025; case .heavy: return 0.045 }
    }
}

enum FrameRatio: String, CaseIterable, Identifiable, Codable {
    case original = "原比例", r11 = "1:1", r45 = "4:5", r1114 = "11:14", a4 = "A4"
    case r34 = "3:4", r23 = "2:3", r916 = "9:16"
    case r54 = "5:4", r43 = "4:3", r32 = "3:2", r169 = "16:9"
    var id: String { rawValue }
    /// 宽 / 高；nil = 按内容自然大小
    var value: Double? {
        switch self {
        case .original: return nil
        case .r11: return 1
        case .r45: return 4.0 / 5
        case .r1114: return 11.0 / 14.0
        case .a4: return 210.0 / 297.0
        case .r34: return 3.0 / 4
        case .r23: return 2.0 / 3
        case .r916: return 9.0 / 16
        case .r54: return 5.0 / 4
        case .r43: return 4.0 / 3
        case .r32: return 3.0 / 2
        case .r169: return 16.0 / 9
        }
    }
}

/// 存在水印设置里的颜色
struct RGBColor: Codable, Hashable {
    var r: Double, g: Double, b: Double
    var simd: SIMD3<Double> { SIMD3(r, g, b) }
    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(_ v: SIMD3<Double>) { r = v.x; g = v.y; b = v.z }
}

/// 叠字的上下位置（左右由 OverlayAlign 管）
enum OverlayV: String, CaseIterable, Identifiable, Codable {
    case top = "上", middle = "中", bottom = "下"
    var id: String { rawValue }
}

enum OverlayAlign: String, CaseIterable, Identifiable, Codable {
    case left = "左下", center = "居中", right = "右下", spread = "两端", corners = "四角"
    var id: String { rawValue }
}

// MARK: - 标志：AH 字母组合（保留给画廊框可选副标使用）

enum AHMark {
    private static let rects: [(Double, Double, Double, Double)] = [
        (0, 0, 127, 1159),
        (0, 0, 431, 118),
        (305, 0, 431, 1159),
        (127, 519, 851, 641),
        (851, 0, 978, 1159),
    ]
    private static let unitW = 978.0, unitH = 1159.0

    static func height(_ size: Double) -> Double { size * 0.95 }
    static func width(_ size: Double) -> Double { height(size) * unitW / unitH }
    static func font(_ size: Double) -> CTFont { ctFont("AvenirNextCondensed-Heavy", size) }

    @discardableResult
    static func draw(_ ctx: CGContext, x: Double, baseline: Double, size: Double, ink: CGColor, anchor: Double = 0) -> Double {
        let h = height(size), w = width(size), k = h / unitH
        let x0 = x - w * anchor, y0 = baseline - h
        ctx.saveGState()
        ctx.setFillColor(ink)
        for r in rects {
            ctx.fill(CGRect(x: x0 + r.0 * k, y: y0 + r.1 * k, width: (r.2 - r.0) * k, height: (r.3 - r.1) * k))
        }
        ctx.restoreGState()
        return w
    }
}

// MARK: - 文案整理（带无 EXIF 优雅兜底）

private struct FrameText {
    var model = "", lens = "", extras = ""
    var place = "", gps = "", alt = "", date = "", tail = ""
    var flying = false
    var fl = "", ap = "", sh = "", iso = "", isoNum = ""
    let imprint: PhotoImprint
    var extraLayout: Layout?
    var paramsOverride = ""
    var params: String {
        if !paramsOverride.isEmpty { return paramsOverride }
        return [fl, ap, sh, iso].filter { !$0.isEmpty }.joined(separator: "  ")
    }

    init(_ info: WatermarkInfo, _ wm: Watermark) {
        imprint = PhotoImprint(wm, info)
        let c = wm.content
        let f = info.fields(c)
        if !wm.textModel.isEmpty {
            model = wm.textModel
        } else if c.camera {
            model = !f.camera.isEmpty ? f.camera : ((!info.film.isEmpty && info.film != "FILM") ? info.film : "CXO FilmPack")
        }
        lens = c.lens && !wm.textLens.isEmpty ? wm.textLens : f.lens
        if c.params { paramsOverride = wm.textParams }
        place = f.place
        gps = c.gps ? info.gpsDMS : ""
        alt = f.alt
        date = f.date
        let filmSub = (c.film && f.film != model) ? f.film : ""
        tail = [filmSub, f.custom].filter { !$0.isEmpty }.joined(separator: "  ")
        flying = info.speedKmh > 150
        extras = [place, date, gps, alt, tail].filter { !$0.isEmpty }.joined(separator: "  ")
        guard c.params else { return }
        fl = info.focal
        if !info.aperture.isEmpty {
            var a = info.aperture.replacingOccurrences(of: "f/", with: "")
            if !a.contains("."), let v = Double(a), v < 10 { a += ".0" }
            ap = "f/" + a
        }
        if !info.shutter.isEmpty { sh = info.shutter.hasSuffix("s") ? info.shutter : info.shutter + "s" }
        isoNum = info.isoText.replacingOccurrences(of: "ISO", with: "").trimmingCharacters(in: .whitespaces)
        iso = isoNum.isEmpty ? "" : "ISO " + isoNum
    }
}

/// 底色、卡片色、字色、色卡
private struct ReframeLook {
    var bg = SIMD3<Double>(repeating: 1), card = SIMD3<Double>(repeating: 1), swatches: [SIMD3<Double>] = []

    init(_ wm: Watermark, _ src: CGImage) {
        let colors = (wm.framePalette || wm.frameBG == .color) ? Palette.extract(src, count: 5) : []
        swatches = wm.framePalette ? colors : []
        switch wm.frameBG {
        case .white:
            bg = SIMD3(repeating: 1)
            card = SIMD3(repeating: 1)
        case .warmPaper:
            // #F6F2EA 暖棉纸
            let warm = SIMD3(246.0 / 255.0, 242.0 / 255.0, 234.0 / 255.0)
            bg = warm
            card = warm
        case .black:
            // 哈苏黑框采用 Phocus 官方 #1D1D1D 深炭底，其余采用 #141415 炭黑
            if wm.style == .frameHassel {
                let blackVal = 29.0 / 255.0
                bg = SIMD3(repeating: blackVal)
                card = SIMD3(repeating: blackVal)
            } else {
                let charcoal = SIMD3(20.0 / 255.0, 20.0 / 255.0, 21.0 / 255.0)
                bg = charcoal
                card = charcoal
            }
        case .blur:
            bg = SIMD3(repeating: 0.92)
            card = SIMD3(repeating: 1)
        case .darkBlur:
            bg = SIMD3(repeating: 0.08)
            card = SIMD3(repeating: 0.08)
        case .color:
            let c = colors.first.map { $0 + (SIMD3<Double>(repeating: 1) - $0) * 0.3 } ?? SIMD3(repeating: 1)
            bg = c; card = c
        }
        if let c = wm.colorBG?.simd {
            card = c
            if !wm.frameBG.isBlur { bg = c }
        }
        pri = wm.colorPri?.cg; sec = wm.colorSec?.cg; logo = wm.colorLogo?.cg
    }

    var pri: CGColor?, sec: CGColor?, logo: CGColor?

    func inks(on c: SIMD3<Double>) -> (ink: CGColor, soft: CGColor, faint: CGColor) {
        var r = ReframeLook.autoInks(on: c)
        if let pri { r.ink = pri }
        if let sec { r.soft = sec; r.faint = sec.copy(alpha: 0.72) ?? sec }
        return r
    }

    /// 视觉权重：主行墨黑/暖白、副行 55% 灰度
    static func autoInks(on c: SIMD3<Double>) -> (ink: CGColor, soft: CGColor, faint: CGColor) {
        if Palette.luminance(c) > 0.55 {
            return (CGColor(srgbRed: 0.102, green: 0.102, blue: 0.102, alpha: 1.0),
                    CGColor(gray: 0.45, alpha: 1.0),
                    CGColor(gray: 0.55, alpha: 1.0))
        }
        return (CGColor(srgbRed: 0.961, green: 0.961, blue: 0.961, alpha: 1.0),
                CGColor(gray: 0.72, alpha: 1.0),
                CGColor(gray: 0.56, alpha: 1.0))
    }
    static func cg(_ c: SIMD3<Double>) -> CGColor { CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: 1) }
}

private struct Layout {
    var size: CGSize
    var floating: Bool
    var draw: (CGContext) -> Void
}

// MARK: - 入口

enum FrameMark {
    /// 排版基准尺度：横图 / 方图保持几何平均 √(w·h)；竖图向宽度柔和收敛
    static func baseScale(w: Double, h: Double) -> Double {
        let geo = min((w * h).squareRoot(), min(w, h) * 1.4)
        guard w < h else { return geo }
        return w * 0.55 + geo * 0.45
    }

    static func render(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        var t = FrameText(info, wm)
        let look = ReframeLook(wm, src)
        let logo = LogoLibrary.resolve(wm.content, make: info.makeText, model: info.camera, style: wm.style)
        if wm.extraOn && wm.style != .frameOverlay {
            t.extraLayout = extraOverlay(src, wm, info, look)
        }
        let layout: Layout
        switch wm.style {
        case .frameOverlay:
            layout = overlay(src, t, wm, look)
        case .frameBrand:
            layout = brandFrame(src, t, wm, look, info)
        case .frameHassel:
            let lg: LogoSource? = wm.frameLogo
                ? ((wm.content.logoID == "auto" || wm.content.logoID.isEmpty) ? LogoLibrary.camera("cam:hasselblad") : logo)
                : nil
            layout = hassel(src, t, wm, look, lg)
        default:
            layout = gallery(src, t, wm, look, logo)
        }
        return finish(layout, wm, look, src)
    }

    @discardableResult
    fileprivate static func mark(_ ctx: CGContext, x: Double, baseline: Double, size: Double, ink: CGColor, anchor: Double = 0, pick: Bool = true, maxWidth: Double? = nil) -> Double {
        if pick, let lg = LogoSource.picked {
            return lg.draw(ctx, x: x, cy: baseline - size * 0.475, h: size * 1.1, onDark: lightness(ink) > 0.5, anchor: anchor, maxWidth: maxWidth)
        }
        var c = ink
        switch LogoSource.tone {
        case .white: c = CGColor(gray: 1, alpha: 1)
        case .black: c = CGColor(gray: 0.06, alpha: 1)
        default: break
        }
        return AHMark.draw(ctx, x: x, baseline: baseline, size: size, ink: c, anchor: anchor)
    }

    fileprivate static func markWidth(_ size: Double, maxWidth: Double? = nil) -> Double {
        if let lg = LogoSource.picked {
            let w = lg.width(h: size * 1.1)
            if let maxWidth, maxWidth > 0 { return min(w, maxWidth) }
            return w
        }
        return AHMark.width(size)
    }

    private static func lightness(_ c: CGColor) -> Double {
        guard let comps = c.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components, comps.count >= 3 else {
            return Double(c.components?.first ?? 0)
        }
        return Double(0.299 * comps[0] + 0.587 * comps[1] + 0.114 * comps[2])
    }

    /// 富文本居中/对齐绘制（支持 galleryAttributedString 自动中西文混排 + 宋体基线对齐），超宽自动等比缩字
    @discardableResult
    private static func drawGalleryLine(
        _ ctx: CGContext,
        _ text: String,
        x: Double,
        baseline: Double,
        size: Double,
        bold: Bool = false,
        italic: Bool = false,
        color: CGColor,
        anchor: Double = 0.5,
        extraTrackingEm: Double = 0,
        maxW: Double = .infinity
    ) -> Double {
        guard !text.isEmpty else { return 0 }
        let modelFam = TextWeights.current.family(.model)
        if !modelFam.isEmpty && modelFam != "auto" {
            let f = PhoneMark.fitFont(text, { wModelSerif($0, bold: bold, italic: italic) }, size, maxW)
            drawLabel(ctx, text, x: x, baseline: baseline, font: f, color: color, anchor: anchor)
            return measure(text, f)
        }
        let effTrack = extraTrackingEm + TextWeights.current.tracking
        let attr0 = CustomFonts.galleryAttributedString(text, size: size, bold: bold, italic: italic, color: color, extraTrackingEm: effTrack)
        let line0 = CTLineCreateWithAttributedString(attr0)
        let w0 = CTLineGetTypographicBounds(line0, nil, nil, nil)
        let scale = (maxW.isFinite && w0 > maxW) ? maxW / w0 : 1.0
        let attr = scale < 1
            ? CustomFonts.galleryAttributedString(text, size: size * scale, bold: bold, italic: italic, color: color, extraTrackingEm: effTrack)
            : attr0
        let line = scale < 1 ? CTLineCreateWithAttributedString(attr) : line0
        let w = scale < 1 ? CTLineGetTypographicBounds(line, nil, nil, nil) : w0
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x - w * anchor, y: baseline)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return w
    }

    /// 照片上再叠一组字
    private static func extraOverlay(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo, _ look: ReframeLook) -> Layout {
        var w2 = wm
        w2.style = .frameOverlay
        w2.content = wm.extraContent
        w2.content.customText = wm.content.customText
        w2.overlayAlign = wm.extraAlign
        w2.overlayVertical = wm.extraVertical
        w2.overlayV = wm.extraV
        w2.frameLogo = false
        w2.textModel = ""; w2.textParams = ""; w2.textLens = ""
        var l2 = look
        l2.pri = nil; l2.sec = nil
        return overlay(src, FrameText(info, w2), w2, l2)
    }

    /// 照片：可选阴影 + 圆角 + 细描边
    private static func photo(_ ctx: CGContext, _ src: CGImage, _ r: CGRect, _ wm: Watermark, text: FrameText, onDark: Bool) {
        let long = Double(max(r.width, r.height)), short = Double(min(r.width, r.height))
        let rad = CGFloat(short * 0.08 * wm.radius / 100)
        let path = CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil)
        if wm.frameShadow {
            ctx.saveGState()
            shadow(ctx, wm, long: long, onDark: onDark)
            ctx.addPath(path); ctx.setFillColor(CGColor(gray: 0.5, alpha: 1)); ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.saveGState()
        if rad > 0 { ctx.addPath(path); ctx.clip() }
        if let extra = text.extraLayout {
            ctx.translateBy(x: r.minX, y: r.minY)
            extra.draw(ctx)
        } else {
            PhoneMark.drawUpright(ctx, src, r)
            text.imprint.draw(ctx, in: r)
        }
        ctx.restoreGState()
        if wm.frameStroke {
            let lw = max(1, long * 0.0014)
            ctx.setStrokeColor(wm.colorBorder?.cg ?? (onDark ? CGColor(gray: 1, alpha: 0.22) : CGColor(gray: 0.08, alpha: 0.16)))
            ctx.setLineWidth(CGFloat(lw))
            let o = r.insetBy(dx: CGFloat(-lw / 2), dy: CGFloat(-lw / 2))
            ctx.addPath(CGPath(roundedRect: o, cornerWidth: rad + CGFloat(lw / 2), cornerHeight: rad + CGFloat(lw / 2), transform: nil))
            ctx.strokePath()
        }
    }

    private static func shadow(_ ctx: CGContext, _ wm: Watermark, long: Double, onDark: Bool) {
        if wm.shadowBottom {
            ctx.setShadow(offset: CGSize(width: 0, height: -long * 0.018), blur: CGFloat(long * 0.022),
                          color: CGColor(gray: 0, alpha: onDark ? 0.65 : 0.30))
        } else {
            ctx.setShadow(offset: CGSize(width: 0, height: -long * 0.006), blur: CGFloat(long * 0.028),
                          color: CGColor(gray: 0, alpha: onDark ? 0.55 : 0.22))
        }
    }

    // MARK: 1. 非对称画廊框（上/左/右等宽 m，底部 2.0× 重心留白；西文衬线 + 中文宋体混排 + 极细机械 EXIF）

    private static func gallery(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook, _ logo: LogoSource?) -> Layout {
        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let m = (short * 0.068).rounded()
        let botZone = (m * 2.0).rounded()    // 严格 1.9×–2.1× 视觉重心底部留白
        let (ink, _, faint) = look.inks(on: look.bg)
        let onDark = Palette.luminance(look.bg) <= 0.55

        let titleSize = short * 0.030 * wm.textScale
        let exifSize = short * 0.020 * wm.textScale     // 短边 1.9%–2.1% 极细小号等宽 EXIF
        let subSize = short * 0.0175 * wm.textScale
        let exifColor = look.sec ?? CGColor(gray: onDark ? 0.66 : 0.55, alpha: 1) // 灰度 55%

        let titleText = !t.place.isEmpty ? t.place : (!t.model.isEmpty ? t.model : "")
        let exifLine = [t.params, (t.place.isEmpty ? "" : t.model)].filter { !$0.isEmpty }.joined(separator: "  ")
        let line3 = [t.lens, t.date, t.gps, t.alt, t.tail].filter { !$0.isEmpty }.joined(separator: "  ")
        let hasLogo = wm.frameLogo && logo != nil
        let logoH = hasLogo ? (logo!.form == .wordmark ? titleSize * 1.1 : titleSize * 1.35) : 0
        let dot = short * 0.016, dotGap = short * 0.012
        let cw = w + 2 * m
        let maxW = cw - 2 * m

        let modelFam = TextWeights.current.family(.model)
        let useSerifTitle = ["serif", "songti", "mincho"].contains(modelFam)
        let tf = (titleText.isEmpty || useSerifTitle) ? nil : PhoneMark.fitFont(titleText, { PhoneMark.modelFont($0, .semibold) }, titleSize, maxW)
        let titleCap = titleText.isEmpty ? 0 : Double(CTFontGetCapHeight(tf ?? wModelSerif(titleSize, bold: false)))
        let ef = exifLine.isEmpty ? nil : PhoneMark.fitFont(exifLine, PhoneMark.paramFont, exifSize, maxW)
        let exifCap = ef.map { Double(CTFontGetCapHeight($0)) } ?? 0
        let sf = line3.isEmpty ? nil : PhoneMark.fitFont(line3, { PhoneMark.subFont($0, .regular) }, subSize, maxW)
        let subCap = sf.map { Double(CTFontGetCapHeight($0)) } ?? 0
        let hasSwatches = !look.swatches.isEmpty

        let hasAfterLogo = !titleText.isEmpty || ef != nil || sf != nil || hasSwatches
        let hasAfterTitle = ef != nil || sf != nil || hasSwatches
        let hasAfterExif = sf != nil || hasSwatches
        var contentH = 0.0
        if hasLogo { contentH += logoH + (hasAfterLogo ? titleSize * 0.55 : 0) }
        if !titleText.isEmpty { contentH += titleCap + (hasAfterTitle ? titleSize * 0.55 : 0) }
        if ef != nil { contentH += exifCap + (hasAfterExif ? exifSize * 0.62 : 0) }
        if sf != nil { contentH += subCap + (hasSwatches ? subSize * 0.68 : 0) }
        if hasSwatches { contentH += dot }

        let bottomH = max(botZone, contentH + m * 0.8)
        let ch = m + h + bottomH

        return Layout(size: CGSize(width: cw, height: ch), floating: false) { ctx in
            FrameMark.photo(ctx, src, CGRect(x: m, y: m, width: w, height: h), wm, text: t, onDark: onDark)
            var y = m + h + (bottomH - contentH) / 2
            if hasLogo, let logo {
                logo.draw(ctx, x: cw / 2, cy: y + logoH / 2, h: logoH, onDark: onDark, anchor: 0.5, maxWidth: maxW * 0.58)
                y += logoH + (hasAfterLogo ? titleSize * 0.55 : 0)
            }
            if !titleText.isEmpty {
                if let tf {
                    drawLabel(ctx, titleText, x: cw / 2, baseline: y + titleCap, font: tf, color: ink, anchor: 0.5)
                } else {
                    drawGalleryLine(ctx, titleText, x: cw / 2, baseline: y + titleCap,
                                    size: titleSize, bold: false, color: ink, anchor: 0.5, maxW: maxW)
                }
                y += titleCap + (hasAfterTitle ? titleSize * 0.55 : 0)
            }
            if let ef {
                drawLabel(ctx, exifLine, x: cw / 2, baseline: y + exifCap, font: ef, color: exifColor, anchor: 0.5)
                y += exifCap + (hasAfterExif ? exifSize * 0.62 : 0)
            }
            if let sf {
                drawLabel(ctx, line3, x: cw / 2, baseline: y + subCap, font: sf, color: faint, anchor: 0.5)
                y += subCap + (hasSwatches ? subSize * 0.68 : 0)
            }
            if hasSwatches {
                FrameMark.swatchRow(ctx, look.swatches, cx: cw / 2, y: y, d: dot, gap: dotGap, onDark: onDark)
            }
        }
    }

    // MARK: 2. 画面叠字（渐变 轻柔带状暗渐变；杂志风衬线+宋体 vs 机械风 Oxanium/LG1056）

    private static func overlay(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook) -> Layout {
        let w = Double(src.width), h = Double(src.height), short = min(w, h), long = max(w, h)
        let u = baseScale(w: w, h: h) * 0.024 * wm.textScale
        let m = min(short * 0.08, max(short * (wm.frameInner ? 0.06 : 0.042), long * 0.032))
        let white = look.pri ?? CGColor(gray: 1, alpha: 0.96)
        let soft = look.sec ?? CGColor(gray: 1, alpha: 0.78)
        let model = t.model.isEmpty ? "" : (t.flying ? "✈ " : "") + t.model
        let isMagazine = wm.overlaySerif

        struct Line { var text: String; var size: Double; var isTitle: Bool; var isParams: Bool; var color: CGColor; var brand = false }
        var lines: [Line] = []
        if wm.frameLogo { lines.append(Line(text: "", size: u * 0.95, isTitle: false, isParams: false, color: white, brand: true)) }
        if !t.place.isEmpty {
            lines.append(Line(text: t.place, size: u * (isMagazine ? 1.28 : 1.08), isTitle: true, isParams: false, color: white))
            if !model.isEmpty { lines.append(Line(text: model, size: u * 0.82, isTitle: false, isParams: false, color: soft)) }
        } else if !model.isEmpty {
            lines.append(Line(text: model, size: u * (isMagazine ? 1.20 : 1.05), isTitle: true, isParams: false, color: white))
        }
        if !t.params.isEmpty { lines.append(Line(text: t.params, size: u * (isMagazine ? 0.78 : 0.92), isTitle: false, isParams: true, color: soft)) }
        let last = [t.lens, t.date, t.gps, t.alt, t.tail].filter { !$0.isEmpty }.joined(separator: "  ")
        if !last.isEmpty { lines.append(Line(text: last, size: u * 0.72, isTitle: false, isParams: false, color: soft)) }

        let room = (wm.overlayVertical ? h : w) - 2 * m
        let markMaxW = room * 0.50
        let vpos = wm.overlayV
        let rightEdge = wm.overlayVertical && wm.overlayAlign == .right
        let align = wm.overlayVertical ? OverlayAlign.left : wm.overlayAlign
        if align == .spread { return overlaySpread(src, t, wm, look, model: model, isMagazine: isMagazine) }
        if align == .corners { return overlayCorners(src, t, wm, look, model: model, isMagazine: isMagazine) }

        func fontFor(_ l: Line) -> CTFont {
            if l.isTitle {
                return isMagazine ? wModelSerif(l.size, bold: false) : PhoneMark.modelFont(l.size, .semibold)
            } else if l.isParams {
                return PhoneMark.paramFont(l.size)
            } else {
                return PhoneMark.subFont(l.size, .regular)
            }
        }
        func lineW(_ l: Line) -> Double {
            if l.brand { return FrameMark.markWidth(l.size, maxWidth: markMaxW) }
            if l.isTitle && isMagazine {
                let fam = TextWeights.current.family(.model)
                if !fam.isEmpty && fam != "auto" { return measure(l.text, fontFor(l)) }
                let a = CustomFonts.galleryAttributedString(l.text, size: l.size, bold: false, color: l.color, extraTrackingEm: 0.04 + TextWeights.current.tracking)
                return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(a), nil, nil, nil)
            }
            return measure(l.text, fontFor(l))
        }
        func lineH(_ l: Line) -> Double { l.size * 1.56 }

        let bw0 = lines.map(lineW).max() ?? 0
        let k = bw0 > room ? room / bw0 : 1
        let bw = bw0 * k
        let bh = lines.map(lineH).reduce(0, +) * k

        return Layout(size: CGSize(width: w, height: h), floating: true) { ctx in
            let photoRect = CGRect(x: 0, y: 0, width: w, height: h)
            PhoneMark.drawUpright(ctx, src, photoRect)
            t.imprint.draw(ctx, in: photoRect)
            guard !lines.isEmpty else { return }
            // 废除粗黑文字描边，仅在文字所在边铺一层线性暗渐变
            let band = min((wm.overlayVertical ? w : h) * 0.48, bh + m * 2.1)
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.52)] as CFArray,
                                  locations: [0, 1]) {
                if wm.overlayVertical {
                    if rightEdge { ctx.drawLinearGradient(g, start: CGPoint(x: w - band, y: 0), end: CGPoint(x: w, y: 0), options: []) }
                    else { ctx.drawLinearGradient(g, start: CGPoint(x: band, y: 0), end: CGPoint(x: 0, y: 0), options: []) }
                } else if vpos == .bottom {
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h - band), end: CGPoint(x: 0, y: h), options: [])
                } else if vpos == .top {
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: band), end: CGPoint(x: 0, y: 0), options: [])
                }
            }
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: u * 0.20, color: CGColor(gray: 0, alpha: 0.65))
            if wm.overlayVertical {
                let tx = rightEdge ? w - m - bh : m
                let ty = vpos == .bottom ? h - m : vpos == .middle ? (h + bw) / 2 : m + bw
                ctx.translateBy(x: tx, y: ty)
                ctx.rotate(by: -.pi / 2)
            } else {
                let x0 = align == .left ? m : align == .right ? w - m - bw : (w - bw) / 2
                let y0 = vpos == .bottom ? h - m - bh : vpos == .middle ? (h - bh) / 2 : m
                ctx.translateBy(x: x0, y: y0)
            }
            var y = 0.0
            for l in lines {
                let lh = lineH(l) * k, lw = lineW(l) * k
                let x = align == .left ? 0 : align == .right ? bw - lw : (bw - lw) / 2
                let base = y + lh * 0.74
                if l.brand {
                    FrameMark.mark(ctx, x: x, baseline: base, size: l.size * k, ink: look.logo ?? l.color, maxWidth: markMaxW * k)
                } else if l.isTitle && isMagazine {
                    drawGalleryLine(ctx, l.text, x: x, baseline: base, size: l.size * k, bold: false, color: l.color, anchor: 0, extraTrackingEm: 0.04)
                } else {
                    let sLine = Line(text: l.text, size: l.size * k, isTitle: l.isTitle, isParams: l.isParams, color: l.color)
                    drawLabel(ctx, l.text, x: x, baseline: base, font: fontFor(sLine), color: l.color)
                }
                y += lh
            }
            ctx.restoreGState()
        }
    }

    private static func overlaySpread(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook, model: String, isMagazine: Bool) -> Layout {
        let w = Double(src.width), h = Double(src.height)
        let u = baseScale(w: w, h: h) * 0.022 * wm.textScale
        let pad = u * 1.5
        let white = look.pri ?? CGColor(gray: 1, alpha: 0.96), soft = look.sec ?? CGColor(gray: 1, alpha: 0.78)
        let left2 = [t.lens, t.place, t.gps, t.alt].filter { !$0.isEmpty }.joined(separator: "  ")
        let right2 = [t.date, t.tail].filter { !$0.isEmpty }.joined(separator: "  ")
        let s1 = u * 1.0, s2 = u * 0.72

        return Layout(size: CGSize(width: w, height: h), floating: true) { ctx in
            let photoRect = CGRect(x: 0, y: 0, width: w, height: h)
            PhoneMark.drawUpright(ctx, src, photoRect)
            t.imprint.draw(ctx, in: photoRect)
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.52)] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h - u * 6.5), end: CGPoint(x: 0, y: h), options: [])
            }
            let usableW = max(u * 4, w - 2 * pad)
            let rightMaxW = usableW * 0.44
            let rf1 = PhoneMark.fitFont(t.params, PhoneMark.paramFont, s2 * 1.05, rightMaxW)
            let rf2 = PhoneMark.fitFont(right2, { PhoneMark.subFont($0, .regular) }, s2, rightMaxW)
            let capR1 = Double(CTFontGetCapHeight(rf1))
            let capR2 = Double(CTFontGetCapHeight(rf2))
            let capL1Ref = Double(CTFontGetCapHeight(isMagazine ? wModelSerif(s1 * 1.12, bold: false) : PhoneMark.modelFont(s1, .semibold)))
            let capL2Ref = Double(CTFontGetCapHeight(PhoneMark.subFont(s2, .regular)))
            let lineGap = u * 0.48
            let rightTwo = !t.params.isEmpty && !right2.isEmpty
            let leftTwo = !model.isEmpty && !left2.isEmpty
            let rightH = rightTwo ? (capR1 + lineGap + capR2) : (!t.params.isEmpty ? capR1 : (!right2.isEmpty ? capR2 : 0))
            let leftH = leftTwo ? (capL1Ref + lineGap + capL2Ref) : (!model.isEmpty ? capL1Ref : (!left2.isEmpty ? capL2Ref : 0))
            let blockH = max(rightH, leftH, s1)
            let cy = h - pad - blockH / 2

            let rw = max(measure(t.params, rf1), measure(right2, rf2))
            var rx = w - pad - rw
            if !t.params.isEmpty || !right2.isEmpty {
                if rightTwo {
                    let topR = cy - rightH / 2
                    drawLabel(ctx, t.params, x: rx, baseline: topR + capR1, font: rf1, color: white)
                    drawLabel(ctx, right2, x: rx, baseline: topR + capR1 + lineGap + capR2, font: rf2, color: soft)
                } else {
                    let useRight2 = t.params.isEmpty
                    let capSingle = useRight2 ? capR2 : capR1
                    drawLabel(ctx, useRight2 ? right2 : t.params, x: rx, baseline: cy + capSingle / 2,
                              font: useRight2 ? rf2 : rf1, color: white)
                }
            }
            if wm.frameLogo {
                let g = u * 0.7
                if rw > 0 {
                    let divH = rightTwo ? (rightH * 1.08) : max(rightH * 1.28, s1 * 0.85)
                    ctx.setFillColor(soft)
                    ctx.fill(CGRect(x: rx - g, y: cy - divH / 2, width: 1.0, height: divH))
                    rx -= g * 2
                }
                let spreadLogoMaxW = min((w - 2 * pad) * 0.34, max(u * 3, rx - pad - u * 3))
                let mw = FrameMark.mark(ctx, x: rx, baseline: cy + s1 * 0.475, size: s1, ink: look.logo ?? white, anchor: 1, maxWidth: spreadLogoMaxW)
                rx -= mw
            }
            let leftMax = max(u * 4, rx - pad - u)
            let mfOpt = (model.isEmpty || isMagazine) ? nil : PhoneMark.fitFont(model, { PhoneMark.modelFont($0, .semibold) }, s1, leftMax)
            let lfOpt = left2.isEmpty ? nil : PhoneMark.fitFont(left2, { PhoneMark.subFont($0, .regular) }, s2, leftMax)
            let capL1 = isMagazine ? capL1Ref : (mfOpt.map { Double(CTFontGetCapHeight($0)) } ?? 0)
            let capL2 = lfOpt.map { Double(CTFontGetCapHeight($0)) } ?? 0
            let effLeftH = leftTwo ? (capL1 + lineGap + capL2) : (!model.isEmpty ? capL1 : (!left2.isEmpty ? capL2 : 0))
            var leftTop = cy - effLeftH / 2
            if !model.isEmpty {
                let baseL1 = leftTop + capL1
                if isMagazine {
                    drawGalleryLine(ctx, model, x: pad, baseline: baseL1, size: s1 * 1.12, bold: false, color: white, anchor: 0, maxW: leftMax)
                } else if let mf = mfOpt {
                    drawLabel(ctx, model, x: pad, baseline: baseL1, font: mf, color: white, anchor: 0)
                }
                leftTop = baseL1 + lineGap
            }
            if let lf = lfOpt {
                drawLabel(ctx, left2, x: pad, baseline: leftTop + capL2, font: lf, color: soft, anchor: 0)
            }
        }
    }

    private static func overlayCorners(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook, model: String, isMagazine: Bool) -> Layout {
        let w = Double(src.width), h = Double(src.height), short = min(w, h), long = max(w, h)
        let u = baseScale(w: w, h: h) * 0.021 * wm.textScale
        let mi = wm.frameInner ? (short * 0.035).rounded() + u * 1.1 : min(short * 0.08, max(short * 0.04, long * 0.032))
        let white = look.pri ?? CGColor(gray: 1, alpha: 0.96), soft = look.sec ?? CGColor(gray: 1, alpha: 0.78)
        let params = t.paramsOverride.isEmpty ? [t.fl, t.ap, t.sh, t.iso].filter { !$0.isEmpty } : [t.paramsOverride]
        let topRight = [t.date, t.place, t.gps, t.alt, t.tail].filter { !$0.isEmpty }

        return Layout(size: CGSize(width: w, height: h), floating: true) { ctx in
            let photoRect = CGRect(x: 0, y: 0, width: w, height: h)
            PhoneMark.drawUpright(ctx, src, photoRect)
            t.imprint.draw(ctx, in: photoRect)
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.52)] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h - u * 7.5), end: CGPoint(x: 0, y: h), options: [])
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: u * 4.5), end: CGPoint(x: 0, y: 0), options: [])
            }
            var y = mi + u * 0.78
            for (i, s) in topRight.enumerated() {
                let f = PhoneMark.fitFont(s, { PhoneMark.subFont($0, i == 0 ? .medium : .regular) }, u * (i == 0 ? 0.80 : 0.65), w * 0.58)
                drawLabel(ctx, s, x: w - mi, baseline: y, font: f, color: i == 0 ? white : soft, anchor: 1)
                y += u * 1.15
            }
            var by = h - mi
            for p in params.reversed() {
                drawLabel(ctx, p, x: w - mi, baseline: by, font: PhoneMark.fitFont(p, PhoneMark.paramFont, u * 0.82, w * 0.30), color: white, anchor: 1)
                by -= u * 1.18
            }
            let maxW = w * 0.50
            var ly = h - mi
            if !t.lens.isEmpty {
                let f = PhoneMark.fitFont(t.lens, { PhoneMark.subFont($0, .regular) }, u * 0.65, maxW)
                drawLabel(ctx, t.lens, x: mi, baseline: ly, font: f, color: soft, anchor: 0)
                ly -= u * 1.18
            }
            if !model.isEmpty {
                if isMagazine {
                    drawGalleryLine(ctx, model, x: mi, baseline: ly, size: u * 0.96, bold: false, color: white, anchor: 0, maxW: maxW)
                } else {
                    let f = PhoneMark.fitFont(model, { PhoneMark.modelFont($0, .semibold) }, u * 0.88, maxW)
                    drawLabel(ctx, model, x: mi, baseline: ly, font: f, color: white, anchor: 0)
                }
                ly -= u * 1.42
            }
            if wm.frameLogo { FrameMark.mark(ctx, x: mi, baseline: ly, size: u * 0.82, ink: look.logo ?? white, maxWidth: maxW * 0.55) }
        }
    }

    // MARK: 3. 哈苏 Phocus 经典画框（官方矢量 HASSELBLAD 宽字距字标；黑框配 #9F795A 暖铜）

    private static func hassel(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook, _ logo: LogoSource?) -> Layout {
        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let k = baseScale(w: w, h: h), u = k * wm.textScale
        let m = (short * 0.032).rounded()
        let onDark = Palette.luminance(look.bg) <= 0.55
        let (ink, _, _) = look.inks(on: look.bg)
        // 哈苏黑框（#1D1D1D）采用官方暖铜字标/副标 #9F795A，白框采用中性灰 55%
        let hasselBronze = CGColor(srgbRed: 0.624, green: 0.475, blue: 0.353, alpha: 1.0)
        let labelColor = look.sec ?? (onDark ? hasselBronze : CGColor(gray: 0.54, alpha: 1))
        let cw = w + 2 * m
        let top = logo == nil ? m : (k * 0.14).rounded()

        let params: String = {
            if !t.paramsOverride.isEmpty { return t.paramsOverride }
            var pairs: [String] = []
            if !t.fl.isEmpty { pairs.append("FL \(t.fl)") }
            if !t.ap.isEmpty { pairs.append("Aperture \(t.ap)") }
            if !t.sh.isEmpty { pairs.append("Shutter \(t.sh.hasSuffix("s") ? String(t.sh.dropLast()) : t.sh)") }
            if !t.isoNum.isEmpty { pairs.append("ISO \(t.isoNum)") }
            return pairs.joined(separator: "  ")
        }()
        let extra = [t.lens, t.extras].filter { !$0.isEmpty }.joined(separator: "  ")
        let sM = u * 0.0265, sP = u * 0.0185, sE = u * 0.016
        let maxW = cw - m * 4
        let mf = t.model.isEmpty ? nil : PhoneMark.fitFont(t.model, { PhoneMark.modelFont($0, .semibold) }, sM, maxW)
        let pf = params.isEmpty ? nil : PhoneMark.fitFont(params, PhoneMark.paramFont, sP, maxW)
        let ef = extra.isEmpty ? nil : PhoneMark.fitFont(extra, { PhoneMark.subFont($0, .regular) }, sE, maxW)
        let capM = mf.map { Double(CTFontGetCapHeight($0)) } ?? 0
        let capP = pf.map { Double(CTFontGetCapHeight($0)) } ?? 0
        let capE = ef.map { Double(CTFontGetCapHeight($0)) } ?? 0
        var linesH = 0.0
        if mf != nil { linesH += capM + ((pf != nil || ef != nil) ? sM * 0.72 : 0) }
        if pf != nil { linesH += capP + (ef != nil ? sP * 0.78 : 0) }
        if ef != nil { linesH += capE }
        let bot = max(m, max((k * 0.145).rounded(), linesH + k * 0.075))

        return Layout(size: CGSize(width: cw, height: top + h + bot), floating: false) { ctx in
            if let logo {
                let lh = logo.form == .wordmark ? k * 0.028 : k * 0.052
                let prevTone = LogoSource.tone
                if onDark && wm.logoTone == .auto { LogoSource.tone = .original }
                logo.draw(ctx, x: cw / 2, cy: top / 2, h: lh, onDark: onDark, anchor: 0.5, maxWidth: maxW)
                LogoSource.tone = prevTone
            }
            FrameMark.photo(ctx, src, CGRect(x: m, y: top, width: w, height: h), wm, text: t, onDark: onDark)
            var y = top + h + (bot - linesH) / 2
            if let mf {
                drawLabel(ctx, t.model, x: cw / 2, baseline: y + capM, font: mf, color: ink, anchor: 0.5)
                y += capM + ((pf != nil || ef != nil) ? sM * 0.72 : 0)
            }
            if let pf {
                drawLabel(ctx, params, x: cw / 2, baseline: y + capP, font: pf, color: labelColor, anchor: 0.5)
                y += capP + (ef != nil ? sP * 0.78 : 0)
            }
            if let ef {
                drawLabel(ctx, extra, x: cw / 2, baseline: y + capE, font: ef, color: labelColor, anchor: 0.5)
            }
        }
    }

    /// 联名画廊版式：左上「机型 | 滤镜品牌」极简排版 + 左下等宽技术参数，配宽幅画廊留白
    private static func brandFrame(_ src: CGImage, _ t: FrameText, _ wm: Watermark, _ look: ReframeLook, _ info: WatermarkInfo) -> Layout {
        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let k = baseScale(w: w, h: h), u = k * wm.textScale
        let m = (short * 0.066).rounded()
        let onDark = Palette.luminance(look.bg) <= 0.55
        let (ink, _, _) = look.inks(on: look.bg)
        let labelColor = look.sec ?? (onDark ? CGColor(gray: 0.72, alpha: 1) : CGColor(gray: 0.36, alpha: 1))
        let dividerColor = ink.copy(alpha: 0.55) ?? ink
        let cw = w + 2 * m
        let top = (k * 0.115).rounded()

        let modelText = t.model
        let wordmark = brandWordmark(from: info)
        let brand = modelText.lowercased().hasPrefix(wordmark.lowercased()) ? "" : wordmark

        let params: String = {
            if !t.paramsOverride.isEmpty { return t.paramsOverride }
            let isoCompact = t.isoNum.isEmpty ? "" : "ISO\(t.isoNum)"
            return [t.fl, t.ap, t.sh, isoCompact].filter { !$0.isEmpty }.joined(separator: "  ")
        }()
        let filmTitle: String = {
            guard wm.content.film else { return "" }
            let f = info.film.trimmingCharacters(in: .whitespacesAndNewlines)
            if f.isEmpty || f == "FILM" || f == modelText { return "" }
            if !brand.isEmpty && brand.caseInsensitiveCompare(f) == .orderedSame { return "" }
            return f
        }()
        // 避免底部左右重复出现滤镜名：底部额外信息只保留地名/日期/GPS/自定义文案
        let extra = [t.lens, t.place, t.date, t.gps, t.alt, wm.content.custom ? wm.content.customText.trimmingCharacters(in: .whitespacesAndNewlines) : ""]
            .filter { !$0.isEmpty }.joined(separator: "  ")
        let sBot = u * 0.0175
        let sExt = u * 0.0145
        let botBase = (k * 0.145).rounded()
        let bot = extra.isEmpty ? botBase : max(botBase, (k * 0.17).rounded())

        return Layout(size: CGSize(width: cw, height: top + h + bot), floating: false) { ctx in
            // 1. 左上：机型 | 滤镜品牌（与照片左边沿严格对齐，左右统一字体与字号）
            let baseTopSize = u * 0.0255
            let hasBoth = !modelText.isEmpty && !brand.isEmpty
            let gap = baseTopSize * 0.58
            let divW = max(1.2, u * 0.0022)

            func makeTrackedLine(_ text: String, font: CTFont, color: CGColor, kern: Double) -> (CTLine, Double) {
                let effKern = kern + Double(CTFontGetSize(font)) * TextWeights.current.tracking
                let attr = trackedAttributedString(text, attributes: [
                    .font: font,
                    .foregroundColor: color
                ], kern: effKern)
                let line = CTLineCreateWithAttributedString(attr)
                return (line, CTLineGetTypographicBounds(line, nil, nil, nil))
            }

            let topFont0 = PhoneMark.modelFont(baseTopSize, .semibold)
            let (_, mw0) = modelText.isEmpty ? (CTLineCreateWithAttributedString(NSAttributedString()), 0.0) : makeTrackedLine(modelText, font: topFont0, color: ink, kern: baseTopSize * 0.01)
            let (_, bw0) = brand.isEmpty ? (CTLineCreateWithAttributedString(NSAttributedString()), 0.0) : makeTrackedLine(brand, font: topFont0, color: ink, kern: baseTopSize * 0.04)
            let totalW0 = mw0 + bw0 + (hasBoth ? (gap * 2 + divW) : 0)
            let scale = (totalW0 > w && totalW0 > 0) ? (w / totalW0) : 1.0

            let sM = baseTopSize * scale
            let g = gap * scale
            let topFont = PhoneMark.modelFont(sM, .semibold)
            let capTop = Double(CTFontGetCapHeight(topFont))
            let baselineTop = top / 2 + capTop / 2
            var curX = m

            if !modelText.isEmpty {
                let (line, mw) = makeTrackedLine(modelText, font: topFont, color: ink, kern: sM * 0.01)
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: curX, y: baselineTop)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
                curX += mw
            }

            if hasBoth {
                curX += g
                let divH = capTop * 1.12
                ctx.saveGState()
                ctx.setFillColor(dividerColor)
                ctx.fill(CGRect(x: curX, y: top / 2 - divH / 2, width: max(1.0, divW * scale), height: divH))
                ctx.restoreGState()
                curX += max(1.0, divW * scale) + g
            }

            if !brand.isEmpty {
                let (line, _) = makeTrackedLine(brand, font: topFont, color: ink, kern: sM * 0.04)
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: curX, y: baselineTop)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }

            // 2. 照片主体
            FrameMark.photo(ctx, src, CGRect(x: m, y: top, width: w, height: h), wm, text: t, onDark: onDark)

            // 3. 底部：左下技术参数 + 右下大号滤镜名字（左右边沿严格对齐，光学垂直居中于底栏）
            func brandParamFont(_ s: Double) -> CTFont {
                PhoneMark.paramFont(s)
            }

            var paramPair: (CTLine, Double, Double)? = nil
            if !params.isEmpty {
                let mono0 = brandParamFont(sBot)
                let (_, pw0) = makeTrackedLine(params, font: mono0, color: ink, kern: sBot * 0.06)
                let maxParamW = filmTitle.isEmpty ? w : w * 0.54
                let pScale = (pw0 > maxParamW && pw0 > 0) ? (maxParamW / pw0) : 1.0
                let mono = brandParamFont(sBot * pScale)
                let (line, pw) = makeTrackedLine(params, font: mono, color: ink, kern: sBot * pScale * 0.06)
                paramPair = (line, pw, Double(CTFontGetCapHeight(mono)))
            }

            var filmPair: (CTLine, Double, Double)? = nil
            if !filmTitle.isEmpty {
                let sFilm = u * 0.0245
                let paramsWidth = paramPair?.1 ?? 0
                let availW = params.isEmpty ? w : max(w * 0.42, w - paramsWidth - sBot * 1.2)
                let fFont0 = PhoneMark.modelFont(sFilm, .semibold)
                let (_, fw0) = makeTrackedLine(filmTitle, font: fFont0, color: ink, kern: sFilm * 0.03)
                let fScale = (fw0 > availW && fw0 > 0) ? (availW / fw0) : 1.0
                let fFont = PhoneMark.modelFont(sFilm * fScale, .semibold)
                let (line, fw) = makeTrackedLine(filmTitle, font: fFont, color: ink, kern: sFilm * fScale * 0.03)
                filmPair = (line, fw, Double(CTFontGetCapHeight(fFont)))
            }

            let eFont = extra.isEmpty ? nil : PhoneMark.fitFont(extra, { PhoneMark.subFont($0, .regular) }, sExt, w)
            let capExt = eFont.map { Double(CTFontGetCapHeight($0)) } ?? 0
            let hasRow1 = paramPair != nil || filmPair != nil
            let row1Cap = max(paramPair?.2 ?? 0, filmPair?.2 ?? 0)
            let rowGap = sBot * 0.78
            let totalBotH = (hasRow1 ? row1Cap : 0) + (hasRow1 && eFont != nil ? rowGap : 0) + capExt
            let botTop = top + h + (bot - totalBotH) / 2
            let row1Baseline = botTop + row1Cap

            if let (line, _, _) = paramPair {
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: m, y: row1Baseline)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }

            if let (line, fw, _) = filmPair {
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: paramPair == nil ? m : (m + w - fw), y: row1Baseline)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }

            if let eFont {
                let extBaseline = hasRow1 ? (row1Baseline + rowGap + capExt) : (botTop + capExt)
                drawLabel(ctx, extra, x: m, baseline: extBaseline, font: eFont, color: labelColor, anchor: 0)
            }
        }
    }

    /// 优先显示当前选中的 CXO 胶片滤镜名（英文自动大写以匹配左上角机型排布），无滤镜时回退到品牌映射或 CXO FILMPACK
    private static func brandWordmark(from info: WatermarkInfo) -> String {
        let film = info.film.trimmingCharacters(in: .whitespacesAndNewlines)
        if !film.isEmpty && film != "FILM" {
            return film.uppercased()
        }
        let raw = info.brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let map: [String: String] = [
            "富士": "FUJIFILM",
            "徕卡": "LEICA",
            "理光": "RICOH",
            "哈苏": "HASSELBLAD",
            "索尼": "SONY",
            "尼康": "NIKON",
            "佳能": "CANON",
            "松下": "LUMIX",
            "适马": "SIGMA",
            "宾得": "PENTAX",
            "奥林巴斯": "OM SYSTEM",
            "奥之心": "OM SYSTEM",
            "柯达": "KODAK",
            "胶片": "FILM",
            "小米": "LEICA",
            "苹果": "APPLE",
            "vivo": "ZEISS",
            "OPPO": "HASSELBLAD"
        ]
        if let mapped = map[raw] { return mapped }
        if !raw.isEmpty { return raw.uppercased() }
        return "CXO FILMPACK"
    }

    // MARK: 合成：底色 / 模糊底，补比例，卡片阴影

    private static func finish(_ L: Layout, _ wm: Watermark, _ look: ReframeLook, _ src: CGImage) -> CGImage? {
        let dw = Double(L.size.width), dh = Double(L.size.height)
        let long = max(dw, dh)
        var pad = 0.0
        if L.floating && wm.frameBG.isBlur && wm.frameRatio == .original { pad = (long * 0.05).rounded() }
        let hasOffset = abs(wm.offsetX) > 0.001 || abs(wm.offsetY) > 0.001
        let pt = (long * 0.15 * wm.padT / 100).rounded(), pb = (long * 0.15 * wm.padB / 100).rounded()
        let pl = (long * 0.15 * wm.padL / 100).rounded(), pr = (long * 0.15 * wm.padR / 100).rounded()
        if hasOffset && wm.frameRatio == .original && pl + pr == 0 && pt + pb == 0 && pad == 0 {
            pad = (long * 0.045).rounded()
        }
        var cw = dw + 2 * pad + pl + pr, ch = dh + 2 * pad + pt + pb
        if let r = wm.frameRatio.value {
            if cw / ch < r { cw = ch * r } else { ch = cw / r }
        }
        cw = cw.rounded(); ch = ch.rounded()
        let baseOx = ((cw - dw - pl - pr) / 2).rounded() + pl
        let baseOy = ((ch - dh - pt - pb) / 2).rounded() + pt
        let slackLeft = max(0, baseOx)
        let slackRight = max(0, cw - dw - baseOx)
        let slackTop = max(0, baseOy)
        let slackBottom = max(0, ch - dh - baseOy)
        let clampedOffX = max(-1.0, min(1.0, wm.offsetX))
        let clampedOffY = max(-1.0, min(1.0, wm.offsetY))
        let dx = clampedOffX >= 0 ? (slackRight * clampedOffX).rounded() : (slackLeft * clampedOffX).rounded()
        let dy = clampedOffY >= 0 ? (slackBottom * clampedOffY).rounded() : (slackTop * clampedOffY).rounded()
        let ox = min(max(0, baseOx + dx), max(0, cw - dw))
        let oy = min(max(0, baseOy + dy), max(0, ch - dh))
        let blurred: CGImage? = wm.frameBG.isBlur ? blurBackground(src, canvasLong: max(cw, ch), sigma: wm.frameBlur.sigma) : nil
        let showsBG = cw > dw + 1 || ch > dh + 1
        let cardRect = CGRect(x: ox, y: oy, width: dw, height: dh)
        let rad = L.floating ? CGFloat(min(dw, dh) * 0.06 * wm.radius / 100) : 0
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: rad, cornerHeight: rad, transform: nil)

        guard let pixels = FilmStripArt.render(width: Int(cw), height: Int(ch), { ctx in
            ctx.setFillColor(ReframeLook.cg(look.bg)); ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            if let b = blurred {
                let bw = Double(b.width), bh = Double(b.height)
                let s = max(cw / bw, ch / bh)
                PhoneMark.drawUpright(ctx, b, CGRect(x: (cw - bw * s) / 2, y: (ch - bh * s) / 2, width: bw * s, height: bh * s))
                if wm.frameBG == .darkBlur {
                    ctx.setFillColor(CGColor(gray: 0, alpha: 0.48))
                } else {
                    ctx.setFillColor(CGColor(gray: 1, alpha: 0.60))
                }
                ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            }
            if L.floating && showsBG {
                ctx.saveGState()
                if wm.frameShadow { FrameMark.shadow(ctx, wm, long: long, onDark: Palette.luminance(look.bg) <= 0.55) }
                ctx.addPath(cardPath); ctx.setFillColor(ReframeLook.cg(look.card)); ctx.fillPath()
                ctx.restoreGState()
            }
            ctx.saveGState()
            if rad > 0 { ctx.addPath(cardPath); ctx.clip() }
            ctx.translateBy(x: ox, y: oy)
            L.draw(ctx)
            ctx.restoreGState()
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, Int(cw), Int(ch))
    }

    /// 文字面板用：这张照片自动读出来的机型 / 参数 / 镜头
    static func autoTexts(_ info: WatermarkInfo) -> (model: String, params: String, lens: String) {
        var wm = Watermark(style: .frame)
        wm.content.camera = true; wm.content.params = true; wm.content.lens = true
        let t = FrameText(info, wm)
        return (t.model, t.params, t.lens)
    }

    private static func swatchRow(_ ctx: CGContext, _ colors: [SIMD3<Double>], cx: Double, y: Double, d: Double, gap: Double, onDark: Bool) {
        guard !colors.isEmpty else { return }
        let total = Double(colors.count) * d + Double(colors.count - 1) * gap
        var x = cx - total / 2
        for c in colors {
            let r = CGRect(x: x, y: y, width: d, height: d)
            ctx.setFillColor(ReframeLook.cg(c)); ctx.fillEllipse(in: r)
            ctx.setStrokeColor(CGColor(gray: onDark ? 1 : 0, alpha: 0.18))
            ctx.setLineWidth(CGFloat(max(1, d * 0.04)))
            ctx.strokeEllipse(in: r)
            x += d + gap
        }
    }

    /// 缩小后再高斯模糊（严格走 FilmArtRender.currentProfile 色彩空间与位深，供画廊框和扫底内嵌片基共用）
    static func blurBackground(_ src: CGImage, canvasLong: Double, sigma: Double) -> CGImage? {
        let scale = min(1, 900 / Double(max(src.width, src.height)))
        let ci = CIImage(cgImage: src).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let s = sigma * canvasLong * scale
        let out = ci.clampedToExtent().applyingGaussianBlur(sigma: s).cropped(to: ci.extent)
        let profile = FilmArtRender.currentProfile
        return WatermarkCI.cgImage(out, p3: profile.p3, tenBit: profile.sixteenBit)
    }
}

/// 从照片里取主色（按占比从多到少）
enum Palette {
    static func luminance(_ c: SIMD3<Double>) -> Double { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    static func extract(_ img: CGImage, count k: Int) -> [SIMD3<Double>] {
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok, k > 0 else { return [] }
        var pts: [SIMD3<Double>] = []
        pts.reserveCapacity(n * n)
        for i in 0..<(n * n) {
            pts.append(SIMD3(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2])) / 255)
        }
        let sorted = pts.sorted { luminance($0) < luminance($1) }
        var centers = (0..<k).map { sorted[min(sorted.count - 1, (2 * $0 + 1) * sorted.count / (2 * k))] }
        var assign = [Int](repeating: 0, count: pts.count)
        for _ in 0..<12 {
            for (i, p) in pts.enumerated() {
                var best = 0, bd = Double.infinity
                for (j, c) in centers.enumerated() {
                    let d = simd_length_squared(p - c)
                    if d < bd { bd = d; best = j }
                }
                assign[i] = best
            }
            var sums = [SIMD3<Double>](repeating: .zero, count: k), cnt = [Int](repeating: 0, count: k)
            for (i, p) in pts.enumerated() { sums[assign[i]] += p; cnt[assign[i]] += 1 }
            for j in 0..<k where cnt[j] > 0 { centers[j] = sums[j] / Double(cnt[j]) }
        }
        var cnt = [Int](repeating: 0, count: k)
        for a in assign { cnt[a] += 1 }
        return (0..<k).filter { cnt[$0] > 0 }.sorted { cnt[$0] > cnt[$1] }.map { centers[$0] }
    }
}
