#if canImport(UIKit)
import UIKit
#endif
import CoreGraphics
import ImageIO

// 水印里的图标：用户自己选（无 / 自动 / 内置手机品牌 / 相机品牌图形标与文字标 / 自己导入的图片）。
// content.logoID：  "none" 不画   "auto" 按 EXIF 的 Make 自动匹配   "brand:xiaomi" 内置手机   "cam:leica" 相机品牌   "user:<文件名>" 导入的图片

/// 图标颜色：自动（按版式，深底白、浅底原色）/ 原色 / 白 / 黑
enum LogoTone: String, CaseIterable, Identifiable, Codable {
    case auto = "自动", original = "原色", white = "白", black = "黑"
    var id: String { rawValue }
}

/// 图标形态：emblem（近 1:1 图形徽章）vs wordmark（横排文字标）
enum LogoForm: String, Codable, Hashable {
    case emblem
    case wordmark
}

/// 统一注册项（用于 UI 展示与解析）
struct LogoItem: Identifiable, Hashable {
    let id: String
    let title: String
    let form: LogoForm
}

enum LogoSource {
    enum VectorLogo: String {
        case leicaRedDot    // cam:leica（矢量徕卡红标，不依赖外部 PNG 亦可锐利出图）
        case hasselbladH    // cam:hasselblad_h（Phocus 官方矢量 H 徽章）
        case hasselbladWord // cam:hasselblad（Phocus 官方矢量 HASSELBLAD 宽字距字标）
        case leicaWord      // cam:leica_word
    }

    case brand(PhoneLogo.Kind)
    case image(CGImage)
    case camera(color: CGImage, white: CGImage, black: CGImage?, form: LogoForm, isDarkColor: Bool)
    case vector(VectorLogo)

    var isXiaomi: Bool { if case .brand(.xiaomi) = self { return true } else { return false } }

    var form: LogoForm {
        switch self {
        case .brand(let k): return PhoneLogo.form(k)
        case .image(let g): return Double(g.width) / Double(max(1, g.height)) > 1.8 ? .wordmark : .emblem
        case .camera(_, _, _, let f, _): return f
        case .vector(let v):
            switch v {
            case .leicaRedDot, .hasselbladH: return .emblem
            case .hasselbladWord, .leicaWord: return .wordmark
            }
        }
    }

    func width(h: Double) -> Double {
        switch self {
        case .brand(let k):
            return PhoneLogo.width(k, h: h)
        case .image(let g):
            return Self.opticalSize(g, h: h, maxAspect: 3.4).width
        case .camera(let g, _, _, let form, _):
            return Self.cameraSize(g, h: h, form: form).width
        case .vector(let v):
            return Self.vectorWidth(v, h: h)
        }
    }

    /// 画在自上而下的 context 里：垂直居中在 cy，高 h；x 按 anchor 对齐（0 左、0.5 中、1 右）。返回宽度。
    /// onDark 是版式底色明暗；tone 默认取当前线程设置的 LogoSource.tone。
    /// 若给定 maxWidth 且绘制宽度超出，则按比例收敛尺寸避免溢出窄栏。
    @discardableResult
    func draw(_ ctx: CGContext, x: Double, cy: Double, h: Double, onDark: Bool,
              tone: LogoTone = LogoSource.tone, anchor: Double = 0, maxWidth: Double? = nil) -> Double {
        let baseW = width(h: h)
        let effH: Double
        if let maxWidth, maxWidth > 0, baseW > maxWidth {
            effH = h * (maxWidth / baseW)
        } else {
            effH = h
        }

        switch self {
        case .brand(let k):
            return PhoneLogo.draw(ctx, k, x: x, cy: cy, h: effH, onDark: onDark, tone: tone, anchor: anchor)

        case .image(let g):
            let tint: CGColor? = tone == .white ? CGColor(gray: 1, alpha: 1) : tone == .black ? CGColor(gray: 0.06, alpha: 1) : nil
            let sz = Self.opticalSize(g, h: effH, maxAspect: 3.4)
            Self.put(ctx, g, CGRect(x: x - sz.width * anchor, y: cy - sz.height / 2, width: sz.width, height: sz.height), tint: tint)
            return sz.width

        case .camera(let color, let white, let black, let form, let isDarkColor):
            let g: CGImage
            var tintColor: CGColor? = nil
            switch tone {
            case .white:
                g = white
            case .black:
                if let black {
                    g = black
                } else {
                    g = color
                    tintColor = CGColor(gray: 0.06, alpha: 1)
                }
            case .original:
                // 深色背景且原色素材本身偏黑（如 Contax / Sony / Fujifilm / Hasselblad / Nikon）时自动回退纯白保证可读性
                g = (onDark && isDarkColor) ? white : color
            case .auto:
                g = onDark ? white : color
            }
            let sz = Self.cameraSize(g, h: effH, form: form)
            Self.put(ctx, g, CGRect(x: x - sz.width * anchor, y: cy - sz.height / 2, width: sz.width, height: sz.height), tint: tintColor)
            return sz.width

        case .vector(let v):
            return Self.drawVector(ctx, v, x: x, cy: cy, h: effH, onDark: onDark, tone: tone, anchor: anchor)
        }
    }

    // MARK: 矢量 / 排版品牌标

    private static func vectorWidth(_ v: VectorLogo, h: Double) -> Double {
        switch v {
        case .leicaRedDot:
            return h
        case .hasselbladH:
            return h * 0.96 * LogoLibrary.hasselSymbolAspect
        case .hasselbladWord:
            return h * LogoLibrary.hasselWordmarkAspect
        case .leicaWord:
            let sz = h * 0.56
            return PhoneLogo.measureWordmark("LEICA", fontName: "AvenirNext-Medium", size: sz, kern: sz * 0.34)
        }
    }

    @discardableResult
    private static func drawVector(_ ctx: CGContext, _ v: VectorLogo, x: Double, cy: Double, h: Double,
                                   onDark: Bool, tone: LogoTone, anchor: Double) -> Double {
        switch v {
        case .leicaRedDot:
            return LogoLibrary.drawLeicaRedDot(ctx, x: x, cy: cy, diameter: h, onDark: onDark, tone: tone, anchor: anchor)

        case .hasselbladH:
            let color: CGColor
            switch tone {
            case .white: color = CGColor(gray: 1, alpha: 1)
            case .black: color = CGColor(gray: 0.06, alpha: 1)
            case .auto, .original: color = CGColor(gray: onDark ? 0.96 : 0.08, alpha: 1)
            }
            let drawH = h * 0.96
            return LogoLibrary.drawHasselSymbol(ctx, x: x, cy: cy, height: drawH, color: color, anchor: anchor)

        case .hasselbladWord:
            let color: CGColor
            switch tone {
            case .white: color = CGColor(gray: 1, alpha: 1)
            case .black: color = CGColor(gray: 0.06, alpha: 1)
            case .original: color = onDark ? CGColor(srgbRed: 0.624, green: 0.475, blue: 0.353, alpha: 1) : CGColor(gray: 0.08, alpha: 1)
            case .auto: color = CGColor(gray: onDark ? 0.96 : 0.08, alpha: 1)
            }
            return LogoLibrary.drawHasselWordmark(ctx, x: x, cy: cy, height: h, color: color, anchor: anchor)

        case .leicaWord:
            // 极简宽字距 LEICA 现代无衬线字标
            let color: CGColor
            switch tone {
            case .white: color = CGColor(gray: 1, alpha: 1)
            case .black: color = CGColor(gray: 0.06, alpha: 1)
            case .auto, .original: color = CGColor(gray: onDark ? 0.96 : 0.08, alpha: 1)
            }
            let sz = h * 0.56
            return PhoneLogo.drawWordmark(ctx, "LEICA", fontName: "AvenirNext-Medium", size: sz, kern: sz * 0.34,
                                          color: color, x: x, cy: cy, anchor: anchor)
        }
    }

    /// 画图；给了 tint 就整张染成这个颜色（仅用于用户导入图或缺失纯黑 PNG 时的回退）
    private static func put(_ ctx: CGContext, _ g: CGImage, _ r: CGRect, tint: CGColor?) {
        ctx.interpolationQuality = .high
        guard let tint else { PhoneMark.drawUpright(ctx, g, r); return }
        ctx.saveGState()
        ctx.beginTransparencyLayer(in: r.insetBy(dx: -2, dy: -2), auxiliaryInfo: nil)
        PhoneMark.drawUpright(ctx, g, r)
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(tint)
        ctx.fill(r.insetBy(dx: -2, dy: -2))
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    // 出图时的「图标颜色」和用户选的图标（每次出图开头设好，线程内有效）
    private final class Box { let v: LogoSource?; init(_ v: LogoSource?) { self.v = v } }
    static var tone: LogoTone {
        get { (Thread.current.threadDictionary["FilmEdit.logoTone"] as? String).flatMap(LogoTone.init(rawValue:)) ?? .auto }
        set { Thread.current.threadDictionary["FilmEdit.logoTone"] = newValue.rawValue }
    }
    /// 按当前水印选好的图标（含「自动」匹配的）；「无图标」为 nil
    static var current: LogoSource? {
        get { (Thread.current.threadDictionary["FilmEdit.logoCur"] as? Box)?.v }
        set { Thread.current.threadDictionary["FilmEdit.logoCur"] = Box(newValue) }
    }
    /// 用户明确点了某个图标（不是「自动」「无」）
    static var picked: LogoSource? {
        get { (Thread.current.threadDictionary["FilmEdit.logoPick"] as? Box)?.v }
        set { Thread.current.threadDictionary["FilmEdit.logoPick"] = Box(newValue) }
    }
    static func use(_ wm: Watermark, _ info: WatermarkInfo) {
        tone = wm.logoTone
        let lg = LogoLibrary.resolve(wm.content, make: info.makeText, model: info.camera, style: wm.style)
        current = lg
        picked = (wm.content.logoID == "auto" || wm.content.logoID.isEmpty || wm.content.logoID == "none") ? nil : lg
    }

    /// 视觉面积归一化：以 1:1 圆标/方标为基准，宽扁字标按平滑幂次收敛高度、严格保比例不拉伸
    static func opticalSize(_ g: CGImage, h: Double, maxAspect: Double) -> CGSize {
        let aspect = max(0.25, Double(g.width) / Double(max(1, g.height)))
        var hh: Double
        if aspect > 1 {
            hh = h * max(0.48, pow(aspect, -0.34))
        } else {
            hh = h * min(1.06, pow(aspect, -0.18))
        }
        var w = hh * aspect
        let maxW = h * maxAspect
        if w > maxW {
            w = maxW
            hh = w / aspect
        }
        return CGSize(width: w, height: hh)
    }

    /// 相机品牌标尺寸补偿：
    /// - emblem（约 1:1 徽章）控制绝对高度，避免在窄栏里撑爆；
    /// - wordmark（宽高比 2.7:1~10:1）给足水平空间，尤其 Hasselblad 10:1 不缩成细线。
    static func cameraSize(_ g: CGImage, h: Double, form: LogoForm) -> CGSize {
        let aspect = max(0.25, Double(g.width) / Double(max(1, g.height)))
        switch form {
        case .emblem:
            let hh = h * min(1.02, max(0.84, pow(aspect, -0.18)))
            let maxW = h * 2.2
            let w = min(hh * aspect, maxW)
            return CGSize(width: w, height: w / aspect)
        case .wordmark:
            let hh = h * max(0.52, pow(aspect, -0.28))
            let maxW = h * 6.8
            var w = hh * aspect
            var finalH = hh
            if w > maxW {
                w = maxW
                finalH = w / aspect
            }
            return CGSize(width: w, height: finalH)
        }
    }
}

enum LogoLibrary {
    private static let hasselHBounds: CGRect = hasselHPath.boundingBoxOfPath
    private static let hasselWordmarkBounds: CGRect = hasselWordmarkPath.boundingBoxOfPath
    /// 哈苏 H 图形标实际墨迹宽高比（基于 boundingBoxOfPath 去除 SVG viewBox 留白）
    static let hasselSymbolAspect: Double = Double(hasselHBounds.width / max(1, hasselHBounds.height))
    /// 哈苏 HASSELBLAD 宽字距字标实际墨迹宽高比
    static let hasselWordmarkAspect: Double = Double(hasselWordmarkBounds.width / max(1, hasselWordmarkBounds.height))

    /// 徕卡红标矢量绘制（Leica Red Dot：经典 #E2001A 圆形徽章 + 居中斜体衬线 Leica 字标，零锯齿直出 48MP）
    @discardableResult
    static func drawLeicaRedDot(_ ctx: CGContext, x: Double, cy: Double, diameter: Double,
                                onDark: Bool, tone: LogoTone = .auto, anchor: Double = 0.5) -> Double {
        let d = diameter
        let cx = x - d * anchor + d / 2
        let circleRect = CGRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)
        let bg: CGColor
        let fg: CGColor
        switch tone {
        case .white:
            bg = CGColor(gray: 0.98, alpha: 1)
            fg = CGColor(gray: 0.08, alpha: 1)
        case .black:
            bg = CGColor(gray: 0.08, alpha: 1)
            fg = CGColor(gray: 0.98, alpha: 1)
        case .auto, .original:
            bg = CGColor(srgbRed: 0.886, green: 0.0, blue: 0.102, alpha: 1) // #E2001A Leica Red
            fg = CGColor(gray: 1, alpha: 1)
        }
        ctx.saveGState()
        ctx.setFillColor(bg)
        ctx.fillEllipse(in: circleRect)
        // 内嵌高对比斜体衬线字标 "Leica"
        let font = CustomFonts.gallerySerif(d * 0.34, bold: true, italic: true)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
            NSAttributedString.Key(kCTKernAttributeName as String): -d * 0.008
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Leica", attributes: attrs))
        let bounds = CTLineGetTypographicBounds(line, nil, nil, nil)
        let capH = Double(CTFontGetCapHeight(font))
        let maxW = d * 0.80
        let squeeze = bounds > maxW ? maxW / bounds : 1.0
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.translateBy(x: cx - bounds * squeeze / 2, y: cy + capH * 0.42)
        ctx.scaleBy(x: squeeze, y: 1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return d
    }

    /// 简易 SVG 路径解析器（支持 M / L / H / V / C / Z），用于零资源无损绘制 Phocus 官方矢量徽标
    private static func svgPath(_ d: String) -> CGPath {
        let p = CGMutablePath()
        let pattern = #"[MmLlHhVvCcZz]|[-+]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return p }
        let ns = d as NSString
        let matches = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
        let tokens = matches.map { ns.substring(with: $0.range) }
        var i = 0
        var cmd = ""
        var cur = CGPoint.zero
        var start = CGPoint.zero
        func nextNum() -> CGFloat {
            guard i < tokens.count, let v = Double(tokens[i]) else { return 0 }
            i += 1
            return CGFloat(v)
        }
        while i < tokens.count {
            let t = tokens[i]
            if t.count == 1, let ch = t.first, ch.isLetter {
                cmd = t
                i += 1
                if cmd == "Z" || cmd == "z" {
                    p.closeSubpath()
                    cur = start
                }
                continue
            }
            switch cmd {
            case "M":
                let pt = CGPoint(x: nextNum(), y: nextNum())
                p.move(to: pt); cur = pt; start = pt; cmd = "L"
            case "m":
                let pt = CGPoint(x: cur.x + nextNum(), y: cur.y + nextNum())
                p.move(to: pt); cur = pt; start = pt; cmd = "l"
            case "L":
                let pt = CGPoint(x: nextNum(), y: nextNum())
                p.addLine(to: pt); cur = pt
            case "l":
                let pt = CGPoint(x: cur.x + nextNum(), y: cur.y + nextNum())
                p.addLine(to: pt); cur = pt
            case "H":
                let pt = CGPoint(x: nextNum(), y: cur.y)
                p.addLine(to: pt); cur = pt
            case "h":
                let pt = CGPoint(x: cur.x + nextNum(), y: cur.y)
                p.addLine(to: pt); cur = pt
            case "V":
                let pt = CGPoint(x: cur.x, y: nextNum())
                p.addLine(to: pt); cur = pt
            case "v":
                let pt = CGPoint(x: cur.x, y: cur.y + nextNum())
                p.addLine(to: pt); cur = pt
            case "C":
                let c1 = CGPoint(x: nextNum(), y: nextNum())
                let c2 = CGPoint(x: nextNum(), y: nextNum())
                let pt = CGPoint(x: nextNum(), y: nextNum())
                p.addCurve(to: pt, control1: c1, control2: c2); cur = pt
            case "c":
                let c1 = CGPoint(x: cur.x + nextNum(), y: cur.y + nextNum())
                let c2 = CGPoint(x: cur.x + nextNum(), y: cur.y + nextNum())
                let pt = CGPoint(x: cur.x + nextNum(), y: cur.y + nextNum())
                p.addCurve(to: pt, control1: c1, control2: c2); cur = pt
            default:
                i += 1
            }
        }
        return p
    }

    private static let hasselHPath: CGPath = svgPath(
        "M32.521,8.165C32.521,8.165 28.419,21.144 28.419,21.144C28.419,21.144 18.367,21.144 18.367,21.144"
        + "C18.367,21.144 22.472,8.165 22.472,8.165C22.472,8.165 15.983,8.165 15.983,8.165"
        + "C15.983,8.165 11.878,21.144 11.878,21.144C11.878,21.144 5.267,21.144 5.267,21.144"
        + "C5.267,21.144 4.536,23.558 4.536,23.558C4.536,23.558 11.116,23.558 11.116,23.558"
        + "C11.116,23.558 7.332,35.517 7.332,35.517C7.332,35.517 13.821,35.517 13.821,35.517"
        + "C13.821,35.517 17.605,23.558 17.605,23.558C17.605,23.558 27.651,23.558 27.651,23.558"
        + "C27.651,23.558 23.87,35.517 23.87,35.517C23.87,35.517 30.358,35.517 30.358,35.517"
        + "C30.358,35.517 39.01,8.165 39.01,8.165C39.01,8.165 32.521,8.165 32.521,8.165Z"
    )

    private static let hasselWordmarkPath: CGPath = svgPath(
        "M32.27,2.12C32.27,2.12 27.73,9.99 27.73,9.99C27.73,9.99 27.75,9.99 27.75,9.99C27.75,9.99 24.17,9.99 24.17,9.99"
        + "C24.17,9.99 23.78,11.14 23.78,11.14C23.78,11.14 27.06,11.14 27.06,11.14C27.06,11.14 24.34,15.84 24.34,15.84"
        + "C24.34,15.84 26.1,15.84 26.1,15.84C26.1,15.84 28.82,11.14 28.82,11.14C28.82,11.14 28.81,11.14 28.81,11.14"
        + "C28.81,11.14 32.84,11.14 32.84,11.14C32.84,11.14 33.7,15.84 33.7,15.84C33.7,15.84 36.96,15.84 36.96,15.84"
        + "C36.96,15.84 34.44,2.12 34.44,2.12C34.44,2.12 32.27,2.12 32.27,2.12ZM29.49,9.99C29.49,9.99 29.5,9.98 29.5,9.98"
        + "C29.5,9.98 31.88,5.86 31.88,5.86C31.88,5.86 32.64,9.99 32.64,9.99C32.64,9.99 29.49,9.99 29.49,9.99"
        + "C29.49,9.99 29.49,9.99 29.49,9.99ZM78.63,8.5C78.63,8.5 78.64,8.5 78.64,8.5C78.64,8.5 76.63,8.5 76.63,8.5"
        + "C76.63,8.5 76.25,9.65 76.25,9.65C76.25,9.65 78.26,9.65 78.26,9.65C78.26,9.65 78.28,9.65 78.28,9.65"
        + "C78.28,9.65 76.32,15.84 76.32,15.84C76.32,15.84 85.32,15.84 85.32,15.84C85.32,15.84 85.7,14.57 85.7,14.57"
        + "C85.7,14.57 80.15,14.57 80.15,14.57C80.15,14.57 81.71,9.65 81.71,9.65C81.71,9.65 85.32,9.65 85.32,9.65"
        + "C85.32,9.65 85.7,8.5 85.7,8.5C85.7,8.5 82.08,8.5 82.08,8.5C82.08,8.5 83.72,3.33 83.72,3.33"
        + "C83.72,3.33 89.31,3.33 89.31,3.33C89.31,3.33 89.66,2.11 89.66,2.11C89.66,2.11 80.66,2.11 80.66,2.11"
        + "C80.66,2.11 78.63,8.5 78.63,8.5ZM101.9,2.12C101.9,2.12 98.58,2.12 98.58,2.12C98.58,2.12 94.24,15.85 94.24,15.85"
        + "C94.24,15.85 102.19,15.85 102.19,15.85C102.19,15.85 102.58,14.63 102.58,14.63C102.58,14.63 97.95,14.63 97.95,14.63"
        + "C97.95,14.63 101.9,2.12 101.9,2.12ZM138.32,2.12C138.32,2.12 135.01,2.12 135.01,2.12"
        + "C135.01,2.12 130.67,15.85 130.67,15.85C130.67,15.85 138.62,15.85 138.62,15.85C138.62,15.85 139.01,14.63 139.01,14.63"
        + "C139.01,14.63 134.37,14.63 134.37,14.63C134.37,14.63 138.32,2.12 138.32,2.12ZM154.15,2.12"
        + "C154.15,2.12 149.61,9.99 149.61,9.99C149.61,9.99 149.64,9.99 149.64,9.99C149.64,9.99 146.06,9.99 146.06,9.99"
        + "C146.06,9.99 145.66,11.14 145.66,11.14C145.66,11.14 148.95,11.14 148.95,11.14C148.95,11.14 146.24,15.84 146.24,15.84"
        + "C146.24,15.84 147.99,15.84 147.99,15.84C147.99,15.84 150.71,11.14 150.71,11.14C150.71,11.14 150.7,11.14 150.7,11.14"
        + "C150.7,11.14 154.73,11.14 154.73,11.14C154.73,11.14 155.59,15.84 155.59,15.84C155.59,15.84 158.85,15.84 158.85,15.84"
        + "C158.85,15.84 156.32,2.11 156.32,2.11C156.32,2.11 154.15,2.11 154.15,2.11C154.15,2.11 154.15,2.12 154.15,2.12"
        + "ZM151.37,9.99C151.37,9.99 153.76,5.85 153.76,5.85C153.76,5.85 154.51,9.99 154.51,9.99"
        + "C154.51,9.99 151.37,9.99 151.37,9.99ZM13.99,8.63C13.99,8.63 8.94,8.63 8.94,8.63C8.94,8.63 11,2.12 11,2.12"
        + "C11,2.12 7.74,2.12 7.74,2.12C7.74,2.12 5.68,8.63 5.68,8.63C5.68,8.63 2.37,8.63 2.37,8.63C2.37,8.63 2,9.84 2,9.84"
        + "C2,9.84 5.3,9.84 5.3,9.84C5.3,9.84 3.4,15.85 3.4,15.85C3.4,15.85 6.66,15.85 6.66,15.85C6.66,15.85 8.56,9.84 8.56,9.84"
        + "C8.56,9.84 13.6,9.84 13.6,9.84C13.6,9.84 11.7,15.85 11.7,15.85C11.7,15.85 14.96,15.85 14.96,15.85"
        + "C14.96,15.85 19.3,2.12 19.3,2.12C19.3,2.12 16.04,2.12 16.04,2.12C16.04,2.12 13.99,8.63 13.99,8.63ZM53.12,4.15"
        + "C53.12,4.15 53.81,3 53.81,3C47.37,-0.57 42.72,6.31 47.29,9.34C48.06,9.87 49.12,10.29 50.25,11.02"
        + "C52.97,12.83 48.9,16.86 44.61,13.25C44.61,13.25 43.72,14.4 43.72,14.4C46.99,17.24 52.4,16.23 53.4,11.91"
        + "C53.74,10.41 53.33,9.19 52.09,8.3C50.87,7.42 50.13,7.18 49.18,6.68C45.87,5.23 49.12,1.51 53.12,4.15ZM68.8,4.15"
        + "C68.8,4.15 69.48,3 69.48,3C63.04,-0.57 58.4,6.31 62.96,9.34C63.73,9.87 64.8,10.29 65.92,11.02"
        + "C68.65,12.83 64.57,16.86 60.28,13.25C60.28,13.25 59.4,14.4 59.4,14.4C62.66,17.24 68.07,16.23 69.07,11.91"
        + "C69.42,10.41 69,9.19 67.76,8.3C66.54,7.42 65.81,7.18 64.85,6.68C61.54,5.23 64.81,1.51 68.8,4.15ZM119.06,2.12"
        + "C115.04,2.13 114.59,2.12 114.59,2.12C114.59,2.12 112.48,8.44 112.48,8.44C112.48,8.44 111.16,8.44 111.16,8.44"
        + "C111.16,8.44 110.35,8.44 110.35,8.44C110.35,8.44 109.93,9.69 109.93,9.69C109.93,9.69 111.99,9.69 111.99,9.69"
        + "C111.99,9.69 112.06,9.69 112.06,9.69C112.06,9.69 110.41,14.59 110.41,14.59C110.41,14.59 109.99,15.85 109.99,15.85"
        + "C109.99,15.85 116.12,15.85 116.12,15.85C122.41,15.74 124.58,10.03 119.82,8.93C125.3,7.25 124.58,2.11 119.06,2.12"
        + "ZM116.15,14.63C116.15,14.63 115,14.63 115,14.63C115,14.63 113.83,14.62 113.83,14.62"
        + "C113.83,14.62 115.44,9.68 115.44,9.68C115.44,9.68 117.38,9.68 117.38,9.68C121.23,9.72 118.64,14.6 116.15,14.63"
        + "ZM117.58,8.42C117.58,8.42 115.91,8.42 115.91,8.42C115.91,8.42 117.53,3.33 117.53,3.33"
        + "C117.53,3.33 118.3,3.33 118.3,3.33C121.8,3.26 121.04,8.35 117.58,8.42ZM174.63,2.12C174.63,2.12 170.55,2.12 170.55,2.12"
        + "C170.55,2.12 166.08,15.85 166.08,15.85C166.08,15.85 171.37,15.85 171.37,15.85C182.07,15.47 184.09,2 174.63,2.12"
        + "ZM171.24,14.57C171.24,14.57 169.71,14.57 169.71,14.57C169.71,14.57 173.53,3.4 173.53,3.4"
        + "C173.53,3.4 174.62,3.4 174.62,3.4C179.73,3.4 177.31,14.57 171.24,14.57Z"
    )

    /// 绘制哈苏官方 H 图形徽章（按真实墨迹边界归一化，精准填满 height 并居中于 cy / anchor）
    @discardableResult
    static func drawHasselSymbol(_ ctx: CGContext, x: Double, cy: Double, height: Double,
                                 color: CGColor, anchor: Double = 0.5) -> Double {
        let bb = hasselHBounds
        guard !bb.isNull, !bb.isInfinite, bb.width > 0, bb.height > 0, height.isFinite, height > 0 else { return 0 }
        let width = height * hasselSymbolAspect
        let scale = height / Double(bb.height)
        ctx.saveGState()
        ctx.translateBy(x: x - width * anchor, y: cy - height / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bb.minX, y: -bb.minY)
        ctx.addPath(hasselHPath)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
        return width
    }

    /// 绘制哈苏官方 HASSELBLAD 宽字距字标（按真实墨迹边界归一化，精准居中于 cy / anchor）
    @discardableResult
    static func drawHasselWordmark(_ ctx: CGContext, x: Double, cy: Double, height: Double,
                                   color: CGColor, anchor: Double = 0.5) -> Double {
        let bb = hasselWordmarkBounds
        guard !bb.isNull, !bb.isInfinite, bb.width > 0, bb.height > 0, height.isFinite, height > 0 else { return 0 }
        let width = height * hasselWordmarkAspect
        let scale = height / Double(bb.height)
        ctx.saveGState()
        ctx.translateBy(x: x - width * anchor, y: cy - height / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bb.minX, y: -bb.minY)
        ctx.addPath(hasselWordmarkPath)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
        return width
    }

    // MARK: 注册表（4 个手机品牌 + 12 个相机品牌含 3 个双形态 = 15 项）

    static let brands: [(id: String, title: String, kind: PhoneLogo.Kind, form: LogoForm)] = [
        ("brand:xiaomi", "小米", .xiaomi, .emblem),
        ("brand:apple", "苹果", .apple, .emblem),
        ("brand:huawei", "华为", .huawei, .wordmark),
        ("brand:samsung", "三星", .samsung, .wordmark),
    ]

    struct CameraEntry {
        let id: String
        let title: String
        let form: LogoForm
        let folder: String?
        let file: String?
        let vector: LogoSource.VectorLogo?
        let makes: [String]
    }

    /// 相机品牌标（PNG 来自 App/BrandLogos/<中文名>/<英文名>-原色|纯白|纯黑.png；双形态辅标由矢量/排版绘制）
    static let cameras: [CameraEntry] = [
        CameraEntry(id: "cam:leica", title: "徕卡·标", form: .emblem, folder: "徕卡", file: "Leica", vector: .leicaRedDot, makes: ["leica"]),
        CameraEntry(id: "cam:leica_word", title: "徕卡·字", form: .wordmark, folder: nil, file: nil, vector: .leicaWord, makes: ["leica"]),
        CameraEntry(id: "cam:hasselblad_h", title: "哈苏·H", form: .emblem, folder: nil, file: nil, vector: .hasselbladH, makes: ["hasselblad"]),
        CameraEntry(id: "cam:hasselblad", title: "哈苏·字", form: .wordmark, folder: "哈苏", file: "Hasselblad", vector: .hasselbladWord, makes: ["hasselblad"]),
        CameraEntry(id: "cam:kodak", title: "柯达·标", form: .emblem, folder: "柯达", file: "Kodak", vector: nil, makes: ["kodak"]),
        CameraEntry(id: "cam:kodak_word", title: "柯达·字", form: .wordmark, folder: "柯达", file: "KodakWord", vector: nil, makes: ["kodak"]),
        CameraEntry(id: "cam:canon", title: "佳能", form: .wordmark, folder: "佳能", file: "Canon", vector: nil, makes: ["canon"]),
        CameraEntry(id: "cam:fujifilm", title: "富士", form: .wordmark, folder: "富士", file: "Fujifilm", vector: nil, makes: ["fujifilm", "fuji"]),
        CameraEntry(id: "cam:nikon", title: "尼康", form: .wordmark, folder: "尼康", file: "Nikon", vector: nil, makes: ["nikon"]),
        CameraEntry(id: "cam:sony", title: "索尼", form: .wordmark, folder: "索尼", file: "Sony", vector: nil, makes: ["sony"]),
        CameraEntry(id: "cam:ricoh", title: "理光", form: .wordmark, folder: "理光", file: "Ricoh", vector: nil, makes: ["ricoh"]),
        CameraEntry(id: "cam:pentax", title: "宾得", form: .wordmark, folder: "宾得", file: "Pentax", vector: nil, makes: ["pentax"]),
        CameraEntry(id: "cam:olympus", title: "奥林巴斯", form: .wordmark, folder: "奥林巴斯", file: "Olympus", vector: nil, makes: ["olympus", "om digital"]),
        CameraEntry(id: "cam:panasonic", title: "松下", form: .wordmark, folder: "松下", file: "Panasonic", vector: nil, makes: ["panasonic"]),
        CameraEntry(id: "cam:contax", title: "康泰时", form: .wordmark, folder: "康泰时", file: "Contax", vector: nil, makes: ["contax", "kyocera"]),
        CameraEntry(id: "cam:sigma", title: "适马", form: .wordmark, folder: "适马", file: "Sigma", vector: nil, makes: ["sigma"]),
        CameraEntry(id: "cam:epson", title: "爱普生", form: .wordmark, folder: "爱普生", file: "Epson", vector: nil, makes: ["epson", "seiko epson"]),
    ]

    /// 全部内置图标项（手机 + 相机，供 UI 列表遍历）
    static var allItems: [LogoItem] {
        brands.map { LogoItem(id: $0.id, title: $0.title, form: $0.form) }
            + cameras.map { LogoItem(id: $0.id, title: $0.title, form: $0.form) }
    }

    /// 向后兼容旧存档键（如 "brand:leica" -> "cam:leica"）
    static func normalizeID(_ id: String) -> String {
        if id == "brand:leica" { return "cam:leica" }
        return id
    }

    /// 版式对双形态品牌的自动形态偏好：宽幅横排画廊类偏好 wordmark，紧凑型偏好 emblem
    static func preferredForm(for style: WatermarkStyle) -> LogoForm {
        switch style {
        case .frame, .frameHassel, .frameBrand:
            return .wordmark
        default:
            return .emblem
        }
    }

    private static var cameraCache: [String: LogoSource] = [:]
    private static let cacheLock = NSLock()

    static func camera(_ id: String) -> LogoSource? {
        let normID = normalizeID(id)
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let c = cameraCache[normID] { return c }
        guard let e = cameras.first(where: { $0.id == normID }) else { return nil }
        if let folder = e.folder, let file = e.file,
           let root = Bundle.main.url(forResource: "BrandLogos", withExtension: nil) {
            func load(_ variant: String) -> CGImage? {
                let url = root.appendingPathComponent(folder).appendingPathComponent("\(file)-\(variant).png")
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(src, 0, nil)
            }
            let black = load("纯黑")
            if let color = load("原色") ?? black, let white = load("纯白") ?? load("原色") {
                let isDark = isImageDarkMonochrome(color)
                let src = LogoSource.camera(color: color, white: white, black: black, form: e.form, isDarkColor: isDark)
                cameraCache[normID] = src
                return src
            }
        }
        // PNG 不在包内或为纯矢量标时，使用高精度矢量兜底（支持 48MP Display P3/16-bit 锐利输出）
        if let v = e.vector {
            let src = LogoSource.vector(v)
            cameraCache[normID] = src
            return src
        }
        return nil
    }

    /// 评估原色 PNG 是否本身偏黑且低饱和（如 Contax / Sony / Fujifilm / Hasselblad / Nikon），深色底需要自动回退纯白
    private static func isImageDarkMonochrome(_ cg: CGImage) -> Bool {
        let sw = 48
        let sh = max(1, Int(Double(sw) * Double(cg.height) / Double(max(1, cg.width))))
        var px = [UInt8](repeating: 0, count: sw * sh * 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: raw.baseAddress, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            return true
        }
        guard ok else { return false }
        var sumLum = 0.0, sumSat = 0.0, cnt = 0
        for i in 0..<(sw * sh) {
            let a = Double(px[i * 4 + 3]) / 255.0
            if a > 0.1 {
                let r = min(1.0, Double(px[i * 4]) / 255.0 / a)
                let g = min(1.0, Double(px[i * 4 + 1]) / 255.0 / a)
                let b = min(1.0, Double(px[i * 4 + 2]) / 255.0 / a)
                sumLum += 0.2126 * r + 0.7152 * g + 0.0722 * b
                sumSat += max(r, max(g, b)) - min(r, min(g, b))
                cnt += 1
            }
        }
        guard cnt > 0 else { return false }
        return (sumLum / Double(cnt)) < 0.24 && (sumSat / Double(cnt)) < 0.20
    }

    /// 按 EXIF 自动找相机品牌标。
    /// 理光和宾得的 Make 都写 RICOH IMAGING，要看型号里有没有 PENTAX；
    /// 柯达 / 哈苏 / 徕卡双形态品牌依据 preferredForm 返回 emblem 或 wordmark。
    static func cameraID(make: String, model: String, preferredForm: LogoForm = .emblem) -> String? {
        let m = make.lowercased(), md = model.lowercased()
        if md.contains("pentax") || m.contains("pentax") { return "cam:pentax" }
        if m.contains("kodak") { return preferredForm == .wordmark ? "cam:kodak_word" : "cam:kodak" }
        if m.contains("hasselblad") { return preferredForm == .wordmark ? "cam:hasselblad" : "cam:hasselblad_h" }
        if m.contains("leica") { return preferredForm == .wordmark ? "cam:leica_word" : "cam:leica" }
        return cameras.first { e in e.makes.contains { m.contains($0) } }?.id
    }

    /// 按 id 直接解析对应的 LogoSource（不走自动 EXIF，供缩略图预览等使用）
    static func source(for id: String) -> LogoSource? {
        let normID = normalizeID(id)
        if normID.hasPrefix("cam:") { return camera(normID) }
        if let b = brands.first(where: { $0.id == normID }) { return .brand(b.kind) }
        if let g = cgImage(normID) { return .image(g) }
        return nil
    }

    private static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Logos", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// 导入的图标 id 列表（新的在前）
    static func userIDs() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return urls.filter { $0.pathExtension == "png" }
            .sorted { date($0) > date($1) }
            .map { "user:" + $0.lastPathComponent }
    }

    /// 导入一张图（缩到最长边 600，存成 PNG，保留透明）。返回新 id。
    static func importImage(_ data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let g = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, g, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        let name = UUID().uuidString + ".png"
        do { try (out as Data).write(to: dir.appendingPathComponent(name)) } catch { return nil }
        return "user:" + name
    }

    static func delete(_ id: String) {
        guard id.hasPrefix("user:") else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(String(id.dropFirst(5))))
    }

    static func cgImage(_ id: String) -> CGImage? {
        guard id.hasPrefix("user:") else { return nil }
        let url = dir.appendingPathComponent(String(id.dropFirst(5)))
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    #if canImport(UIKit)
    static func uiImage(_ id: String) -> UIImage? {
        guard id.hasPrefix("user:") else { return nil }
        return UIImage(contentsOfFile: dir.appendingPathComponent(String(id.dropFirst(5))).path)
    }

    private static var thumbCache: [String: UIImage] = [:]

    /// 为底部 LogoRow 渲染真实缩略图（微缩图形标或字标），按选中态底色自动适配可读性并缓存
    static func thumbnail(for id: String, onDark: Bool) -> UIImage? {
        let normID = normalizeID(id)
        let key = "\(normID)|\(onDark ? "d" : "l")"
        cacheLock.lock()
        if let cached = thumbCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let src = source(for: normID) else { return nil }
        let scale: CGFloat = 3
        let canvasW: Double = src.form == .emblem ? 24 : 52
        let canvasH: Double = 18
        let pxW = Int((canvasW * Double(scale)).rounded())
        let pxH = Int((canvasH * Double(scale)).rounded())
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // 自上而下坐标系，与水印渲染一致
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        let targetH: Double = src.form == .emblem ? 15.5 : 14.0
        src.draw(ctx, x: canvasW / 2, cy: canvasH / 2, h: targetH, onDark: onDark,
                 tone: .original, anchor: 0.5, maxWidth: canvasW - 2)
        guard let cg = ctx.makeImage() else { return nil }
        let img = UIImage(cgImage: cg, scale: scale, orientation: .up)
        cacheLock.lock()
        thumbCache[key] = img
        cacheLock.unlock()
        return img
    }

    /// 为品牌栏 / 面板副标渲染单色横排 Logo（按实际宽高比做光学高度归一化，防止窄词标裁切或超宽词标过细）
    static func monochromeWordmark(for id: String, white: Bool, height: Double = 13.5, maxWidth: Double = 102) -> UIImage? {
        let normID = normalizeID(id)
        let key = "mono2|\(normID)|\(white ? "w" : "b")|\(Int(height * 10))|\(Int(maxWidth))"
        cacheLock.lock()
        if let cached = thumbCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let src = camera(normID) else { return nil }
        let scale: CGFloat = 3
        let targetW: Double
        let targetH: Double
        let drawArgH: Double

        switch src {
        case .camera(let color, let whiteImg, let blackImg, _, _):
            let g = white ? whiteImg : (blackImg ?? color)
            let aspect = max(0.5, Double(g.width) / Double(max(1, g.height)))
            // 窄词标（Nikon/Canon）收敛在 height * 1.04 内，宽词标平滑过渡，超宽（Hasselblad）受 maxWidth 约束
            let optH = height * max(0.76, min(1.04, pow(aspect / 4.5, -0.14)))
            let rawW = optH * aspect
            if rawW > maxWidth {
                targetW = maxWidth
                targetH = maxWidth / aspect
            } else {
                targetW = rawW
                targetH = optH
            }
            drawArgH = targetH

        case .vector(let v):
            // 矢量字标（LEICA）按字高对齐到同一视觉字高
            let hArg = v == .leicaWord ? (height * 1.15 / 0.56) : (height / 0.92)
            let natW = src.width(h: hArg)
            let ratio = natW > maxWidth ? (maxWidth / natW) : 1.0
            drawArgH = hArg * ratio
            targetW = min(maxWidth, max(12, natW * ratio))
            targetH = height

        default:
            drawArgH = height / 0.62
            targetW = min(maxWidth, max(12, src.width(h: drawArgH)))
            targetH = height
        }

        let canvasW = ceil(targetW) + 4
        let canvasH = ceil(max(height, targetH)) + 6
        let pxW = Int((canvasW * Double(scale)).rounded())
        let pxH = Int((canvasH * Double(scale)).rounded())
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)

        if case .camera(let color, let whiteImg, let blackImg, _, _) = src {
            let g = white ? whiteImg : (blackImg ?? color)
            let rect = CGRect(x: (canvasW - targetW) / 2, y: (canvasH - targetH) / 2, width: targetW, height: targetH)
            ctx.interpolationQuality = .high
            if !white && blackImg == nil {
                ctx.saveGState()
                ctx.beginTransparencyLayer(in: rect.insetBy(dx: -2, dy: -2), auxiliaryInfo: nil)
                PhoneMark.drawUpright(ctx, g, rect)
                ctx.setBlendMode(.sourceIn)
                ctx.setFillColor(CGColor(gray: 0.06, alpha: 1))
                ctx.fill(rect.insetBy(dx: -2, dy: -2))
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            } else {
                PhoneMark.drawUpright(ctx, g, rect)
            }
        } else {
            src.draw(ctx, x: canvasW / 2, cy: canvasH / 2, h: drawArgH, onDark: white,
                     tone: white ? .white : .black, anchor: 0.5, maxWidth: targetW)
        }

        guard let cg = ctx.makeImage() else { return nil }
        let img = UIImage(cgImage: cg, scale: scale, orientation: .up)
        cacheLock.lock()
        thumbCache[key] = img
        cacheLock.unlock()
        return img
    }
    #endif

    /// 水印要画哪个图标；nil = 不画
    static func resolve(_ c: WatermarkContent, make: String, model: String = "", style: WatermarkStyle? = nil) -> LogoSource? {
        let id = normalizeID(c.logoID)
        switch id {
        case "none":
            return nil
        case "auto", "":
            let pref = style.map(preferredForm(for:)) ?? .emblem
            if let camID = cameraID(make: make, model: model, preferredForm: pref), let cam = camera(camID) {
                return cam
            }
            return PhoneLogo.kind(make: make).map { .brand($0) }
        default:
            if id.hasPrefix("cam:") { return camera(id) }
            if let b = brands.first(where: { $0.id == id }) { return .brand(b.kind) }
            if let g = cgImage(id) { return .image(g) }
            return PhoneLogo.kind(make: make).map { .brand($0) }      // 导入的图被删了 → 退回自动
        }
    }
}
