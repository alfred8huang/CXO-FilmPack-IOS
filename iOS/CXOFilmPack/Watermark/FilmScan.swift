#if canImport(UIKit)
import UIKit
#endif
import CoreGraphics
import CoreText

// 真实扫描风格的片边：135 扫描（五种底色 + 富士 / 柯达）、120 扫描、博物馆印样纸卡。
// 几何按真实 135：s = 画面短边 / 24 = 1mm，片带 35mm、画面 24mm、片孔 2.1 × 2.8mm、间距 4.75mm，
// 印字在片孔外侧、紧贴片带边缘。印字只用英文和数字（中文只出现在纸卡标题）。

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * unit() }
}

enum FilmScan {
    struct RGB {
        let r: Double, g: Double, b: Double
        init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
        func cg(_ a: Double = 1) -> CGColor { CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
        func plus(_ o: RGB) -> RGB { RGB(min(255, r + o.r), min(255, g + o.g), min(255, b + o.b)) }
    }

    struct Look {
        let base: RGB, lift: RGB, hole: RGB, rim: RGB, rimK: Double, text: RGB
        var stripes: [(RGB, Double, Double)] = []        // 颜色、离边缘 mm、线宽 mm
    }

    static func look(_ b: FilmBase) -> Look {
        switch b {
        case .olive:
            return Look(base: RGB(96, 90, 58), lift: RGB(58, 52, 34), hole: RGB(14, 14, 15), rim: RGB(255, 168, 92), rimK: 0.45, text: RGB(252, 224, 168))
        case .teal:
            return Look(base: RGB(26, 40, 42), lift: RGB(16, 24, 26), hole: RGB(246, 242, 232), rim: RGB(255, 158, 86), rimK: 0.16, text: RGB(244, 214, 158))
        case .black:
            // 黑白胶片（Tri-X / HP5）：中性暖银白边字 + 冷白片孔背光
            return Look(base: RGB(14, 13, 13), lift: RGB(10, 10, 9), hole: RGB(250, 248, 244), rim: RGB(236, 236, 232), rimK: 0.22, text: RGB(228, 224, 214))
        case .kodak:
            return Look(base: RGB(90, 42, 16), lift: RGB(44, 20, 6), hole: RGB(252, 246, 236), rim: RGB(255, 126, 36), rimK: 0.85, text: RGB(252, 194, 58))
        case .fuji:
            return Look(base: RGB(80, 49, 21), lift: RGB(40, 25, 8), hole: RGB(252, 248, 240), rim: RGB(255, 154, 58), rimK: 0.72, text: RGB(248, 216, 102),
                        stripes: [(RGB(38, 148, 76), 3.9, 0.22), (RGB(198, 50, 42), 4.25, 0.22)])
        default:   // 橙色 C-41 片基（auto 在外面已经换成具体底色）
            return Look(base: RGB(76, 33, 14), lift: RGB(38, 17, 6), hole: RGB(252, 246, 236), rim: RGB(255, 118, 34), rimK: 0.92, text: RGB(242, 160, 64))
        }
    }

    /// 底色跟随胶卷类别：负片橙、黑白黑、正片橄榄、电影深青
    static func resolveBase(_ wm: Watermark, _ info: WatermarkInfo) -> FilmBase {
        guard wm.base == .auto else { return wm.base }
        switch info.category {
        case "黑白胶片": return .black
        case "正片", "直出正片": return .olive
        case "电影胶片": return .teal
        default: return .orange
        }
    }

    /// 片边上的印字：只留 ASCII（去掉中文），大写
    static func asciiLabel(_ s: String, fallback: String = "FILM") -> String {
        let t = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.isASCII })).uppercased()
            .trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? fallback : t
    }

    static func stripLabel(_ wm: Watermark, _ info: WatermarkInfo, allowCustom: Bool) -> String {
        if allowCustom, wm.content.custom {
            let c = asciiLabel(wm.content.customText, fallback: "")
            if !c.isEmpty { return c }
        }
        return asciiLabel(info.film)
    }

    // MARK: 入口

    static func scan135(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let scale = min(1.22, max(0.82, wm.textScale))
        let base = resolveBase(wm, info)
        guard let strip = strip135(src, base: base, label: stripLabel(wm, info, allowCustom: true),
                                   number: info.number, cutEnd: false, seed: UInt64(info.number),
                                   orientation: wm.orientation, category: info.category, textScale: scale, imprint: PhotoImprint(wm, info)) else { return nil }
        return embedIfNeeded(strip, src: src, wm: wm)
    }

    static func scan120(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let scale = min(1.22, max(0.85, wm.textScale))
        guard let strip = strip120(src, label: stripLabel(wm, info, allowCustom: true), number: info.number,
                                   seed: UInt64(info.number), orientation: wm.orientation, category: info.category, textScale: scale, imprint: PhotoImprint(wm, info)) else { return nil }
        return embedIfNeeded(strip, src: src, wm: wm)
    }

    /// 正交画布装裱包装器：当 wm.frameRatio != .original（或开启留白/偏心位移）时，将已渲染内容优雅居中/偏心嵌入目标比例背景画布
    static func embedIfNeeded(_ strip: CGImage, src: CGImage, wm: Watermark, stampInfo: WatermarkInfo? = nil) -> CGImage {
        let hasPad = wm.padT > 0 || wm.padB > 0 || wm.padL > 0 || wm.padR > 0
        let hasOffset = abs(wm.offsetX) > 0.001 || abs(wm.offsetY) > 0.001
        let needsBorder = wm.frameBG.isBlur || (!wm.style.isScan && (wm.radius > 0 || wm.frameStroke))
        guard wm.frameRatio != .original || hasPad || hasOffset || needsBorder else {
            if let stampInfo { return DateStamp.apply(src, wm, stampInfo) ?? src }
            return strip
        }

        let sw = Double(strip.width), sh = Double(strip.height)
        let padFactor = wm.frameRatio != .original ? 0.075 : ((hasOffset || needsBorder) && !hasPad ? 0.05 : 0.0)
        var cw = sw * (1 + padFactor * 2)
        var ch = sh * (1 + padFactor * 2)
        let baseLong = max(cw, ch)
        let pl = baseLong * 0.12 * wm.padL / 100
        let pr = baseLong * 0.12 * wm.padR / 100
        let pt = baseLong * 0.12 * wm.padT / 100
        let pb = baseLong * 0.12 * wm.padB / 100
        cw += pl + pr
        ch += pt + pb
        if let targetRatio = wm.frameRatio.value {
            if cw / ch < targetRatio { cw = ch * targetRatio } else { ch = cw / targetRatio }
        }
        cw = cw.rounded(); ch = ch.rounded()
        let long = max(cw, ch)
        // 画布只扩不缩，避免小数留白触发全图重采样。
        let dw = sw, dh = sh
        let baseDx = ((cw - dw + pl - pr) / 2).rounded()
        let baseDy = ((ch - dh + pt - pb) / 2).rounded()
        let clampedOffX = max(-1.0, min(1.0, wm.offsetX))
        let clampedOffY = max(-1.0, min(1.0, wm.offsetY))
        let slackLeft = max(0, baseDx), slackRight = max(0, cw - dw - baseDx)
        let slackTop = max(0, baseDy), slackBottom = max(0, ch - dh - baseDy)
        let dxOff = clampedOffX < 0 ? (slackLeft * clampedOffX).rounded() : (slackRight * clampedOffX).rounded()
        let dyOff = clampedOffY < 0 ? (slackTop * clampedOffY).rounded() : (slackBottom * clampedOffY).rounded()
        let dx = min(max(0, baseDx + dxOff), max(0, cw - dw))
        let dy = min(max(0, baseDy + dyOff), max(0, ch - dh))

        let bgColor: CGColor
        let onDark: Bool
        if let custom = wm.colorBG?.cg {
            bgColor = custom
            onDark = Palette.luminance(wm.colorBG!.simd) <= 0.55
        } else {
            switch wm.frameBG {
            case .white:
                bgColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                onDark = false
            case .warmPaper:
                // #F6F2EA 暖棉纸
                bgColor = CGColor(srgbRed: 246.0 / 255.0, green: 242.0 / 255.0, blue: 234.0 / 255.0, alpha: 1)
                onDark = false
            case .black:
                // #141415 炭黑
                bgColor = CGColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 21.0 / 255.0, alpha: 1)
                onDark = true
            case .color:
                let c = Palette.extract(src, count: 1).first.map { $0 + (SIMD3<Double>(repeating: 1) - $0) * 0.35 } ?? SIMD3(0.96, 0.95, 0.93)
                bgColor = CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: 1)
                onDark = Palette.luminance(c) <= 0.55
            case .blur:
                bgColor = CGColor(gray: 0.92, alpha: 1)
                onDark = false
            case .darkBlur:
                bgColor = CGColor(gray: 0.08, alpha: 1)
                onDark = true
            }
        }
        let blurred: CGImage? = wm.frameBG.isBlur ? FrameMark.blurBackground(src, canvasLong: long, sigma: wm.frameBlur.sigma) : nil
        let rect = CGRect(x: dx, y: dy, width: dw, height: dh)
        let rad = wm.style.isScan ? 0 : CGFloat(min(dw, dh) * 0.06 * wm.radius / 100)
        let cardPath = CGPath(roundedRect: rect, cornerWidth: rad, cornerHeight: rad, transform: nil)

        guard let pixels = FilmStripArt.render(width: Int(cw), height: Int(ch), { ctx in
            ctx.setFillColor(bgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            if let b = blurred {
                let bw = Double(b.width), bh = Double(b.height)
                let bs = max(cw / bw, ch / bh)
                PhoneMark.drawUpright(ctx, b, CGRect(x: (cw - bw * bs) / 2, y: (ch - bh * bs) / 2, width: bw * bs, height: bh * bs))
                if wm.frameBG == .darkBlur {
                    ctx.setFillColor(CGColor(gray: 0, alpha: 0.48))
                } else {
                    ctx.setFillColor(CGColor(gray: 1, alpha: 0.60))
                }
                ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            }
            if wm.frameShadow {
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -long * 0.008), blur: CGFloat(long * 0.030),
                              color: CGColor(gray: 0, alpha: onDark ? 0.58 : 0.24))
                ctx.addPath(cardPath)
                ctx.setFillColor(CGColor(gray: 0.15, alpha: 1))
                ctx.fillPath()
                ctx.restoreGState()
            }
            ctx.saveGState()
            if rad > 0 { ctx.addPath(cardPath); ctx.clip() }
            PhoneMark.drawUpright(ctx, strip, rect)
            if let stampInfo { PhotoImprint(wm, stampInfo).draw(ctx, in: rect) }
            ctx.restoreGState()
            if wm.frameStroke && !wm.style.isScan {
                let lw = max(1, long * 0.0014)
                ctx.setStrokeColor(wm.colorBorder?.cg ?? (onDark ? CGColor(gray: 1, alpha: 0.22) : CGColor(gray: 0.08, alpha: 0.16)))
                ctx.setLineWidth(CGFloat(lw))
                let o = rect.insetBy(dx: CGFloat(-lw / 2), dy: CGFloat(-lw / 2))
                ctx.addPath(CGPath(roundedRect: o, cornerWidth: rad + CGFloat(lw / 2), cornerHeight: rad + CGFloat(lw / 2), transform: nil))
                ctx.strokePath()
            }
        }), let out = FilmArtRender.makeImage(pixels, Int(cw), Int(ch)) else { return strip }
        return out
    }

    // Feather the clipped gate with narrow strokes. CGContext shadows allocate a full gate-sized mask.
    private static func innerEdge(_ ctx: CGContext, _ path: CGPath, blur: Double) {
        for step in stride(from: 6, through: 1, by: -1) {
            ctx.addPath(path)
            ctx.setLineWidth(max(1, blur * Double(step) * 0.5))
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.018 * Double(7 - step)))
            ctx.strokePath()
        }
    }

    // MARK: 135 片带

    private static func roundedPath(_ r: CGRect, _ rad: Double) -> CGPath {
        let k = min(rad, r.width / 2, r.height / 2)
        return CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil)
    }

    /// 印字的字号：让大写字高 = capMM 毫米
    private static func fontSize(cap: Double) -> Double {
        let ref = CustomFonts.filmRebateCondensed(100)
        return cap * 100 / CTFontGetCapHeight(ref)
    }

    private static func printFont(_ size: Double) -> CTFont {
        CustomFonts.filmRebateCondensed(size)
    }

    private static func frameMonoFont(_ size: Double) -> CTFont {
        CustomFonts.filmRebateMono(size, bold: true)
    }

    private static func processGlow(category: String, fallback: RGB) -> RGB {
        switch category {
        case "黑白胶片": return RGB(234, 232, 226)   // B&W 银灰白
        case "正片", "直出正片": return RGB(252, 200, 145) // E-6 暖肤金
        case "电影胶片": return RGB(248, 228, 190)   // ECN-2 奶白
        default: return fallback                   // C-41 琥珀橙
        }
    }

    private static func edgeLine(_ str: String, font: CTFont, kern: Double, ink: CGColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink]
        return CTLineCreateWithAttributedString(NSAttributedString(string: str, attributes: attrs))
    }

    private static func edgeWidth(_ str: String, size: Double, kern: Double, mono: Bool = false) -> Double {
        let f = mono ? frameMonoFont(size) : printFont(size)
        return CTLineGetTypographicBounds(edgeLine(str, font: f, kern: kern, ink: CGColor(gray: 0, alpha: 1)), nil, nil, nil)
    }

    /// 在自上而下的横向坐标里画一段光学曝光印字（施加 0.6px 轻微高斯柔化与工艺辉光），字高居中在 cy，超宽等比收窄
    @discardableResult
    private static func printText(_ ctx: CGContext, _ str: String, x: Double, cy: Double, size: Double, kern: Double,
                                  ink: CGColor, glow: CGColor, maxW: Double = .infinity, mono: Bool = false) -> Double {
        let w0 = edgeWidth(str, size: size, kern: kern, mono: mono)
        let k = (maxW.isFinite && w0 > maxW) ? maxW / w0 : 1
        let s = size * k, kn = kern * k
        let font = mono ? frameMonoFont(s) : printFont(s)
        let line = edgeLine(str, font: font, kern: kn, ink: ink)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.saveGState()
        // 外层按冲洗工艺区分的透光色彩辉光 + 内层 0.6px 柔和散射模拟潜影曝光
        ctx.setShadow(offset: .zero, blur: CGFloat(max(0.6, s * 0.24)), color: glow)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: cy + CTFontGetCapHeight(font) / 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 0.6, color: ink.copy(alpha: 0.35) ?? ink)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: cy + CTFontGetCapHeight(font) / 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return width
    }

    /// DX 条码：粗块，两种高度
    private static func dxBars(_ ctx: CGContext, x: Double, cy: Double, length: Double, h: Double, ink: CGColor, rng: inout SplitMix) {
        let u = h * 0.52
        var px = x
        ctx.setFillColor(ink)
        while px < x + length {
            let w = u * [1.0, 1.0, 2.0, 3.0][Int(rng.next() % 4)]
            let hh = h * (rng.next() % 2 == 0 ? 0.48 : 1.0)
            ctx.fill(CGRect(x: px, y: cy - hh / 2, width: w * 0.82, height: hh))
            px += w * 1.65
        }
    }

    /// 像素噪点：片带 / 纸上的颗粒，画面窗口里不加（同时兼容 8-bit 与 16-bit 广色域缓冲）
    static func addGrain(_ data: inout Data, w: Int, h: Int, skip: CGRect, amp: Double, seed: UInt64) {
        var rng = SplitMix(seed)
        // 片门有小数坐标，向外取整以保护最右列和最下行的部分覆盖像素。
        let window = skip.integral
        let x0 = Int(window.minX), x1 = Int(window.maxX), y0 = Int(window.minY), y1 = Int(window.maxY)
        let is16Bit = data.count >= w * h * 8
        data.withUnsafeMutableBytes { raw in
            if is16Bit {
                let p = raw.bindMemory(to: UInt16.self)
                let amp16 = amp * 257.0
                for y in 0..<h {
                    let inY = y >= y0 && y < y1
                    for x in 0..<w {
                        if inY && x >= x0 && x < x1 { continue }
                        let r = rng.next()
                        let a = Double(r & 0xFFFF) / 65535, b = Double((r >> 16) & 0xFFFF) / 65535
                        let n = (a + b - 1) * amp16
                        let i = (y * w + x) * 4
                        for c in 0..<3 { p[i + c] = UInt16(max(0, min(65535, Double(p[i + c]) + n))) }
                    }
                }
            } else {
                let p = raw.bindMemory(to: UInt8.self)
                for y in 0..<h {
                    let inY = y >= y0 && y < y1
                    for x in 0..<w {
                        if inY && x >= x0 && x < x1 { continue }
                        let r = rng.next()
                        let a = Double(r & 0xFFFF) / 65535, b = Double((r >> 16) & 0xFFFF) / 65535
                        let n = (a + b - 1) * amp
                        let i = (y * w + x) * 4
                        for c in 0..<3 { p[i + c] = UInt8(max(0, min(255, Double(p[i + c]) + n))) }
                    }
                }
            }
        }
    }

    static func strip135(_ src: CGImage, base: FilmBase, label: String, number: Int, cutEnd: Bool, seed: UInt64,
                         holeFill: RGB? = nil, rimScale: Double = 1, orientation: StripOrientation = .auto, category: String = "", textScale: Double = 1, imprint: PhotoImprint? = nil) -> CGImage? {
        var rng = SplitMix(seed)
        let pw = Double(src.width), ph = Double(src.height)
        let portrait: Bool = switch orientation {
        case .vertical: true
        case .horizontal: false
        case .auto: pw < ph
        }
        let W = portrait ? ph : pw, H = portrait ? pw : ph                 // 横向坐标里的画面宽高
        let s = min(W, H) / 24
        let top = 5.5 * s
        var gl = 1.0 * s, gr = 1.8 * s
        if rng.next() % 2 == 0 { swap(&gl, &gr) }
        let cw = W + gl + gr, ch = H + 2 * top
        let outW = portrait ? ch : cw, outH = portrait ? cw : ch
        let L = look(base)
        let T = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: cw)   // 横向 → 逆时针 90°（竖图用）
        let win = CGRect(x: gl, y: top, width: W, height: H)
        let finalWin = portrait ? CGRect(x: top, y: cw - gl - W, width: H, height: W) : win

        let glowRGB = processGlow(category: category, fallback: L.text)
        let ink = L.text.cg(0.92), glow = glowRGB.cg(0.42)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)

        guard var data = FilmStripArt.render(width: Int(outW.rounded()), height: Int(outH.rounded()), { ctx in
            if portrait { ctx.concatenate(T) }

            // 片基：中性底色 + 上下边缘背光透射 + 微妙的纵向密度漂移
            ctx.setFillColor(L.base.cg()); ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            if let g = CGGradient(colorsSpace: sRGB, colors: [L.base.plus(L.lift).cg(), L.base.cg()] as CFArray, locations: [0, 1]) {
                ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: 0, width: cw, height: 3.1 * s))
                ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: 3.1 * s), options: []); ctx.restoreGState()
                ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: ch - 3.1 * s, width: cw, height: 3.1 * s))
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: ch), end: CGPoint(x: 0, y: ch - 3.1 * s), options: []); ctx.restoreGState()
            }
            if let sheen = CGGradient(colorsSpace: sRGB, colors: [
                CGColor(srgbRed: 1, green: 0.96, blue: 0.88, alpha: 0.045),
                CGColor(srgbRed: 1, green: 0.96, blue: 0.88, alpha: 0),
                CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)] as CFArray, locations: [0, 0.55, 1]) {
                ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: 0), end: CGPoint(x: cw, y: ch), options: [])
            }

            // 富士的绿、红细条纹（先画，之后被片孔隔断）
            for (c, mm, wmm) in L.stripes {
                for y in [mm * s, ch - mm * s] {
                    ctx.setFillColor(c.cg(0.88)); ctx.fill(CGRect(x: 0, y: y - wmm * s / 2, width: cw, height: wmm * s))
                }
            }

            // 片孔：2.1 × 2.8mm，间距 4.75mm；背光光晕 + 冲压微内阴影与极细边缘线
            let hw = 2.1 * s, hh = 2.8 * s, pitch = 4.75 * s
            let off = cutEnd ? cw.truncatingRemainder(dividingBy: pitch) : rng.range(0, pitch)
            for rowY in [3.3 * s, ch - 3.3 * s] {
                var x = off - pitch
                while x < cw + pitch {
                    let jx = rng.range(-0.02, 0.02) * s, jy = rng.range(-0.02, 0.02) * s
                    let cx = x + rng.range(-0.008, 0.008) * pitch, cy = rowY + rng.range(-0.008, 0.008) * s
                    let r = CGRect(x: cx - hw / 2 + jx, y: cy - hh / 2 + jy, width: hw, height: hh)
                    let holePath = roundedPath(r, 0.42 * s)
                    ctx.saveGState()
                    ctx.setShadow(offset: .zero, blur: CGFloat(0.9 * s), color: L.rim.cg(min(1, 0.78 * L.rimK * rimScale)))
                    ctx.addPath(holePath); ctx.setFillColor((holeFill ?? L.hole).cg()); ctx.fillPath()
                    ctx.restoreGState()
                    // 冲压微内阴影 + 醋酸片基切口细边
                    ctx.saveGState()
                    ctx.addPath(holePath); ctx.clip()
                    if let ig = CGGradient(colorsSpace: sRGB, colors: [
                        CGColor(srgbRed: 0.12, green: 0.09, blue: 0.06, alpha: 0.28),
                        CGColor(srgbRed: 0.12, green: 0.09, blue: 0.06, alpha: 0)] as CFArray, locations: [0, 0.34]) {
                        ctx.drawLinearGradient(ig, start: CGPoint(x: r.minX, y: r.minY), end: CGPoint(x: r.minX, y: r.maxY), options: [])
                    }
                    ctx.restoreGState()
                    ctx.addPath(holePath)
                    ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.22))
                    ctx.setLineWidth(max(0.75, 0.055 * s))
                    ctx.strokePath()
                    x += pitch
                }
            }

            // 印字（片孔外侧）：片种名（自动限宽）、DX 条码、帧号；下边：帧号、「NNA ▷」、DX 条码 + 定格标
            let size = fontSize(cap: 1.15 * s * textScale)
            let tn = 0.10 * size, tl = 0.16 * size
            let ty = 0.95 * s, by = ch - 0.95 * s
            let labelMaxW = W * 0.46
            let xl = gl + 0.06 * W + printText(ctx, label, x: gl + 0.06 * W, cy: ty, size: size, kern: tl, ink: ink, glow: glow, maxW: labelMaxW)
            printText(ctx, String(number + 1), x: gl + 0.90 * W, cy: ty, size: size * 0.78, kern: tn, ink: ink, glow: glow, mono: true)
            let dxw = edgeWidth("DX", size: size, kern: tn)
            let blen = min(0.09 * W, gl + 0.87 * W - (xl + 2.4 * s) - dxw - 1.5 * s)
            if blen > 2.5 * s {
                dxBars(ctx, x: xl + 2.4 * s, cy: ty, length: blen, h: 0.92 * s, ink: ink, rng: &rng)
                printText(ctx, "DX", x: xl + 2.4 * s + blen + 1.4 * s, cy: ty, size: size, kern: tn, ink: ink, glow: glow)
            }
            printText(ctx, String(number), x: gl + 0.06 * W, cy: by, size: size * 0.78, kern: tn, ink: ink, glow: glow, mono: true)
            let xa = gl + 0.37 * W + printText(ctx, "\(number)A", x: gl + 0.37 * W, cy: by, size: size * 0.78, kern: tn, ink: ink, glow: glow, mono: true)
            let tri = CGMutablePath()
            tri.move(to: CGPoint(x: xa + 0.85 * s, y: by - 0.52 * s)); tri.addLine(to: CGPoint(x: xa + 0.85 * s, y: by + 0.52 * s))
            tri.addLine(to: CGPoint(x: xa + 1.85 * s, y: by)); tri.closeSubpath()
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: CGFloat(max(1.2, size * 0.18)), color: glow)
            ctx.addPath(tri); ctx.setStrokeColor(ink); ctx.setLineWidth(max(1, 0.075 * s)); ctx.strokePath()
            ctx.restoreGState()
            dxBars(ctx, x: gl + 0.61 * W, cy: by, length: 0.17 * W, h: 0.92 * s, ink: ink, rng: &rng)
            // 末端小方形定格标记
            let sq = 0.52 * s
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: CGFloat(max(1.2, size * 0.18)), color: glow)
            ctx.setFillColor(ink)
            ctx.fill(CGRect(x: gl + 0.90 * W, y: by - sq / 2, width: sq, height: sq))
            ctx.restoreGState()

            // 细微灰尘（克制）
            for _ in 0..<Int(cw * ch / (95 * s * s)) {
                let x = rng.range(0, cw), y = rng.range(0, ch), r = rng.range(0.018, 0.048) * s
                ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.78, blue: 0.67, alpha: CGFloat(rng.range(0.18, 0.45))))
                ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }

            // 画面窗口：片门外暗晕 + 正图 + 极淡片门内收暗边
            let winPath = roundedPath(win, 0.14 * s)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: CGFloat(0.7 * s), color: CGColor(gray: 0, alpha: 0.6))
            ctx.addPath(winPath); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(winPath); ctx.clip()
            ctx.saveGState()
            if portrait {
                ctx.concatenate(T.inverted())                // 回到最终坐标，把竖图正着画进去
                PhoneMark.drawUpright(ctx, src, finalWin)
            } else {
                PhoneMark.drawUpright(ctx, src, win)
            }
            imprint?.draw(ctx, in: portrait ? finalWin : win)
            ctx.restoreGState()
            innerEdge(ctx, winPath, blur: 0.32 * s)
            ctx.addPath(winPath); ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.72)); ctx.setLineWidth(max(1, 0.08 * s)); ctx.strokePath()
            ctx.restoreGState()
        }) else { return nil }
        addGrain(&data, w: Int(outW.rounded()), h: Int(outH.rounded()), skip: finalWin, amp: 4, seed: seed &+ 11)
        return FilmArtRender.makeImage(data, Int(outW.rounded()), Int(outH.rounded()))
    }

    // MARK: 120 片边：暖炭黑片基 + 轻微有机片门边缘 + 按胶片类别匹配的光学印字

    static func strip120(_ src: CGImage, label: String, number: Int, seed: UInt64,
                         orientation: StripOrientation = .auto, category: String = "", textScale: Double = 1, imprint: PhotoImprint? = nil) -> CGImage? {
        var rng = SplitMix(seed)
        let pw = Double(src.width), ph = Double(src.height)
        let portrait: Bool = switch orientation {
        case .vertical: true
        case .horizontal: false
        case .auto: pw < ph
        }
        let W = portrait ? ph : pw, H = portrait ? pw : ph
        var ml = 0.022 * W, mr = 0.048 * W
        if rng.next() % 2 == 0 { swap(&ml, &mr) }
        let mt = 0.056 * H, mb = 0.070 * H
        let cw = W + ml + mr, ch = H + mt + mb
        let outW = portrait ? ch : cw, outH = portrait ? cw : ch
        let T = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: cw)
        let win = CGRect(x: ml, y: mt, width: W, height: H)
        let finalWin = portrait ? CGRect(x: mt, y: cw - ml - W, width: H, height: W) : win
        // 按胶卷类别匹配真实 120 边字色与工艺透光辉光（C-41 琥珀橙 / E-6 暖肤金 / ECN-2 奶白 / B&W 银灰白）
        let textRGB: RGB = switch category {
        case "黑白胶片": RGB(234, 232, 226)
        case "正片", "直出正片": RGB(252, 200, 145)
        case "电影胶片": RGB(248, 228, 190)
        default: RGB(236, 174, 110)
        }
        let glowRGB = processGlow(category: category, fallback: textRGB)
        let ink = textRGB.cg(0.88), glow = glowRGB.cg(0.36)
        let size = fontSize(cap: min(0.0135 * W, 0.025 * H) * textScale)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)

        // 真实中画幅片夹微起伏边（非机械直角）
        func gatePath(_ r: CGRect, amp: Double) -> CGPath {
            var gRng = SplitMix(seed &+ 901)
            let step = max(8, max(r.width, r.height) / 44)
            let p = CGMutablePath()
            p.move(to: CGPoint(x: r.minX, y: r.minY))
            var t = 0.0
            while t < r.width { t = min(r.width, t + step); p.addLine(to: CGPoint(x: r.minX + t, y: r.minY + gRng.range(0, amp))) }
            t = 0
            while t < r.height { t = min(r.height, t + step); p.addLine(to: CGPoint(x: r.maxX - gRng.range(0, amp), y: r.minY + t)) }
            t = r.width
            while t > 0 { t = max(0, t - step); p.addLine(to: CGPoint(x: r.minX + t, y: r.maxY - gRng.range(0, amp))) }
            t = r.height
            while t > 0 { t = max(0, t - step); p.addLine(to: CGPoint(x: r.minX + gRng.range(0, amp), y: r.minY + t)) }
            p.closeSubpath()
            return p
        }

        guard var data = FilmStripArt.render(width: Int(outW.rounded()), height: Int(outH.rounded()), { ctx in
            if portrait { ctx.concatenate(T) }
            // 暖炭黑片基 + 极淡扫描背光层次
            ctx.setFillColor(RGB(14, 13, 12).cg()); ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            if let g = CGGradient(colorsSpace: sRGB, colors: [
                RGB(24, 21, 18).cg(0.55), RGB(12, 11, 10).cg(0), RGB(22, 20, 17).cg(0.45)] as CFArray,
                locations: [0, 0.5, 1]) {
                ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: ch), options: [])
            }

            // 上边：两组帧号 + 细长进片箭头 + 中间小定格点
            let ty = mt / 2, by = ch - mb / 2
            let x1 = 0.145 * cw, x2 = (rng.next() % 2 == 0 ? 0.68 : 0.58) * cw
            for (idx, x) in [x1, x2].enumerated() {
                let nStr = String(idx == 0 ? number : number + 1)
                let wdt = printText(ctx, nStr, x: x, cy: ty, size: size * 0.78, kern: 0.1 * size, ink: ink, glow: glow, mono: true)
                let ax = x + wdt + 0.75 * size, len = 0.085 * cw
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: CGFloat(max(1.2, size * 0.2)), color: glow)
                ctx.setStrokeColor(ink); ctx.setLineWidth(max(1, size * 0.065))
                ctx.move(to: CGPoint(x: ax, y: ty)); ctx.addLine(to: CGPoint(x: ax + len, y: ty)); ctx.strokePath()
                let head = CGMutablePath()
                head.move(to: CGPoint(x: ax + len + size * 0.85, y: ty))
                head.addLine(to: CGPoint(x: ax + len, y: ty - size * 0.26)); head.addLine(to: CGPoint(x: ax + len, y: ty + size * 0.26))
                head.closeSubpath()
                ctx.addPath(head); ctx.setFillColor(ink); ctx.fillPath()
                ctx.restoreGState()
            }
            // 下边：乳剂号 + 片种名（居中偏左，自动限宽）+ SAFETY FILM + 边缘半露的下一帧号
            let batchW = printText(ctx, String(4400 + number % 100), x: 0.08 * cw, cy: by, size: size, kern: 0.1 * size, ink: ink, glow: glow)
            let labelX = max(0.24 * cw, 0.08 * cw + batchW + size * 2.2)
            let safetyStr = "SAFETY FILM"
            let safetyW = edgeWidth(safetyStr, size: size * 0.86, kern: 0.12 * size)
            let rightEdge = 0.91 * cw
            let labelMaxW = max(size * 4, rightEdge - safetyW - labelX - size * 2.5)
            let lw = printText(ctx, label, x: labelX, cy: by, size: size, kern: 0.14 * size, ink: ink, glow: glow, maxW: labelMaxW)
            if labelX + lw + size * 2.2 + safetyW < rightEdge {
                printText(ctx, safetyStr, x: rightEdge - safetyW, cy: by, size: size * 0.86, kern: 0.12 * size,
                          ink: textRGB.cg(0.68), glow: glow)
            }
            printText(ctx, String(number + 1), x: cw - size * 0.32, cy: by, size: size, kern: 0.1 * size,
                      ink: textRGB.cg(0.72), glow: glow)

            // 有机片门窗口 + 柔和内收暗边
            let edge = gatePath(win, amp: 0.0014 * min(W, H))
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: CGFloat(0.006 * W), color: CGColor(gray: 0, alpha: 0.55))
            ctx.addPath(edge); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(edge); ctx.clip()
            ctx.saveGState()
            if portrait {
                ctx.concatenate(T.inverted())
                PhoneMark.drawUpright(ctx, src, finalWin)
            } else {
                PhoneMark.drawUpright(ctx, src, win)
            }
            imprint?.draw(ctx, in: portrait ? finalWin : win)
            ctx.restoreGState()
            innerEdge(ctx, edge, blur: 0.004 * min(W, H))
            ctx.addPath(edge); ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.88)); ctx.setLineWidth(max(1, 0.0015 * W)); ctx.strokePath()
            ctx.restoreGState()
        }) else { return nil }
        addGrain(&data, w: Int(outW.rounded()), h: Int(outH.rounded()), skip: finalWin, amp: 3.5, seed: seed &+ 5)
        return FilmArtRender.makeImage(data, Int(outW.rounded()), Int(outH.rounded()))
    }
}
