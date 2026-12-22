#if canImport(UIKit)
import UIKit
#endif
import CoreGraphics
import CoreText

// 12 款精品水印唯一统一入口 + 小米徕卡 / 哈苏 Phocus 精修版式内核。
// 严格遵循三层视觉权重（主行 mechanicalSans Semibold/Bold + 参数行 leicaGeometric 双空格分隔 + 副行 Regular 54%~58% 灰度）、
// 13 Ultra 经典标/竖线比例（Logo 高 = 信息栏 48%~52%，1~1.5px 极细竖线高 = 1.05×Logo）、
// 以及无 EXIF 截图的优雅兜底（绝不出现空白断行或悬空竖线）。

extension FilmArt {
    /// 12 款现役水印唯一渲染入口，全程走 FilmArtRender / FilmStripArt.render 色彩管理与高色深通道
    static func watermarked(_ src: CGImage, wm: Watermark, info: WatermarkInfo) -> CGImage {
        var wm = wm
        wm.textModel = wm.content.camera ? wm.textModel.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        wm.textParams = wm.content.params ? wm.textParams.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        wm.textLens = wm.content.lens ? wm.textLens.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        wm.padT = min(100, max(0, wm.padT))
        wm.padB = min(100, max(0, wm.padB))
        wm.padL = min(100, max(0, wm.padL))
        wm.padR = min(100, max(0, wm.padR))
        wm.radius = min(100, max(0, wm.radius))
        wm.textScale = min(1.4, max(0.7, wm.textScale))
        wm.tracking = min(0.25, max(-0.05, wm.tracking))
        // Restore thread-local fonts and logos on reused preview/export workers.
        let previousWeights = TextWeights.current
        let previousLogos = (LogoSource.tone, LogoSource.current, LogoSource.picked)
        let dict = Thread.current.threadDictionary
        let previousFaux = dict["FilmEdit.faux"]
        defer {
            TextWeights.current = previousWeights
            (LogoSource.tone, LogoSource.current, LogoSource.picked) = previousLogos
            if let previousFaux { dict["FilmEdit.faux"] = previousFaux }
            else { dict.removeObject(forKey: "FilmEdit.faux") }
        }
        if wm.content.logoID == "none" { wm.frameLogo = false }
        TextWeights.use(wm)
        LogoSource.use(wm, info)
        switch wm.style {
        case .frameHassel, .frameBrand, .frame, .frameOverlay:
            return FrameMark.render(src, wm, info) ?? src
        case .scan135:
            return FilmScan.scan135(src, wm, info) ?? src
        case .scan120:
            return FilmScan.scan120(src, wm, info) ?? src
        case .phoneBar:
            let out = PhoneMark.bar(src, wm, info) ?? src
            return FilmScan.embedIfNeeded(out, src: src, wm: wm)
        case .phoneLeitz:
            let out = PhoneMark.leitz(src, wm, info) ?? src
            return FilmScan.embedIfNeeded(out, src: src, wm: wm)
        case .phoneCenter:
            let out = PhoneMark.center(src, wm, info) ?? src
            return FilmScan.embedIfNeeded(out, src: src, wm: wm)
        case .phoneCorner:
            let out = PhoneMark.corner(src, wm, info) ?? src
            return FilmScan.embedIfNeeded(out, src: src, wm: wm)
        case .phoneHassel:
            let out = PhoneMark.hassel(src, wm, info) ?? src
            return FilmScan.embedIfNeeded(out, src: src, wm: wm)
        case .dateStamp:
            return FilmScan.embedIfNeeded(src, src: src, wm: wm, stampInfo: info)
        }
    }
}

enum PhoneMark {
    // MARK: 排字系统（全水印统一现代 SF Pro + 等宽数字参数 + 0KB 降半档 PingFang SC 中文级联）

    /// 主行字体：SF Pro Semibold/Bold + 降半档苹方
    static func modelFont(_ s: Double, _ base: PlatformFont.Weight = .semibold) -> CTFont {
        let w = TextWeights.current.model.ui(base)
        return familyFont(s, w, .model) ?? CustomFonts.systemModern(s, weight: w)
    }

    /// 参数行字体：SF Pro Regular + 等宽数字 + 降半档苹方（与 Semibold 主行形成利落字重层级）
    static func paramFont(_ s: Double) -> CTFont {
        let w = TextWeights.current.params.ui(.regular)
        if let custom = familyFont(s, w, .params) { return withTabularFigures(custom) }
        return CustomFonts.systemModern(s, weight: w, monospacedDigits: true)
    }

    /// 副行字体：SF Pro Regular + 降半档苹方
    static func subFont(_ s: Double, _ base: PlatformFont.Weight = .regular) -> CTFont {
        let w = TextWeights.current.rest.ui(base)
        return familyFont(s, w, .rest) ?? CustomFonts.systemModern(s, weight: w)
    }

    /// 默认使用原生全字重 SF Pro，零描边假粗
    static var paramFaux: Double { 0 }
    static var modelFaux: Double { 0 }

    struct Stack { var model = "", params = "", rest = "" }

    /// 优雅的无 EXIF 兜底：若用户开启机型但无 EXIF 机型，回退透传 CameraRecipe 胶片名；绝不留空行
    static func resolvedModel(_ info: WatermarkInfo, _ wm: Watermark) -> String {
        if !wm.textModel.isEmpty { return wm.textModel }
        guard wm.content.camera else { return "" }
        if !info.camera.isEmpty { return info.camera }
        if !info.film.isEmpty && info.film != "FILM" { return info.film }
        return "FilmEdit"
    }

    /// 双空格分隔的参数串（避免密集圆点）
    static func cleanParams(_ info: WatermarkInfo, _ wm: Watermark) -> String {
        if !wm.textParams.isEmpty { return wm.textParams }
        guard wm.content.params else { return "" }
        return [info.focal, info.aperture, info.shutter, info.isoText]
            .filter { !$0.isEmpty }
            .joined(separator: "  ")
    }

    static func stack(_ info: WatermarkInfo, _ wm: Watermark) -> Stack {
        let c = wm.content
        let f = info.fields(c)
        let model = resolvedModel(info, wm)
        let params = cleanParams(info, wm)
        let lens = (!wm.textLens.isEmpty && c.lens) ? wm.textLens : f.lens
        // 若机型已回退为胶片名，副行不重复展示同名胶片
        let filmSub = (c.film && f.film != model) ? f.film : ""
        let rest = [f.place, f.date, lens, f.gps, f.alt, filmSub, f.custom]
            .filter { !$0.isEmpty }
            .joined(separator: "  ")
        return Stack(model: model, params: params, rest: rest)
    }

    static func fitFont(_ text: String, _ make: (Double) -> CTFont, _ size: Double, _ maxW: Double) -> CTFont {
        guard maxW.isFinite, maxW > 0, !text.isEmpty else { return make(size) }
        let w0 = measure(text, make(size))
        return w0 > maxW ? make(size * maxW / w0) : make(size)
    }

    /// 从 bottom（最下面一行的基线）往上画三层；返回最上面那行字的顶边，给标定位用
    @discardableResult
    static func drawStack(_ ctx: CGContext, _ L: Stack, x: Double, bottom: Double, short: Double, anchor: Double, maxW: Double, wm: Watermark, scale: Double = 1) -> Double {
        let m = short * 0.027 * scale
        let p = m * 0.90
        let r = m * 0.76
        var y = bottom, top = bottom
        if !L.rest.isEmpty {
            drawLabel(ctx, L.rest, x: x, baseline: y, font: fitFont(L.rest, { subFont($0, .regular) }, r, maxW),
                      color: wm.colorSec?.cg ?? CGColor(gray: 1, alpha: 0.80), anchor: anchor)
            top = y - r * 0.75
            y -= r * 2.15
        }
        if !L.params.isEmpty {
            drawLabel(ctx, L.params, x: x, baseline: y, font: fitFont(L.params, paramFont, p, maxW),
                      color: wm.colorSec?.cg ?? CGColor(gray: 1, alpha: 0.92), anchor: anchor, faux: paramFaux)
            top = y - p * 0.75
            y -= p * 1.85
        }
        if !L.model.isEmpty {
            drawLabel(ctx, L.model, x: x, baseline: y, font: fitFont(L.model, { modelFont($0, .semibold) }, m, maxW),
                      color: wm.colorPri?.cg ?? CGColor(gray: 1, alpha: 0.98), anchor: anchor, faux: modelFaux)
            top = y - m * 0.75
        }
        return top
    }

    /// 在自上而下的 context 里把图正着画进 rect
    static func drawUpright(_ ctx: CGContext, _ img: CGImage, _ r: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: r.minX, y: r.maxY); ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
        ctx.restoreGState()
    }

    /// 图下方一块区域的平均亮度（0...1），用来定渐变的浓度
    static func luminance(_ img: CGImage, bottomFraction: Double) -> Double {
        let h = Double(img.height)
        let rect = CGRect(x: 0, y: (h * (1 - bottomFraction)).rounded(), width: Double(img.width), height: max(1, (h * bottomFraction).rounded()))
        guard let crop = img.cropping(to: rect) else { return 0.5 }
        var px = [UInt8](repeating: 0, count: 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return 0.5 }
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255
    }

    /// 统一解析底栏表面色与明暗状态，使信息条/哈苏底栏与外层画布材质（纯白/暖棉纸/炭黑/取色）自然融为一体
    private static func resolvedBarSurface(src: CGImage, wm: Watermark) -> (bg: CGColor, onDark: Bool) {
        if let custom = wm.colorBG {
            return (custom.cg, Palette.luminance(custom.simd) <= 0.55)
        }
        if wm.tone == .black {
            let bg = (wm.frameBG == .black || wm.frameBG == .darkBlur)
                ? CGColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 21.0 / 255.0, alpha: 1)
                : CGColor(srgbRed: 0.06, green: 0.06, blue: 0.065, alpha: 1)
            return (bg, true)
        }
        switch wm.frameBG {
        case .warmPaper:
            return (CGColor(srgbRed: 246.0 / 255.0, green: 242.0 / 255.0, blue: 234.0 / 255.0, alpha: 1), false)
        case .black, .darkBlur:
            return (CGColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 21.0 / 255.0, alpha: 1), true)
        case .color:
            let c = Palette.extract(src, count: 1).first.map { $0 + (SIMD3<Double>(repeating: 1) - $0) * 0.35 } ?? SIMD3(0.96, 0.95, 0.93)
            return (CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: 1), Palette.luminance(c) <= 0.55)
        case .white, .blur:
            return (CGColor(gray: 1, alpha: 1), false)
        }
    }

    // MARK: 1. 小米徕卡经典底栏（13 Ultra 黄金比例：标高 48%~52%、1~1.5px 细竖线高 1.05×Logo、三层视觉权重）

    static func bar(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let f = info.fields(wm.content)
        let model = resolvedModel(info, wm)
        let params = cleanParams(info, wm)
        let lens = (!wm.textLens.isEmpty && wm.content.lens) ? wm.textLens : f.lens
        let filmSub = (wm.content.film && f.film != model) ? f.film : ""
        let leftSub = [lens, f.place, f.date, filmSub, f.custom].filter { !$0.isEmpty }.joined(separator: "  ")
        var left = [model, leftSub].filter { !$0.isEmpty }
        let rightSub = [f.gps, f.alt].filter { !$0.isEmpty }.joined(separator: "  ")
        let right = [params, rightSub].filter { !$0.isEmpty }
        // 极端无 EXIF 兜底：若用户开关导致两栏均空，回退展示胶片名或默认标签
        if left.isEmpty && right.isEmpty {
            let fallback = (!info.film.isEmpty && info.film != "FILM") ? info.film : "FilmEdit"
            left = [fallback]
        }

        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let n = max(left.count, right.count, 1)
        let kind = LogoLibrary.resolve(wm.content, make: info.makeText, model: info.camera, style: wm.style)
        // 主行字号基准：画布短边的 2.6%~2.8%（取 2.7% 黄金值），保持原始大小写呼吸感
        let size = short * 0.027 * wm.textScale
        let lh = size * 1.58
        let bar = (lh * Double(n) + size * 2.15).rounded()
        let surface = resolvedBarSurface(src: src, wm: wm)
        let onDark = surface.onDark
        let bgColor = surface.bg
        let ink = wm.colorPri?.cg ?? (onDark ? CGColor(srgbRed: 0.961, green: 0.961, blue: 0.961, alpha: 1) : CGColor(srgbRed: 0.102, green: 0.102, blue: 0.102, alpha: 1)) // #F5F5F5 / #1A1A1A
        let soft = wm.colorSec?.cg ?? CGColor(gray: onDark ? 0.58 : 0.54, alpha: 1)
        let pad = max(size * 1.45, w * 0.044)
        let fw = src.width, fh = Int((h + bar).rounded())

        guard let pixels = FilmStripArt.render(width: fw, height: fh, { ctx in
            ctx.setFillColor(bgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h + bar))
            drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
            PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))

            let hasParamsRight = !params.isEmpty
            let rightMainSize = size * 0.92     // 参数行为主行的 88%~95%
            let subSize = size * 0.76           // 副行为主行的 75%~78%
            let logoH = bar * 0.50              // 经典 13 Ultra：标高锁定信息栏高度的 48%~52%
            let gap = max(size * 0.95, logoH * 0.42)
            let dividerW = min(1.5, max(1.0, short * 0.0012))

            func drawBlock(_ lines: [String], x: Double, anchor: Double, isParams: Bool, maxW: Double) {
                guard !lines.isEmpty else { return }
                let fonts: [CTFont] = lines.enumerated().map { (i, s) in
                    let first = i == 0
                    let make: (Double) -> CTFont = first
                        ? (isParams ? paramFont : { modelFont($0, .semibold) })
                        : { subFont($0, .regular) }
                    let sSize = first ? (isParams ? rightMainSize : size) : subSize
                    return fitFont(s, make, sSize, maxW)
                }
                let caps = fonts.map { Double(CTFontGetCapHeight($0)) }
                let lineGap = size * 0.52
                let totalVisualH = caps.reduce(0, +) + lineGap * Double(max(0, lines.count - 1))
                var capTop = (h + bar / 2) - totalVisualH / 2
                for (i, s) in lines.enumerated() {
                    let first = i == 0
                    let baseline = capTop + caps[i]
                    drawLabel(ctx, s, x: x, baseline: baseline, font: fonts[i],
                              color: first ? ink : soft, anchor: anchor,
                              faux: first ? (isParams ? paramFaux : modelFaux) : 0)
                    capTop = baseline + lineGap
                }
            }

            let rwRaw = right.enumerated().map { (i, s) -> Double in
                let f = i == 0 ? (hasParamsRight ? paramFont(rightMainSize) : modelFont(size, .semibold)) : subFont(subSize, .regular)
                return measure(s, f)
            }.max() ?? 0
            let maxRightTextW = w * 0.42
            let rw = min(maxRightTextW, rwRaw)
            let maxLogoW = w * 0.24
            let logoW = min(maxLogoW, kind?.width(h: logoH) ?? 0)
            let showDivider = (kind != nil && !right.isEmpty)
            let rightOccupied = rw + (kind != nil ? logoW + (showDivider ? gap : 0) : 0)
            let leftMax = max(1, w - 2 * pad - rightOccupied - size * 1.4)

            // 左块：原始大小写呼吸感（不粗暴全转大写）
            drawBlock(left, x: pad, anchor: 0, isParams: false, maxW: leftMax)

            // 右块：整块靠右、各行左对齐（更符合徕卡经典秩序感）
            if !right.isEmpty {
                drawBlock(right, x: w - pad - rw, anchor: 0, isParams: hasParamsRight, maxW: maxRightTextW)
            }

            // 品牌标与极细竖线（无右侧文字时绝不绘制悬空竖线）
            if let k = kind {
                let rx = w - pad - rw - (showDivider ? gap : 0)
                k.draw(ctx, x: rx, cy: h + bar / 2, h: logoH, onDark: onDark, anchor: 1, maxWidth: maxLogoW)
                if showDivider {
                    let divH = logoH * 1.05
                    ctx.setFillColor(soft)
                    ctx.fill(CGRect(x: rx + gap / 2 - dividerW / 2, y: h + bar / 2 - divH / 2, width: dividerW, height: divH))
                }
            }
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, fw, fh)
    }

    // MARK: 2. 小米徕卡中线（LEITZPHONE / 经典中线 HUD）

    static func leitz(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let c = wm.content
        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let custom = c.custom ? c.customText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let left = !custom.isEmpty ? custom : resolvedModel(info, wm)
        var dateLines: [String] = []
        if c.date {
            let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy.MM.dd"; let dStr = df.string(from: info.date)
            df.dateFormat = "HH.mm"; let tStr = df.string(from: info.date)
            dateLines = [dStr, tStr]
        }
        var midLines: [String] = []
        if c.gps, !info.gpsDMS.isEmpty {
            midLines = info.gpsDMS.split(separator: " ").map(String.init)
        } else {
            let filmSub = (c.film && info.film != left) ? info.film : ""
            midLines = [c.place ? info.place : "", c.alt ? info.altitude : "", filmSub].filter { !$0.isEmpty }
        }
        var l1 = "", l2 = ""
        if c.params {
            if !wm.textParams.isEmpty {
                l1 = wm.textParams
            } else {
                let sh = info.shutter.isEmpty ? "" : (info.shutter.hasSuffix("s") ? info.shutter : info.shutter + "s")
                l1 = [info.focal, info.isoText].filter { !$0.isEmpty }.joined(separator: "  ")
                l2 = [info.aperture, sh].filter { !$0.isEmpty }.joined(separator: "  ")
            }
        }
        if c.lens {
            let lens = wm.textLens.isEmpty ? info.lens : wm.textLens
            if !lens.isEmpty { midLines.append(lens) }
        }
        let lines = [l1, l2].filter { !$0.isEmpty }
        let kind = LogoLibrary.resolve(c, make: info.makeText, model: info.camera, style: wm.style)
        let effLeft = (left.isEmpty && dateLines.isEmpty && midLines.isEmpty && lines.isEmpty && kind == nil)
            ? ((!info.film.isEmpty && info.film != "FILM") ? info.film : "FilmEdit")
            : left

        let scale = wm.textScale
        let fl = short * 0.026 * scale
        let fp = fl * 0.92
        let lh = fp * 1.40, logoH = short * 0.056 * scale, gap = short * 0.022 * scale
        let margin = w * 0.068
        let pf0 = paramFont(fp)
        let rw0 = lines.map { measure($0, pf0) }.max() ?? 0
        let rk = rw0 > w * 0.34 ? (w * 0.34) / rw0 : 1
        let pfRight = rk < 1 ? paramFont(fp * rk) : pf0
        let rw = rw0 * rk
        let maxLogoW = w * 0.34
        let logoW = min(maxLogoW, kind?.width(h: logoH) ?? 0)
        let blockW = max(rw, logoW)
        let rx = w - margin - blockW
        let columnGap = short * 0.018
        let midMaxW = max(0, min(w * 0.30, 2 * (rx - columnGap - w / 2)))
        let mw0 = midLines.map { measure($0, subFont(fp * 0.85, .regular)) }.max() ?? 0
        let mk = (midMaxW > 0 && mw0 > midMaxW) ? (midMaxW / mw0) : 1
        let pfMid = mk < 1 ? subFont(fp * 0.85 * mk, .regular) : subFont(fp * 0.85, .regular)
        let mw = midMaxW > 0 ? (mw0 * mk) : 0
        let bottomCount = max(dateLines.count, midLines.count, lines.count)
        let hasTop = kind != nil || (!effLeft.isEmpty && bottomCount > 0)
        let topH = kind != nil ? logoH : fl * 1.2
        let blockH = (hasTop ? topH + (bottomCount > 0 ? gap : 0) : 0) + lh * Double(bottomCount)
        let preferredY = wm.leitzV == .top ? h * 0.16 : wm.leitzV == .bottom ? h * 0.84 : h * 0.5
        let edge = blockH / 2 + short * 0.035
        let midY = min(h - edge, max(edge, preferredY))
        let top = midY - blockH / 2
        let bottomTop = top + (hasTop ? topH + gap : 0)
        let white = wm.colorPri?.cg ?? CGColor(gray: 1, alpha: 0.96)
        let soft = wm.colorSec?.cg ?? CGColor(gray: 1, alpha: 0.72)

        guard let pixels = FilmStripArt.render(width: src.width, height: src.height, { ctx in
            drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
            PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))
            let shade = CGColor(gray: 0, alpha: 0.40)
            let clear = CGColor(gray: 0, alpha: 0)
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                         colors: [clear, shade, shade, clear] as CFArray, locations: [0, 0.3, 0.7, 1]) {
                let half = max(topH, blockH) / 2 + short * 0.075
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: midY - half),
                                       end: CGPoint(x: 0, y: midY + half), options: [])
            }
            ctx.setShadow(offset: .zero, blur: CGFloat(short * 0.005), color: CGColor(gray: 0, alpha: 0.28))
            if let k = kind {
                k.draw(ctx, x: rx + blockW / 2, cy: top + topH / 2, h: logoH, onDark: true, anchor: 0.5, maxWidth: maxLogoW)
            }
            let rightCap = Double(CTFontGetCapHeight(pfRight))
            var y = bottomTop
            for s in lines {
                drawLabel(ctx, s, x: rx + (blockW - rw) / 2, baseline: y + (lh + rightCap) / 2, font: pfRight, color: white, faux: paramFaux)
                y += lh
            }
            if !midLines.isEmpty && midMaxW > 0 {
                let midCap = Double(CTFontGetCapHeight(pfMid))
                var my = bottomTop
                for s in midLines {
                    drawLabel(ctx, s, x: w / 2 - mw / 2, baseline: my + (lh + midCap) / 2, font: pfMid, color: soft)
                    my += lh
                }
            }
            let leftColMax = max(fl * 4, (midLines.isEmpty || midMaxW <= 0 ? rx : w / 2 - mw / 2) - margin * 1.5)
            if !effLeft.isEmpty {
                let lf = fitFont(effLeft, { modelFont($0, .semibold) }, fl, leftColMax)
                let leftCenterY = (dateLines.isEmpty && kind == nil) ? midY : ((dateLines.isEmpty && midLines.isEmpty) ? midY : (top + topH / 2))
                drawLabel(ctx, effLeft, x: margin, baseline: leftCenterY + Double(CTFontGetCapHeight(lf)) / 2,
                          font: lf, color: white, faux: modelFaux)
            }
            if !dateLines.isEmpty {
                let dw0 = dateLines.map { measure($0, pf0) }.max() ?? 0
                let dk = dw0 > leftColMax ? leftColMax / dw0 : 1
                let pfDate = dk < 1 ? paramFont(fp * dk) : pf0
                let dateCap = Double(CTFontGetCapHeight(pfDate))
                var dy = bottomTop
                for s in dateLines {
                    drawLabel(ctx, s, x: margin, baseline: dy + (lh + dateCap) / 2, font: pfDate, color: soft, faux: paramFaux)
                    dy += lh
                }
            }
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, src.width, src.height)
    }

    // MARK: 3. 小米徕卡人文居中 / 黑金（支持白底/黑金 tone）

    static func center(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let kind = LogoLibrary.resolve(wm.content, make: info.makeText, model: info.camera, style: wm.style)
        let L = stack(info, wm)
        let isBlackGold = wm.tone == .black
        if isBlackGold {
            // 黑金独立底栏模式（对标 Leica Black Gold 111：真实 capHeight 光学垂直居中，无尾随死区）
            let scale = wm.textScale
            let m = short * 0.026 * scale
            let p = m * 0.90
            let r = m * 0.76
            let logoH = short * 0.044 * scale
            let padV = short * 0.036 * scale
            let maxW = w * 0.86
            let fModel = L.model.isEmpty ? nil : fitFont(L.model, { modelFont($0, .semibold) }, m, maxW)
            let fParams = L.params.isEmpty ? nil : fitFont(L.params, paramFont, p, maxW)
            let fRest = L.rest.isEmpty ? nil : fitFont(L.rest, { subFont($0, .regular) }, r, maxW)
            let hasTextAfterLogo = fModel != nil || fParams != nil || fRest != nil
            var contentH = 0.0
            if kind != nil { contentH += logoH + (hasTextAfterLogo ? m * 0.82 : 0) }
            if let fModel {
                contentH += Double(CTFontGetCapHeight(fModel)) + ((fParams != nil || fRest != nil) ? m * 0.65 : 0)
            }
            if let fParams {
                contentH += Double(CTFontGetCapHeight(fParams)) + (fRest != nil ? p * 0.62 : 0)
            }
            if let fRest { contentH += Double(CTFontGetCapHeight(fRest)) }
            let barH = max(short * 0.13, contentH + padV * 2).rounded()
            let fh = Int((h + barH).rounded())
            let bg = wm.colorBG?.cg ?? ((wm.frameBG == .black || wm.frameBG == .darkBlur)
                ? CGColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 21.0 / 255.0, alpha: 1)
                : CGColor(srgbRed: 0.055, green: 0.055, blue: 0.059, alpha: 1)) // #141415 / #0E0E0F
            let gold = wm.colorPri?.cg ?? CGColor(srgbRed: 0.847, green: 0.722, blue: 0.471, alpha: 1) // #D8B878
            let warmSoft = wm.colorSec?.cg ?? CGColor(srgbRed: 0.72, green: 0.67, blue: 0.56, alpha: 1)

            guard let pixels = FilmStripArt.render(width: src.width, height: fh, { ctx in
                ctx.setFillColor(bg)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h + barH))
                drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
                PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))
                var y = h + (barH - contentH) / 2
                if let k = kind {
                    k.draw(ctx, x: w / 2, cy: y + logoH / 2, h: logoH, onDark: true, anchor: 0.5, maxWidth: w * 0.50)
                    y += logoH + (hasTextAfterLogo ? m * 0.82 : 0)
                }
                if let fModel {
                    let capM = Double(CTFontGetCapHeight(fModel))
                    drawLabel(ctx, L.model, x: w / 2, baseline: y + capM, font: fModel, color: gold, anchor: 0.5, faux: modelFaux)
                    y += capM + ((fParams != nil || fRest != nil) ? m * 0.65 : 0)
                }
                if let fParams {
                    let capP = Double(CTFontGetCapHeight(fParams))
                    drawLabel(ctx, L.params, x: w / 2, baseline: y + capP, font: fParams, color: CGColor(srgbRed: 0.96, green: 0.95, blue: 0.92, alpha: 0.92), anchor: 0.5, faux: paramFaux)
                    y += capP + (fRest != nil ? p * 0.62 : 0)
                }
                if let fRest {
                    let capR = Double(CTFontGetCapHeight(fRest))
                    drawLabel(ctx, L.rest, x: w / 2, baseline: y + capR, font: fRest, color: warmSoft, anchor: 0.5)
                }
            }) else { return nil }
            return FilmArtRender.makeImage(pixels, src.width, fh)
        }

        // 人文居中叠印模式（底边轻渐变垫底）
        let lines = [L.model, L.params, L.rest].filter { !$0.isEmpty }
        return overlay(src, wm, info, maxAlpha: 0.22, bandFraction: 0.28, active: !lines.isEmpty || kind != nil) { ctx in
            let scale = wm.textScale
            let top = drawStack(ctx, L, x: w / 2, bottom: h - short * 0.052, short: short, anchor: 0.5, maxW: w * 0.86, wm: wm, scale: scale)
            if let k = kind {
                let lh2 = short * 0.048 * scale
                k.draw(ctx, x: w / 2, cy: top - short * 0.022 * scale - lh2 / 2, h: lh2, onDark: true, anchor: 0.5, maxWidth: w * 0.62)
            }
        }
    }

    // MARK: 4. 小米徕卡角落暗渐变叠印

    static func corner(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let w = Double(src.width), h = Double(src.height), short = min(w, h), long = max(w, h)
        let right = wm.corner == .right
        let kind = LogoLibrary.resolve(wm.content, make: info.makeText, model: info.camera, style: wm.style)
        let L = stack(info, wm)
        let active = !L.model.isEmpty || !L.params.isEmpty || !L.rest.isEmpty || kind != nil

        return overlay(src, wm, info, maxAlpha: 0.24, bandFraction: 0.26, active: active) { ctx in
            let pad = min(short * 0.08, max(short * 0.042, long * 0.032))
            let x = right ? w - pad : pad
            let bottom = h - pad
            let scale = wm.textScale
            let top = drawStack(ctx, L, x: x, bottom: bottom, short: short, anchor: right ? 1 : 0, maxW: w * 0.62, wm: wm, scale: scale)
            if let k = kind {
                let lh2 = short * 0.044 * scale
                k.draw(ctx, x: x, cy: top - short * 0.020 * scale - lh2 / 2, h: lh2, onDark: true, anchor: right ? 1 : 0, maxWidth: w * 0.44)
            }
        }
    }

    // MARK: 5. 哈苏极简底栏 / 叠印（Phocus 风格官方 H 标 + 双空格呼吸感参数）

    static func hassel(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let content = wm.content
        let model = resolvedModel(info, wm)
        let focal = info.focal35mm.isEmpty ? info.focal : info.focal35mm
        let values: [(String, String)] = [
            ("FL", focal),
            ("Aperture", info.aperture),
            ("Shutter", info.shutter),
            ("ISO", info.isoText.replacingOccurrences(of: "ISO", with: "").trimmingCharacters(in: .whitespaces))
        ]
        let params: String = {
            if !wm.textParams.isEmpty && content.params { return wm.textParams }
            guard content.params else { return "" }
            return values.filter { !$0.1.isEmpty }
                .map { "\($0.0) \($0.1)" }
                .joined(separator: "  ")
        }()
        let f = info.fields(content)
        let filmSub = (content.film && f.film != model) ? f.film : ""
        let rest = [f.place, f.date, wm.textLens.isEmpty ? f.lens : wm.textLens, f.gps, f.alt, filmSub, f.custom].filter { !$0.isEmpty }.joined(separator: "  ")
        let automaticLogo = content.logoID == "auto" || content.logoID.isEmpty
        let logo = automaticLogo ? nil : LogoLibrary.resolve(content, make: info.makeText, model: info.camera, style: wm.style)

        let w = Double(src.width), h = Double(src.height), short = min(w, h)
        let scale = wm.textScale
        let barMode = (wm.tone == .white)   // 默认白底极简底栏（切换黑底则为底边暗渐变叠印）
        if barMode {
            let m = short * 0.026 * scale
            let p = m * 0.88
            let r = m * 0.75
            let barH = max(short * 0.105, m * 3.8).rounded()
            let fh = Int((h + barH).rounded())
            let surface = resolvedBarSurface(src: src, wm: wm)
            let onDark = surface.onDark
            let bg = surface.bg
            let ink = wm.colorPri?.cg ?? (onDark ? CGColor(srgbRed: 0.961, green: 0.961, blue: 0.961, alpha: 1) : CGColor(srgbRed: 0.102, green: 0.102, blue: 0.102, alpha: 1))
            let soft = wm.colorSec?.cg ?? CGColor(gray: onDark ? 0.58 : 0.54, alpha: 1)
            let pad = max(short * 0.042, w * 0.04)

            guard let pixels = FilmStripArt.render(width: src.width, height: fh, { ctx in
                ctx.setFillColor(bg)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h + barH))
                drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
                PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))

                // 右侧：官方哈苏 H 徽标（高度锁定栏高 50%）
                let logoH = barH * 0.50
                var rightW = 0.0
                if automaticLogo {
                    rightW = LogoLibrary.drawHasselSymbol(ctx, x: w - pad, cy: h + barH / 2, height: logoH, color: ink, anchor: 1)
                } else if let logo {
                    rightW = logo.draw(ctx, x: w - pad, cy: h + barH / 2, h: logoH, onDark: onDark, anchor: 1, maxWidth: w * 0.24)
                }
                let textMaxW = max(m * 4, w - 2 * pad - rightW - m * 1.4)
                let subLine = [params, rest].filter { !$0.isEmpty }.joined(separator: "  ")
                let mf = model.isEmpty ? nil : fitFont(model, { modelFont($0, .semibold) }, m, textMaxW)
                let sf = subLine.isEmpty ? nil : fitFont(subLine, !params.isEmpty ? paramFont : { subFont($0, .regular) },
                                                         !params.isEmpty ? p : r, textMaxW)
                let capM = mf.map { Double(CTFontGetCapHeight($0)) } ?? 0
                let capS = sf.map { Double(CTFontGetCapHeight($0)) } ?? 0
                let lineGap = m * 0.50
                let totalH = capM + capS + ((mf != nil && sf != nil) ? lineGap : 0)
                let midY = h + barH / 2
                var capTop = midY - totalH / 2
                if let mf {
                    let baseM = capTop + capM
                    drawLabel(ctx, model, x: pad, baseline: baseM, font: mf, color: ink, anchor: 0, faux: modelFaux)
                    capTop = baseM + lineGap
                }
                if let sf {
                    let baseS = capTop + capS
                    drawLabel(ctx, subLine, x: pad, baseline: baseS, font: sf, color: soft, anchor: 0, faux: !params.isEmpty ? paramFaux : 0)
                }
            }) else { return nil }
            return FilmArtRender.makeImage(pixels, src.width, fh)
        }

        // 叠印模式（深色照片底边极轻渐变）
        let ink = wm.colorPri?.cg ?? CGColor(gray: 1, alpha: 0.96)
        let soft = wm.colorSec?.cg ?? CGColor(gray: 1, alpha: 0.72)
        return overlay(src, wm, info, maxAlpha: 0.22, bandFraction: 0.26, active: automaticLogo || logo != nil || !model.isEmpty || !params.isEmpty || !rest.isEmpty) { ctx in
            let center = w / 2
            var baseline = h - short * 0.056
            func line(_ text: String, size: Double, advance: Double, color: CGColor, font: (Double) -> CTFont, faux: Double = 0) {
                guard !text.isEmpty else { return }
                let f = fitFont(text, font, size, w * 0.86)
                drawLabel(ctx, text, x: center, baseline: baseline, font: f, color: color, anchor: 0.5, faux: faux)
                baseline -= short * advance
            }
            let m = short * 0.026 * scale
            line(rest, size: m * 0.76, advance: 0.032 * scale, color: soft, font: { subFont($0, .regular) })
            line(params, size: m * 0.88, advance: 0.036 * scale, color: soft, font: paramFont, faux: paramFaux)
            line(model, size: m, advance: 0.048 * scale, color: ink, font: { modelFont($0, .semibold) }, faux: modelFaux)
            let logoHeight = short * 0.042 * scale
            if automaticLogo {
                let gray: CGFloat = wm.logoTone == .black ? 0.08 : 0.98
                LogoLibrary.drawHasselSymbol(ctx, x: center, cy: baseline - logoHeight / 2, height: logoHeight,
                                             color: CGColor(gray: gray, alpha: 0.95), anchor: 0.5)
            } else if let logo {
                logo.draw(ctx, x: center, cy: baseline - logoHeight / 2, h: logoHeight, onDark: true, anchor: 0.5, maxWidth: w * 0.62)
            }
        }
    }

    /// 原图 + 极轻线性暗渐变垫底（仅覆盖文字带，不压暗主画面）+ draw
    private static func overlay(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo, maxAlpha: Double = 0.20, bandFraction: Double = 0.24, active: Bool, _ draw: (CGContext) -> Void) -> CGImage? {
        guard active else { return wm.frameStamp ? DateStamp.apply(src, wm, info) : src }
        let w = Double(src.width), h = Double(src.height)
        let gh = min(h, min(w, h) * bandFraction * max(1, wm.textScale))
        let lum = luminance(src, bottomFraction: min(0.24, bandFraction))
        let alpha = min(0.64, maxAlpha * (0.5 + 2.2 * lum))
        guard let pixels = FilmStripArt.render(width: src.width, height: src.height, { ctx in
            drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
            PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: CGFloat(alpha))] as CFArray,
                                  locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h - gh), end: CGPoint(x: 0, y: h), options: [])
            }
            draw(ctx)
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, src.width, src.height)
    }
}
