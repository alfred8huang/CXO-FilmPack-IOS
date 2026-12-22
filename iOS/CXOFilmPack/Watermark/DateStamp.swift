#if canImport(UIKit)
import UIKit
#endif
import CoreGraphics

// 石英光学日期戳：支持经典胶片背盖短年份格式（如 '26  12  18），
// 优先 DSEG7 Classic 字体，否则使用精修斜切 7 段数码管矢量兜底；
// 采用双层线性光晕叠加（底层 #FF4500 大半径柔光晕 + 顶层 #FF9E44 0.4px 柔边高亮暖芯）。

enum StampFont: String, CaseIterable, Identifiable, Codable {
    case digital = "数码", dots = "点阵", typewriter = "打字机"
    var id: String { rawValue }
}

/// 在照片窗口的正向坐标系内合成，避免为背盖再分配一张全尺寸图。
struct PhotoImprint {
    let text: String?
    let font: StampFont
    let vertical: Bool
    let inner: CGColor?
    let reserve: Double
    let leftReserve: Double

    init(_ wm: Watermark, _ info: WatermarkInfo) {
        text = wm.frameStamp || wm.style == .dateStamp ? info.stampText : nil
        font = wm.stampFont
        vertical = wm.stampVertical
        inner = wm.style.isFrame && wm.frameInner ? (wm.colorBorder?.cg ?? CGColor(gray: 1, alpha: 0.92)) : nil
        if wm.style == .frameOverlay, wm.overlayVertical, wm.overlayAlign != .right {
            leftReserve = 0.30 * wm.textScale
        } else if wm.style == .frameOverlay, wm.overlayV == .top, wm.overlayAlign == .left {
            leftReserve = 0.30 * wm.textScale
        } else {
            leftReserve = 0
        }
        switch wm.style {
        case .phoneCorner where wm.corner == .right, .phoneCenter where wm.tone != .black,
             .phoneHassel where wm.tone == .black, .phoneLeitz where wm.leitzV == .bottom:
            reserve = 0.21 * wm.textScale
        case .frameOverlay where wm.overlayV == .bottom || wm.overlayAlign == .corners || wm.overlayAlign == .spread:
            reserve = 0.26 * wm.textScale
        default: reserve = 0
        }
    }

    func draw(_ ctx: CGContext, in rect: CGRect) {
        guard text != nil || inner != nil else { return }
        let w = Double(rect.width), h = Double(rect.height), short = min(w, h)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: rect)
        ctx.translateBy(x: rect.minX, y: rect.minY)
        let inset = inner == nil ? 0 : (short * 0.035).rounded()
        if let inner {
            ctx.setStrokeColor(inner)
            ctx.setLineWidth(max(1, min(max(w, h) * 0.0018, short * 0.005)))
            ctx.stroke(CGRect(x: inset, y: inset, width: w - 2 * inset, height: h - 2 * inset))
        }
        if let text {
            if vertical { ctx.translateBy(x: short * leftReserve, y: 0) }
            DateStamp.draw(ctx, text, font: font, vertical: vertical, w: w,
                           h: vertical ? h : h - short * reserve, inset: inset, short: short)
        }
    }
}

enum DateStamp {
    static func apply(_ src: CGImage, _ wm: Watermark, _ info: WatermarkInfo) -> CGImage? {
        let w = Double(src.width), h = Double(src.height)
        guard let pixels = FilmStripArt.render(width: src.width, height: src.height, { ctx in
            PhoneMark.drawUpright(ctx, src, CGRect(x: 0, y: 0, width: w, height: h))
            PhotoImprint(wm, info).draw(ctx, in: CGRect(x: 0, y: 0, width: w, height: h))
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, src.width, src.height)
    }

    /// 画在照片 (0,0,w,h) 里。inset：内框占掉的边距
    static func draw(_ ctx: CGContext, _ text: String, font: StampFont, vertical: Bool, w: Double, h: Double, inset: Double, short: Double) {
        let weights = TextWeights.current
        defer { TextWeights.current = weights }
        TextWeights.current.tracking = 0
        let m = min(max(w, h) * 0.035, short * 0.08) + inset
        var size = short * 0.042
        let room = (vertical ? h : w) - 2 * m
        guard room > 0 else { return }
        size *= min(1, room / max(1, width(text, font, size)))
        let len = width(text, font, size)
        ctx.saveGState()
        if vertical {
            // 贴左边、从上往下读：顺时针转 90°，字头朝右
            ctx.translateBy(x: m, y: m)
            ctx.rotate(by: .pi / 2)
            glyphs(ctx, text, font, x: 0, baseline: 0, size: size, len: len)
        } else {
            glyphs(ctx, text, font, x: w - m - len, baseline: h - m, size: size, len: len)
        }
        ctx.restoreGState()
    }

    // 双层光学辉光色彩：底层 #FF4500（红橙散射光晕）+ 顶层 #FF9E44（石英高温暖芯）
    private static let bloomOuter = CGColor(srgbRed: 1.0, green: 0.271, blue: 0.0, alpha: 0.78)   // #FF4500
    private static let fillBase   = CGColor(srgbRed: 1.0, green: 0.36, blue: 0.06, alpha: 0.92)
    private static let coreHot    = CGColor(srgbRed: 1.0, green: 0.62, blue: 0.267, alpha: 0.92)  // #FF9E44

    private static func typeFont(_ size: Double) -> CTFont { withTabularFigures(ctFont("Courier-Bold", size * 1.3)) }

    private static func digitalFont(_ size: Double) -> CTFont? {
        CustomFonts.dseg7(size * 1.05, bold: true).map { withTabularFigures(withMonospaceFallback($0, bold: true)) }
    }

    static func width(_ text: String, _ font: StampFont, _ size: Double) -> Double {
        switch font {
        case .digital:
            if let f = digitalFont(size) { return measure(text, f) }
            return SevenSegment.width(text, height: size)
        case .typewriter: return measure(text, typeFont(size))
        case .dots:
            let p = size / 7
            return text.reduce(0.0) { $0 + advance($1, p) } - p
        }
    }

    private static func drawDualGlowLabel(_ ctx: CGContext, _ text: String, x: Double, baseline: Double, font: CTFont, size: Double) {
        // 加色混合在白底会消失，先以普通混合描出暖色底影。
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: size * 0.13, color: CGColor(gray: 0, alpha: 0.85))
        drawLabel(ctx, text, x: x, baseline: baseline, font: font, color: fillBase)
        ctx.restoreGState()
        // 底层 #FF4500 大半径柔光晕
        ctx.saveGState()
        ctx.setBlendMode(.screen)
        ctx.setShadow(offset: .zero, blur: CGFloat(size * 0.42), color: bloomOuter)
        drawLabel(ctx, text, x: x, baseline: baseline, font: font, color: fillBase)
        ctx.restoreGState()
        // 顶层 #FF9E44 0.4px 柔边高亮暖芯
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setShadow(offset: .zero, blur: CGFloat(max(0.4, size * 0.06)), color: coreHot)
        drawLabel(ctx, text, x: x, baseline: baseline, font: font, color: coreHot)
        ctx.restoreGState()
    }

    private static func glyphs(_ ctx: CGContext, _ text: String, _ font: StampFont, x: Double, baseline: Double, size: Double, len: Double) {
        switch font {
        case .digital:
            if let f = digitalFont(size) {
                drawDualGlowLabel(ctx, text, x: x, baseline: baseline, font: f, size: size)
            } else {
                SevenSegment.draw(ctx, text, right: x + len, baseline: baseline, height: size)
            }
        case .typewriter:
            drawDualGlowLabel(ctx, text, x: x, baseline: baseline, font: typeFont(size), size: size)
        case .dots:
            let p = size / 7, d = p * 0.82
            let path = CGMutablePath()
            var cx = x
            for ch in text {
                if let rows = dotMap[ch] {
                    for (r, row) in rows.enumerated() {
                        for (c, bit) in row.enumerated() where bit == "1" {
                            let px = cx + Double(c) * p + (p - d) / 2
                            let py = baseline - size + Double(r) * p + (p - d) / 2
                            path.addEllipse(in: CGRect(x: px, y: py, width: d, height: d))
                        }
                    }
                }
                cx += advance(ch, p)
            }
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: size * 0.13, color: CGColor(gray: 0, alpha: 0.85))
            ctx.addPath(path)
            ctx.setFillColor(fillBase); ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.setBlendMode(.screen)
            ctx.addPath(path)
            ctx.setShadow(offset: .zero, blur: CGFloat(size * 0.38), color: bloomOuter)
            ctx.setFillColor(fillBase); ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            ctx.addPath(path)
            ctx.setShadow(offset: .zero, blur: CGFloat(max(0.4, size * 0.05)), color: coreHot)
            ctx.setFillColor(coreHot); ctx.fillPath()
            ctx.restoreGState()
        }
    }

    private static func advance(_ c: Character, _ p: Double) -> Double {
        c == " " ? p * 3 : c == "'" ? p * 2 : p * 6
    }

    /// 5×7 点阵，从上到下
    private static let dotMap: [Character: [String]] = [
        "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
        "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
        "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
        "3": ["11111", "00010", "00100", "00010", "00001", "10001", "01110"],
        "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
        "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
        "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
        "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
        "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
        "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
        "'": ["1", "1", "0", "0", "0", "0", "0"],
    ]
}
