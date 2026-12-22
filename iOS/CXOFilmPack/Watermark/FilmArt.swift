import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// 水印 / 片边 / 索引图：从 CXO FilmPack iOS 版移植（同一套画法，PixelBuffer 换成 CGImage）。
// 胶片条的几何、齿孔和片边字比例参照 film-index-generator（MIT，Copyright (c) 2026 Judian99）。

enum FilmArtRender {
    /// 色彩管理与高色深渲染配置（支持 Display P3 / sRGB 及 8-bit / 16-bit 整数通道，贯通 10-bit HEIF 无截断导出）
    struct TargetProfile {
        let p3: Bool
        let sixteenBit: Bool

        var colorSpace: CGColorSpace {
            CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
                ?? CGColorSpace(name: CGColorSpace.sRGB)!
        }
        var bitsPerComponent: Int { sixteenBit ? 16 : 8 }
        var bytesPerPixel: Int { sixteenBit ? 8 : 4 }
        var bitmapInfo: CGBitmapInfo {
            if sixteenBit {
                return CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            }
            return CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        }

        static let defaultProfile = TargetProfile(p3: true, sixteenBit: false)
    }

    private static let threadProfileKey = "FilmEdit.FilmArtRender.TargetProfile"
    private static let threadAllocFailedKey = "FilmEdit.FilmArtRender.AllocFailed"

    static var currentProfile: TargetProfile {
        (Thread.current.threadDictionary[threadProfileKey] as? TargetProfile) ?? .defaultProfile
    }

    static var didFailAllocation: Bool {
        get { (Thread.current.threadDictionary[threadAllocFailedKey] as? Bool) ?? false }
        set { Thread.current.threadDictionary[threadAllocFailedKey] = newValue }
    }

    static func markAllocationFailed() {
        guard Thread.current.threadDictionary[threadProfileKey] != nil else { return }
        didFailAllocation = true
    }

    /// 线程隔离作用域：在当前渲染/导出线程内锁定目标色彩空间与位深，并重置分配失败标记
    static func withProfile<T>(p3: Bool, tenBit: Bool, _ body: () -> T) -> T {
        let dict = Thread.current.threadDictionary
        let previous = dict[threadProfileKey]
        let prevFailed = dict[threadAllocFailedKey]
        dict[threadProfileKey] = TargetProfile(p3: p3, sixteenBit: tenBit)
        dict[threadAllocFailedKey] = false
        defer {
            if let previous { dict[threadProfileKey] = previous }
            else { dict.removeObject(forKey: threadProfileKey) }
            if let prevFailed { dict[threadAllocFailedKey] = prevFailed }
            else { dict.removeObject(forKey: threadAllocFailedKey) }
        }
        return body()
    }

    static func makeImage(_ data: Data, _ w: Int, _ h: Int) -> CGImage? {
        let profile = currentProfile
        guard w > 0, h > 0, data.count == w * h * profile.bytesPerPixel,
              let provider = CGDataProvider(data: data as CFData) else {
            markAllocationFailed()
            return nil
        }
        let use16 = profile.sixteenBit
        let bpc = use16 ? 16 : 8
        let bpp = use16 ? 64 : 32
        let rowBytes = w * (use16 ? 8 : 4)
        let info: CGBitmapInfo = use16
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let img = CGImage(
            width: w,
            height: h,
            bitsPerComponent: bpc,
            bitsPerPixel: bpp,
            bytesPerRow: rowBytes,
            space: profile.colorSpace,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
        if img == nil { markAllocationFailed() }
        return img
    }
}

enum FilmArt {
    /// Single photo inside a film-strip frame (135 with sprocket holes, or a 120 rebate). Like real film, the strip
    /// runs horizontally (sprockets top and bottom) and a portrait photo is turned 90 degrees clockwise into it;
    /// only an explicit "竖排" keeps the strip vertical.
    static func framed(_ image: CGImage, is120: Bool, category: String, title: String, params: String = "", frame: Int,
                       orientation: StripOrientation = .auto) -> CGImage {
        let w = Double(image.width), h = Double(image.height)
        let portrait = w < h
        let landscape = orientation != .vertical   // strip runs horizontally; portrait photos are rotated into it
        let spec = FilmStripArt.Spec(is120: is120, slotW: max(w, h), slotH: min(w, h))
        let pad = (spec.slotW * 0.08).rounded()
        let lw = spec.stripWidth(frames: 1) + 2 * pad, lh = spec.stripH + 2 * pad
        let fw = Int((landscape ? lw : lh).rounded()), fh = Int((landscape ? lh : lw).rounded())
        guard let pixels = FilmStripArt.render(width: fw, height: fh, { ctx in
            ctx.setFillColor(FilmStripArt.paper)
            ctx.fill(CGRect(x: 0, y: 0, width: Double(fw), height: Double(fh)))
            if !landscape { ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: lw)) }
            FilmStripArt.drawStrip(ctx, spec: spec, x: pad, y: pad, process: .init(category: category), rowIndex: 0, centeredHoles: true,
                                frames: [.init(image: image, name: title, params: params, number: frame, rotate: portrait)])
        }) else { return image }
        return FilmArtRender.makeImage(pixels, fw, fh) ?? image
    }

    /// Lays the frames out as film strips (`columns` per strip) on paper, like a contact sheet. Portrait photos
    /// are turned sideways into the landscape window, as on a real contact sheet.
    /// 索引图选项（参照 film-index-generator 的侧栏）
    struct SheetOptions {
        var leader = true                       // 135 第一行带片头舌
        var edgeText = true                     // 模拟边字
        var holes = true                        // 模拟齿孔
        var paper: CGColor = FilmStripArt.paper
    }

    static func contactSheet(_ frames: [(image: CGImage, name: String, category: String, params: String, vertical: Bool, crop: SheetCrop)], is135: Bool,
                             columns: Int, cellEdge: Double, vertical: Bool = false, aspect: Double? = nil,
                             options: SheetOptions = SheetOptions()) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        let cols = max(1, columns)
        let spec = FilmStripArt.Spec(is120: !is135, slotW: cellEdge, slotH: (cellEdge / (aspect ?? (is135 ? 1.5 : 1))).rounded())
        let leader = options.leader && is135 && cols > 1
        // 分行：有片头时第一行少放一张（片头占一格）
        var rowsRanges: [Range<Int>] = []
        var start = 0
        while start < frames.count {
            let cap = (leader && rowsRanges.isEmpty) ? cols - 1 : cols
            rowsRanges.append(start..<min(start + cap, frames.count))
            start += cap
        }
        let rows = rowsRanges.count
        let margin = (cellEdge * 0.12).rounded(), rowGap = (cellEdge * 0.12).rounded()
        let sheetW = spec.stripWidth(frames: cols) + 2 * margin
        let sheetH = Double(rows) * spec.stripH + Double(rows - 1) * rowGap + 2 * margin
        let sw = Int(sheetW.rounded()), sh = Int(sheetH.rounded())
        let fw = vertical ? sh : sw, fh = vertical ? sw : sh        // vertical: the whole sheet is turned a quarter
        let slotLandscape = spec.slotW > spec.slotH * 1.02, slotPortrait = spec.slotH > spec.slotW * 1.02
        guard let pixels = FilmStripArt.render(width: fw, height: fh, { ctx in
            ctx.setFillColor(options.paper)
            ctx.fill(CGRect(x: 0, y: 0, width: Double(fw), height: Double(fh)))
            if vertical { ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: Double(sw))) }
            for (r, range) in rowsRanges.enumerated() {
                let row = frames[range]
                let items = row.enumerated().map { (k, f) -> FilmStripArt.Frame in
                    // 照片方向和格子不一致就转 90° 放进去（正方形格子不转）
                    let imgLandscape = f.image.width >= f.image.height
                    let rotate = !f.vertical && ((slotLandscape && !imgLandscape) || (slotPortrait && imgLandscape))
                    return .init(image: f.image, name: f.name, params: f.params, number: range.lowerBound + k + 1,
                                 rotate: rotate, crop: f.crop)
                }
                FilmStripArt.drawStrip(ctx, spec: spec, x: margin, y: margin + Double(r) * (spec.stripH + rowGap),
                                       process: .init(category: row.first?.category ?? ""), rowIndex: r, centeredHoles: false,
                                       frames: items, leader: leader && r == 0, edgeText: options.edgeText, holes: options.holes)
            }
        }) else { return nil }
        return FilmArtRender.makeImage(pixels, fw, fh)
    }
}

/// Film-strip artwork. The geometry, sprocket and edge-print proportions follow film-index-generator
/// (MIT, Copyright (c) 2026 Judian99; fork by ohsobrkn), re-implemented here with Core Graphics.
enum FilmStripArt {
    static let paper = CGColor(srgbRed: 0.94, green: 0.91, blue: 0.83, alpha: 1)
    private static let holeFill = CGColor(srgbRed: 0.957, green: 0.929, blue: 0.875, alpha: 1)   // #f4eddf

    struct Frame {
        let image: CGImage
        let name: String
        let params: String          // capture data, printed edge-style ("ISO 400  F/2.8  1/250")
        let number: Int
        let rotate: Bool            // portrait photo turned 90 degrees clockwise into a landscape window
        var crop = SheetCrop()      // contact sheet: the user's framing (pan / zoom) inside the window
    }

    /// Edge-print ink by development process (C-41 orange, B&W white, E-6 warm skin tone, ECN-2 cream).
    struct Process {
        var ink: CGColor, glow: CGColor
        let numberSuffix: Bool
        let presets135: [String], presets120: [String]
        init(category: String) {
            switch category {
            case "黑白胶片":
                ink = CGColor(srgbRed: 0.933, green: 0.933, blue: 0.91, alpha: 0.92); glow = CGColor(srgbRed: 0.94, green: 0.94, blue: 0.92, alpha: 0.35)
                numberSuffix = true
                presets135 = ["135-36", "SAFETY FILM", "DX 5063", "PANCHROMATIC", "135"]; presets120 = ["120", "SAFETY FILM", "PANCHROMATIC"]
            case "正片", "直出正片":
                ink = CGColor(srgbRed: 0.976, green: 0.765, blue: 0.58, alpha: 0.92); glow = CGColor(srgbRed: 0.976, green: 0.765, blue: 0.58, alpha: 0.4)
                numberSuffix = false
                presets135 = ["135-36", "E-6", "SAFETY FILM", "135"]; presets120 = ["120", "E-6"]
            case "电影胶片":
                ink = CGColor(srgbRed: 0.98, green: 0.90, blue: 0.745, alpha: 0.92); glow = CGColor(srgbRed: 0.98, green: 0.90, blue: 0.745, alpha: 0.35)
                numberSuffix = false
                presets135 = ["EASTMAN", "KEEP FILM 5219", "ECN-2", "SAFETY FILM"]; presets120 = ["EASTMAN", "ECN-2", "SAFETY FILM"]
            default:
                ink = CGColor(srgbRed: 1, green: 0.69, blue: 0.25, alpha: 0.92); glow = CGColor(srgbRed: 1, green: 0.667, blue: 0.235, alpha: 0.45)
                numberSuffix = true
                presets135 = ["135-36", "C-41", "DX 5063", "SAFETY FILM", "135"]; presets120 = ["120", "C-41", "SAFETY FILM"]
            }
        }
    }

    struct Spec {
        let is120: Bool
        let slotW: Double, slotH: Double
        let gap: Double, bandH: Double, sprocketH: Double, textH: Double, shift: Double
        let pitch: Double, holeW: Double, padX: Double

        init(is120: Bool, slotW: Double, slotH: Double) {
            self.is120 = is120; self.slotW = slotW; self.slotH = slotH
            if is120 {
                textH = (slotH * 0.044).rounded(); sprocketH = 0; shift = 0
                bandH = max(textH, (slotH * 0.02).rounded())
                padX = (slotH * 0.05).rounded(); gap = (slotH * 0.085).rounded()
                pitch = slotH * (4.75 / 56); holeW = slotH * (2.8 / 56)
            } else {
                let mm = slotH / 24                    // 135 画面高永远 24mm（XPan 也一样）
                let ref = mm * 36                      // 比例按标准 36mm 宽来算
                textH = (ref * 0.068).rounded(); sprocketH = (ref * 0.1).rounded()
                shift = min((ref * 0.022).rounded(), textH)
                bandH = max(sprocketH + textH - shift, (mm * (35 - 24) / 2).rounded())
                gap = mm * 2; padX = gap / 2
                pitch = mm * 4.75; holeW = (ref * 0.058).rounded()
            }
        }
        var stripH: Double { slotH + 2 * bandH }
        func stripWidth(frames n: Int) -> Double { Double(n) * slotW + Double(max(0, n - 1)) * gap + 2 * padX }
        var markPitch: Double { slotW + gap }
    }

    /// Runs `body` in a top-down (y grows downwards) color-managed context (Display P3/sRGB, 8-bit or 16-bit) and returns its pixels.
    static func render(width: Int, height: Int, _ body: (CGContext) -> Void) -> Data? {
        guard width > 0, height > 0, width <= Int.max / 8 / height else {
            FilmArtRender.markAllocationFailed()
            return nil
        }
        let profile = FilmArtRender.currentProfile
        let rowBytes = width * profile.bytesPerPixel
        let byteCount = rowBytes * height

        // 超过 64 MB 的大画布（如 48MP 16-bit 水印导出）走 mmap 虚拟内存映射防 OOM，映射失败直接返回 nil 拒绝退回堆内存
        var data: Data
        if byteCount >= 64 * 1024 * 1024 {
            guard let mapped = FileBackedBitmap.makeData(byteCount: byteCount) else {
                FilmArtRender.markAllocationFailed()
                return nil
            }
            data = mapped.data
        } else {
            data = Data(count: byteCount)
        }

        let ok: Bool = data.withUnsafeMutableBytes { p in
            guard let base = p.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: profile.bitsPerComponent,
                    bytesPerRow: rowBytes,
                    space: profile.colorSpace,
                    bitmapInfo: profile.bitmapInfo.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .high
            ctx.translateBy(x: 0, y: CGFloat(height)); ctx.scaleBy(x: 1, y: -1)     // top-down from here on
            body(ctx)
            return true
        }
        if !ok { FilmArtRender.markAllocationFailed() }
        return ok ? data : nil
    }

    private static func path(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: min(r, w / 2, h / 2), cornerHeight: min(r, w / 2, h / 2), transform: nil)
    }

    private static func gradient(_ stops: [(Double, CGColor)]) -> CGGradient? {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map { $0.1 } as CFArray, locations: stops.map { CGFloat($0.0) })
    }

    // MARK: strip

    static func drawStrip(_ ctx: CGContext, spec: Spec, x: Double, y: Double, process: Process, rowIndex: Int,
                          centeredHoles: Bool, frames: [Frame], leader: Bool = false, edgeText: Bool = true, holes: Bool = true) {
        // 片头舌占一格（照 film-index-generator：上半条裁掉，舌落在下半，S 形弧线升到全高）
        let leaderW = leader ? spec.markPitch : 0
        let stripW = spec.stripWidth(frames: frames.count) + leaderW, stripH = spec.stripH
        let radius = spec.is120 ? max(2, (spec.slotW * 0.004).rounded()) : max(6, (spec.slotW * 0.015).rounded())
        let cutY = y + (stripH * 0.48).rounded(), curveW = cutY - y, footX = x + leaderW
        let tongueR = min(radius * 3, stripH * 0.12)
        let strip: CGPath = {
            guard leader else { return path(x, y, stripW, stripH, radius) }
            let p = CGMutablePath(), xr = x + stripW
            p.move(to: CGPoint(x: x, y: cutY + tongueR))
            p.addArc(tangent1End: CGPoint(x: x, y: cutY), tangent2End: CGPoint(x: x + tongueR, y: cutY), radius: tongueR)
            p.addLine(to: CGPoint(x: footX - curveW, y: cutY))
            p.addCurve(to: CGPoint(x: footX, y: y), control1: CGPoint(x: footX - curveW * 0.5, y: cutY),
                       control2: CGPoint(x: footX - curveW * 0.5, y: y))
            p.addLine(to: CGPoint(x: xr - radius, y: y))
            p.addArc(tangent1End: CGPoint(x: xr, y: y), tangent2End: CGPoint(x: xr, y: y + stripH), radius: radius)
            p.addLine(to: CGPoint(x: xr, y: y + stripH - radius))
            p.addArc(tangent1End: CGPoint(x: xr, y: y + stripH), tangent2End: CGPoint(x: xr - radius, y: y + stripH), radius: radius)
            p.addLine(to: CGPoint(x: x + tongueR, y: y + stripH))
            p.addArc(tangent1End: CGPoint(x: x, y: y + stripH), tangent2End: CGPoint(x: x, y: y + stripH - tongueR), radius: tongueR)
            p.closeSubpath()
            return p
        }()

        // Drop shadow, then the dark base with a faint diagonal sheen.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -(spec.slotW * 0.018).rounded()), blur: (spec.slotW * 0.05).rounded(),
                      color: CGColor(srgbRed: 0.1, green: 0.08, blue: 0.05, alpha: 0.35))
        ctx.addPath(strip); ctx.setFillColor(CGColor(srgbRed: 0.075, green: 0.067, blue: 0.063, alpha: 1)); ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(strip); ctx.clip()
        func c(_ hex: UInt32, _ a: Double = 1) -> CGColor {
            CGColor(srgbRed: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, alpha: a)
        }
        if let g = gradient([(0, c(0x231e19)), (0.12, c(0x161311)), (0.5, c(0x191512)), (0.88, c(0x151210)), (1, c(0x241f1a))]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: y), end: CGPoint(x: 0, y: y + stripH), options: [])
        }
        let white = { (a: Double) in CGColor(srgbRed: 1, green: 0.98, blue: 0.92, alpha: a) }
        if let g = gradient([(0, white(0.05)), (0.35, white(0)), (0.8, white(0.025)), (1, white(0))]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: x, y: y), end: CGPoint(x: x + stripW * 0.55, y: y + stripH), options: [])
        }
        if leader {
            // 片头：装片时曝光成浓黑，边缘斜着过渡到未曝光片基
            ctx.addPath(strip); ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            let baseStart = x + leaderW * 0.55
            ctx.fill(CGRect(x: baseStart, y: y, width: footX + spec.padX - baseStart - spec.gap * 0.4, height: stripH))
            if let g = gradient([(0, CGColor(srgbRed: 0.016, green: 0.012, blue: 0.008, alpha: 0.97)),
                                 (0.62, CGColor(srgbRed: 0.02, green: 0.016, blue: 0.012, alpha: 0.94)),
                                 (0.85, CGColor(srgbRed: 0.03, green: 0.024, blue: 0.016, alpha: 0.5)),
                                 (1, CGColor(srgbRed: 0.04, green: 0.027, blue: 0.016, alpha: 0))]) {
                ctx.saveGState()
                ctx.clip(to: CGRect(x: x, y: y, width: leaderW * 1.1, height: stripH))
                ctx.drawLinearGradient(g, start: CGPoint(x: x, y: y + stripH), end: CGPoint(x: x + leaderW * 0.92, y: y + stripH * 0.65), options: [])
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()

        // Frames
        for (i, f) in frames.enumerated() {
            drawFrame(ctx, f, x: x + leaderW + spec.padX + Double(i) * spec.markPitch, y: y + spec.bandH, spec: spec)
        }

        // Sprockets (135 only)；片头那段上排没有孔
        if !spec.is120 && holes {
            ctx.saveGState()
            ctx.addPath(strip); ctx.clip()
            drawSprockets(ctx, spec: spec, x: x, zoneY: y + spec.textH - spec.shift, stripW: stripW, centered: centeredHoles,
                          skipBefore: leader ? footX : nil)
            drawSprockets(ctx, spec: spec, x: x, zoneY: y + stripH - spec.textH - spec.sprocketH + spec.shift, stripW: stripW, centered: centeredHoles)
            ctx.restoreGState()
        }

        // Edge print
        if edgeText {
            if spec.is120 { edgePrint120(ctx, spec: spec, x: x + leaderW, y: y, process: process, rowIndex: rowIndex, frames: frames) }
            else { edgePrint135(ctx, spec: spec, x: x + leaderW, y: y, process: process, rowIndex: rowIndex, frames: frames) }
        }

        ctx.addPath(strip)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.973, blue: 0.9, alpha: 0.07)); ctx.setLineWidth(1); ctx.strokePath()
    }

    private static func drawFrame(_ ctx: CGContext, _ f: Frame, x: Double, y: Double, spec: Spec) {
        let slot = CGRect(x: x, y: y, width: spec.slotW, height: spec.slotH)
        let radius = max(2, (spec.slotW * 0.008).rounded())
        ctx.saveGState()
        ctx.addPath(path(x, y, spec.slotW, spec.slotH, radius)); ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.105, alpha: 1)); ctx.fill(slot)
        let iw = Double(f.image.width), ih = Double(f.image.height)
        // Cover-fit; a rotated photo is turned 90 degrees clockwise first.
        let sw = f.rotate ? ih : iw, sh = f.rotate ? iw : ih
        let zoom = max(1, f.crop.zoom)
        let scale = max(spec.slotW / sw, spec.slotH / sh) * zoom
        let overflowX = max(0, (sw * scale - spec.slotW) / 2), overflowY = max(0, (sh * scale - spec.slotH) / 2)
        let panX = min(1, max(-1, f.crop.x)), panY = min(1, max(-1, f.crop.y))
        ctx.translateBy(x: slot.midX + panX * overflowX, y: slot.midY + panY * overflowY)
        if f.rotate { ctx.rotate(by: .pi / 2) }
        ctx.scaleBy(x: 1, y: -1)                                   // CGImage draws upright in a y-up space
        ctx.draw(f.image, in: CGRect(x: -iw * scale / 2, y: -ih * scale / 2, width: iw * scale, height: ih * scale))
        ctx.restoreGState()
        ctx.addPath(path(x + 0.5, y + 0.5, spec.slotW - 1, spec.slotH - 1, radius))
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.84, blue: 0.59, alpha: 0.1)); ctx.setLineWidth(1); ctx.strokePath()
    }

    private static func drawSprockets(_ ctx: CGContext, spec: Spec, x: Double, zoneY: Double, stripW: Double, centered: Bool,
                                      skipBefore: Double? = nil) {
        let holeH = (spec.sprocketH * 0.76).rounded()
        let holeY = zoneY + ((spec.sprocketH - holeH) / 2).rounded()
        let r = max(2, (spec.holeW * 0.28).rounded())
        let margin = (spec.slotW * 0.04).rounded()
        let count = centered ? max(1, Int((stripW / spec.pitch).rounded()))
                             : max(0, Int(((stripW - 2 * margin - spec.holeW) / spec.pitch).rounded(.down)) + 1)
        let startX = centered ? x + (stripW - (Double(count - 1) * spec.pitch + spec.holeW)) / 2 : x + margin
        for i in 0..<count {
            let hx = startX + Double(i) * spec.pitch
            if let s = skipBefore, hx + spec.holeW * 1.75 < s { continue }
            let hole = path(hx, holeY, spec.holeW, holeH, r)
            ctx.addPath(hole); ctx.setFillColor(holeFill); ctx.fillPath()
            ctx.saveGState()
            ctx.addPath(hole); ctx.clip()
            let dark = CGColor(srgbRed: 0.157, green: 0.118, blue: 0.07, alpha: 0.4)
            let clear = CGColor(srgbRed: 0.157, green: 0.118, blue: 0.07, alpha: 0)
            if let g = gradient([(0, dark), (0.35, clear), (1, CGColor(gray: 1, alpha: 0.25))]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: holeY), end: CGPoint(x: 0, y: holeY + holeH), options: [])
            }
            ctx.restoreGState()
        }
    }

    // MARK: edge print

    /// Edge print is a latent image exposed onto the film: a condensed, slightly tracked sans with a soft bloom.
    /// DIN Condensed (built into iOS) is close to the lettering Kodak and Fuji print on the rebate.
    private static func font(_ size: Double) -> CTFont { CTFontCreateWithName("DINCondensed-Bold" as CFString, CGFloat(size), nil) }

    private static func bloom(_ ctx: CGContext, _ size: Double, _ process: Process) {
        ctx.setShadow(offset: .zero, blur: CGFloat(max(1.5, size * 0.22)), color: process.glow)
    }

    /// Draws `s` with its cap height centred on `cy`; squeezed horizontally if wider than `maxWidth`.
    @discardableResult
    private static func text(_ ctx: CGContext, _ s: String, x: Double, cy: Double, size: Double, process: Process,
                             maxWidth: Double? = nil, rightAlign: Bool = false) -> Double {
        let f = font(size)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): f,
            NSAttributedString.Key(kCTKernAttributeName as String): size * 0.06,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): process.ink]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let squeeze = (maxWidth != nil && width > maxWidth!) ? maxWidth! / width : 1
        let drawn = width * squeeze
        ctx.saveGState()
        bloom(ctx, size, process)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)         // upright in the top-down space
        ctx.translateBy(x: rightAlign ? x - drawn : x, y: cy + CTFontGetCapHeight(f) / 2)
        ctx.scaleBy(x: squeeze, y: 1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return drawn
    }

    private static func measureEdge(_ s: String, size: Double) -> Double {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size),
            NSAttributedString.Key(kCTKernAttributeName as String): size * 0.06]
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs)), nil, nil, nil)
    }

    @discardableResult
    private static func arrow(_ ctx: CGContext, x: Double, cy: Double, size: Double, process: Process, pointsLeft: Bool = false) -> Double {
        let w = (size * 0.5).rounded(), h = (size * 0.56).rounded()
        ctx.saveGState(); bloom(ctx, size, process); ctx.setFillColor(process.ink)
        let tip = pointsLeft ? x : x + w, back = pointsLeft ? x + w : x
        ctx.move(to: CGPoint(x: back, y: cy - h / 2)); ctx.addLine(to: CGPoint(x: tip, y: cy))
        ctx.addLine(to: CGPoint(x: back, y: cy + h / 2)); ctx.closePath(); ctx.fillPath()
        ctx.restoreGState()
        return w
    }

    /// DX-style bar code: deterministic per frame, thin and thick bars.
    private static func barcode(_ ctx: CGContext, x: Double, width: Double, cy: Double, height: Double, seed: Int, process: Process) {
        ctx.saveGState(); bloom(ctx, height, process); ctx.setFillColor(process.ink)
        let unit = max(1, (height * 0.09).rounded())
        var bx = x, i = 0
        while bx < x + width {
            let r = Double((seed &* 2654435761 &+ i &* 40503) & 0xffff) / 65535
            let bw = unit * (r > 0.62 ? 2 : 1)
            if bx + bw > x + width { break }
            ctx.fill(CGRect(x: bx, y: cy - height / 2, width: bw, height: height))
            bx += bw + unit * (r < 0.3 ? 2 : 1)
            i += 1
        }
        ctx.restoreGState()
    }

    /// Upper rebate: stock name at the start of the frame, capture data right-aligned to the frame's end
    /// (alternating with the process markings on a contact sheet when both don't fit).
    /// Lower rebate: frame number, arrow and half-frame "A" number, a DX-style bar code and the frame marker.
    private static func edgePrint135(_ ctx: CGContext, spec: Spec, x: Double, y: Double, process: Process, rowIndex: Int, frames: [Frame]) {
        let regular = max(11, (spec.textH * 0.9).rounded())
        let small = max(7, (regular * 0.7).rounded())
        let topCY = y + (spec.textH * 0.4).rounded()
        let botCY = y + spec.stripH - (spec.textH * 0.4).rounded()
        let preset = process.presets135[rowIndex % process.presets135.count]
        for (i, f) in frames.enumerated() {
            let mx = x + spec.padX + Double(i) * spec.markPitch
            let name = f.name.uppercased()
            let start = mx + (spec.slotW * 0.02).rounded(), end = mx + spec.slotW - (spec.slotW * 0.02).rounded()
            let room = end - start
            // Name left, capture data right, never overlapping: shrink both uniformly (no squeezing) to keep
            // at least 1.5 em between them; drop the focal length first, and on a contact sheet fall back to
            // alternating name / data when it would get too small.
            var params = f.params
            func fit(_ p: String) -> Double {
                let need = measureEdge(name, size: regular) + measureEdge(p, size: regular) + regular * 1.5
                return min(1, room / need)
            }
            var scale = params.isEmpty ? 1 : fit(params)
            if scale < 0.85, params.hasSuffix("MM"), let cut = params.range(of: "  ", options: .backwards) {
                params = String(params[..<cut.lowerBound]); scale = fit(params)
            }
            if params.isEmpty {
                text(ctx, i % 2 == 0 || frames.count == 1 ? name : preset, x: start, cy: topCY, size: regular, process: process, maxWidth: room)
            } else if scale < 0.7 && frames.count > 1 {
                text(ctx, i % 2 == 0 ? name : params, x: start, cy: topCY, size: regular, process: process, maxWidth: room)
            } else {
                let size = (regular * max(scale, 0.55)).rounded()
                text(ctx, name, x: start, cy: topCY, size: size, process: process, maxWidth: room * 0.5)
                text(ctx, params, x: end, cy: topCY, size: size, process: process, maxWidth: room * 0.5 - regular, rightAlign: true)
            }

            text(ctx, "\(f.number)", x: start, cy: botCY, size: regular, process: process)
            var ax = mx + (spec.slotW * 0.36).rounded()
            ax += arrow(ctx, x: ax, cy: botCY, size: regular, process: process) + regular * 0.25
            let dw = text(ctx, "\(f.number)", x: ax, cy: botCY, size: regular, process: process)
            if process.numberSuffix { text(ctx, "A", x: ax + dw, cy: botCY - (regular - small) * 0.18, size: small, process: process) }
            barcode(ctx, x: mx + spec.slotW * 0.6, width: spec.slotW * 0.26, cy: botCY, height: regular * 0.62,
                    seed: f.number * 197 + rowIndex, process: process)
            ctx.saveGState()
            bloom(ctx, regular, process)
            ctx.setFillColor(process.ink)
            let sq = (regular * 0.34).rounded()
            ctx.fill(CGRect(x: end - sq, y: botCY - sq / 2, width: sq, height: sq))
            ctx.restoreGState()
        }
    }

    /// 120 has a single rebate band per side: stock name and capture data on top, arrow, frame number,
    /// process marking and bar code below.
    /// 120 roll film carries sparse markings: frame number and advance arrow above, stock name (and capture
    /// data when it fits) below. No DX bar code; that belongs to 135 cassettes.
    private static func edgePrint120(_ ctx: CGContext, spec: Spec, x: Double, y: Double, process: Process, rowIndex: Int, frames: [Frame]) {
        let regular = max(1, (spec.textH * 0.78).rounded())
        let topCY = y + (spec.textH * 0.52).rounded()
        let botCY = y + spec.stripH - spec.textH + (spec.textH * 0.52).rounded()
        for (i, f) in frames.enumerated() {
            let mx = x + spec.padX + Double(i) * spec.markPitch
            let start = mx + (spec.slotW * 0.04).rounded(), end = mx + spec.slotW - (spec.slotW * 0.04).rounded()
            let room = end - start
            let nw = text(ctx, "\(f.number)", x: start, cy: topCY, size: regular, process: process)
            arrow(ctx, x: start + nw + regular * 0.35, cy: topCY, size: regular, process: process, pointsLeft: true)
            let name = f.name.uppercased()
            if f.params.isEmpty || i % 2 == 1 && frames.count > 1 {
                text(ctx, i % 2 == 1 && !f.params.isEmpty ? f.params : name, x: start, cy: botCY, size: regular, process: process, maxWidth: room)
            } else {
                let need = measureEdge(name, size: regular) + measureEdge(f.params, size: regular) + regular * 1.5
                let size = (regular * max(0.55, min(1, room / need))).rounded()
                text(ctx, name, x: start, cy: botCY, size: size, process: process, maxWidth: room * 0.5)
                text(ctx, f.params, x: end, cy: botCY, size: size, process: process, maxWidth: room * 0.5 - regular, rightAlign: true)
            }
        }
    }

    // MARK: medium-format scan

    /// A single medium-format frame as it comes off a scanner: a wide, uneven, warm-black rebate with fine grain,
    /// a slightly irregular soft image edge, and sparse, dim edge markings (frame numbers with advance arrows on
    /// top; an emulsion code and the stock name below).
    static func scan120(_ image: CGImage, film: String, category: String, number: Int) -> CGImage? {
        let w = Double(image.width), h = Double(image.height), L = max(w, h)
        let left = (L * 0.022).rounded(), right = (L * 0.048).rounded(), top = (L * 0.045).rounded(), bottom = (L * 0.062).rounded()
        let cw = w + left + right, ch = h + top + bottom
        let fw = Int(cw), fh = Int(ch)
        var process = Process(category: category)
        process.ink = process.ink.copy(alpha: 0.7) ?? process.ink
        process.glow = process.glow.copy(alpha: 0.25) ?? process.glow

        func hash(_ a: Int, _ b: Int) -> Double {
            var v = UInt32(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663 ^ number &* 83492791)
            v ^= v >> 13; v = v &* 0x5bd1e995; v ^= v >> 15
            return Double(v & 0xffff) / 65535
        }
        guard var pixels = render(width: fw, height: fh, { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.055, green: 0.047, blue: 0.043, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))

            // Slightly irregular frame edge: the gate of the camera is never a perfect rectangle.
            let step = L / 48, amp = L * 0.0014
            let edge = CGMutablePath()
            var t = 0.0
            edge.move(to: CGPoint(x: left, y: top))
            while t < w { t = min(w, t + step); edge.addLine(to: CGPoint(x: left + t, y: top + amp * hash(Int(t), 1))) }
            t = 0
            while t < h { t = min(h, t + step); edge.addLine(to: CGPoint(x: left + w - amp * hash(Int(t), 2), y: top + t)) }
            t = w
            while t > 0 { t = max(0, t - step); edge.addLine(to: CGPoint(x: left + t, y: top + h - amp * hash(Int(t), 3))) }
            t = h
            while t > 0 { t = max(0, t - step); edge.addLine(to: CGPoint(x: left + amp * hash(Int(t), 4), y: top + t)) }
            edge.closeSubpath()

            ctx.saveGState()
            ctx.addPath(edge); ctx.clip()
            ctx.translateBy(x: left, y: top + h); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.restoreGState()
            // Soft inner falloff where the image meets the rebate.
            ctx.saveGState()
            ctx.addPath(edge); ctx.clip()
            ctx.setShadow(offset: .zero, blur: CGFloat(L * 0.004), color: CGColor(gray: 0, alpha: 0.85))
            ctx.addPath(edge); ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.9)); ctx.setLineWidth(CGFloat(L * 0.0015)); ctx.strokePath()
            ctx.restoreGState()

            // Edge markings, small and dim, each nudged a little off a perfect grid.
            let size = (top * 0.34).rounded()
            let tcy = top * 0.5 + (hash(7, 7) - 0.5) * size * 0.15
            for (k, (n, fx)) in [(number + 1, 0.15), (number, 0.74)].enumerated() {
                let tx = left + w * fx + (hash(k, 9) - 0.5) * size
                let nw = text(ctx, "\(n)", x: tx, cy: tcy, size: size, process: process)
                arrow(ctx, x: tx + nw + size * 0.6, cy: tcy, size: size * 1.15, process: process, pointsLeft: true)
            }
            let bcy = top + h + bottom * 0.5 + (hash(8, 8) - 0.5) * size * 0.15
            var code = 5381
            for u in film.unicodeScalars { code = (code &* 33 &+ Int(u.value)) & 0x7fffffff }
            text(ctx, "\(1000 + code % 9000)", x: left + w * 0.035, cy: bcy, size: size, process: process)
            let name = film.uppercased()
            let nameW = measureEdge(name, size: size)
            text(ctx, name, x: left + (w - min(nameW, w * 0.5)) / 2, cy: bcy, size: size, process: process, maxWidth: w * 0.5)
            text(ctx, "\(number + 1)", x: cw - size * 0.35, cy: bcy, size: size, process: process)   // next frame, cut off by the scan
        }) else { return nil }

        // Fine grain in the rebate only; the photograph keeps its own grain.
        pixels.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            let wide = FilmArtRender.currentProfile.sixteenBit
            let x0 = Int(left), x1 = Int(left + w), y0 = Int(top), y1 = Int(top + h)
            for y in 0..<fh {
                let inside = y >= y0 && y < y1
                var x = 0
                while x < fw {
                    if inside && x == x0 { x = x1; continue }
                    let o = (y * fw + x) * 4
                    var v = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263)
                    v = (v ^ (v >> 13)) &* 1274126177
                    let n = Int((v >> 24) & 15) - 7
                    for c in 0..<3 {
                        let i = o + c
                        if wide {
                            let val = buf.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
                            buf.storeBytes(of: UInt16(clamping: Int(val) + 257 * n), toByteOffset: 2 * i, as: UInt16.self)
                        } else {
                            buf[i] = UInt8(clamping: Int(buf[i]) + n)
                        }
                    }
                    x += 1
                }
            }
        }
        return FilmArtRender.makeImage(pixels, fw, fh)
    }
}

// MARK: - Watermarks

/// What a watermark can print: film, strength, capture data from EXIF.
struct WatermarkInfo: Sendable {
    var film = "", category = "", brand = "", strength = 100, number = 1
    var camera = "", lens = "", exposure = ""
    var focal35mm = ""
    var focal = "", aperture = "", shutter = "", isoText = "", gps = "", makeText = ""
    var altitude = ""   // 海拔（和速度，比如飞机上拍的）
    var speedKmh = 0.0
    var gpsDMS = ""     // 27°48'56"N 99°42'22"E（相框系列用）
    var place = ""      // 反查到的地名（PlaceNames 的缓存，没查到就空）
    var date = Date()
    var gearImage: CGImage? = nil   // 器材展台：当前模拟机身或胶卷筒透明抠图

    init(properties: [String: Any], film: String, category: String, brand: String = "", strength: Int, number: Int, gearImage: CGImage? = nil, fallbackDate: Date = Date()) {
        date = fallbackDate
        self.film = film; self.category = category; self.brand = brand; self.strength = strength; self.number = number; self.gearImage = gearImage
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        func trimmed(_ v: Double) -> String {
            let t = String(format: "%.1f", v)
            return t.hasSuffix(".0") ? String(t.dropLast(2)) : t
        }
        func positive(_ key: CFString) -> Double? {
            guard let n = exif[key as String] as? NSNumber, n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
            return n.doubleValue
        }
        let ratings = exif[kCGImagePropertyExifISOSpeedRatings as String]
        if let iso = (ratings as? [NSNumber])?.first ?? (ratings as? NSNumber),
           iso.doubleValue.isFinite, iso.intValue > 0 { isoText = "ISO \(iso.intValue)" }
        if let f = positive(kCGImagePropertyExifFNumber) { aperture = "f/" + trimmed(f) }
        if let t = positive(kCGImagePropertyExifExposureTime) {
            if t <= 0.5, (1 / t).isFinite {
                shutter = "1/" + String(format: "%.0f", 1 / t)
            } else if t > 0.5 {
                shutter = trimmed(t) + "s"
            }
        }
        if let mm = positive(kCGImagePropertyExifFocalLength) { focal = trimmed(mm) + "mm" }
        exposure = [isoText, aperture, shutter, focal].filter { !$0.isEmpty }.joined(separator: " · ")
        if let mm = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int, mm > 0 { focal35mm = "\(mm)mm" }
        if let g = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           let lat = g[kCGImagePropertyGPSLatitude as String] as? Double, let lon = g[kCGImagePropertyGPSLongitude as String] as? Double,
           abs(lat) <= 90, abs(lon) <= 180 {
            let la = (g[kCGImagePropertyGPSLatitudeRef as String] as? String) ?? "N"
            let lo = (g[kCGImagePropertyGPSLongitudeRef as String] as? String) ?? "E"
            gps = String(format: "%.4f°%@ %.4f°%@", abs(lat), la, abs(lon), lo)
            func dms(_ v: Double) -> String {
                let a = abs(v), d = Int(a), m = Int((a - Double(d)) * 60), s = Int(((a - Double(d)) * 60 - Double(m)) * 60)
                return String(format: "%d°%02d'%02d\"", d, m, s)
            }
            gpsDMS = dms(lat) + la + " " + dms(lon) + lo
            if let name = PlaceNames.shared.cached(lat: la == "S" ? -lat : lat, lon: lo == "W" ? -lon : lon) { place = name }
        }
        if let g = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any] {
            let nf = NumberFormatter()
            nf.locale = Locale(identifier: "en_US"); nf.numberStyle = .decimal
            nf.minimumFractionDigits = 1; nf.maximumFractionDigits = 1
            func num(_ v: Double) -> String { nf.string(from: NSNumber(value: v)) ?? String(format: "%.1f", v) }
            var parts: [String] = []
            if let a = (g[kCGImagePropertyGPSAltitude as String] as? NSNumber)?.doubleValue {
                let below = (g[kCGImagePropertyGPSAltitudeRef as String] as? NSNumber)?.intValue == 1
                parts.append("Altitude \(num(below ? -a : a)) m")
            }
            if let v = (g[kCGImagePropertyGPSSpeed as String] as? NSNumber)?.doubleValue {
                let ref = (g[kCGImagePropertyGPSSpeedRef as String] as? String) ?? "K"
                let kmh = ref == "M" ? v * 1.609344 : ref == "N" ? v * 1.852 : v
                speedKmh = kmh
                if kmh >= 1 { parts.append("Speed \(num(kmh)) km/h") }
            }
            altitude = parts.joined(separator: "  ")
        }
        let make = (tiff[kCGImagePropertyTIFFMake as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        makeText = make
        camera = EXIFCleaner.cleanCamera(make: make, model: model)
        let rawLens = exif[kCGImagePropertyExifLensModel as String] as? String ?? ""
        lens = EXIFCleaner.cleanLens(rawLens, camera: camera)
        if let text = (exif[kCGImagePropertyExifDateTimeOriginal as String] as? String)
            ?? (exif[kCGImagePropertyExifDateTimeDigitized as String] as? String)
            ?? (tiff[kCGImagePropertyTIFFDateTime as String] as? String) {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            if let d = f.date(from: text) { date = d }
        }
    }

    /// 参数，顺序固定：焦距 光圈 快门 ISO
    var paramsText: String { [focal, aperture, shutter, isoText].filter { !$0.isEmpty }.joined(separator: "  ") }
    var dateTimeText: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy.MM.dd HH:mm"
        return f.string(from: date)
    }

    /// Capture data in edge-print style: upper case, separated by double spaces.
    var edgeParams: String { exposure.replacingOccurrences(of: " · ", with: "  ").uppercased() }

    var dateText: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy.MM.dd"
        return f.string(from: date)
    }
    var stampText: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "''yy  MM  dd"
        return f.string(from: date)
    }
}

func ctFont(_ name: String, _ size: Double) -> CTFont { CTFontCreateWithName(name as CFString, CGFloat(size), nil) }

/// San Francisco (with automatic CJK fallback), optionally with tabular figures for numbers.
func uiFont(_ size: Double, _ weight: PlatformFont.Weight, digits: Bool = false) -> CTFont {
    (digits ? PlatformFont.monospacedDigitSystemFont(ofSize: CGFloat(size), weight: weight)
            : PlatformFont.systemFont(ofSize: CGFloat(size), weight: weight)) as CTFont
}

/// The orange LCD date imprinted by compact film cameras: slanted seven-segment digits with a red-orange bloom.
enum SevenSegment {
    /// 整串字的宽度（和 draw 的排法一致）
    static func width(_ text: String, height h: Double) -> Double {
        let w = h * 0.52, t = h * 0.13, gap = h * 0.2
        return text.reduce(0.0) { $0 + ($1 == " " ? w * 0.45 : $1 == "'" ? t * 2.2 : w + gap) } - gap
    }

    private static let map: [Character: String] = [
        "0": "abcdef", "1": "bc", "2": "abged", "3": "abgcd", "4": "fgbc",
        "5": "afgcd", "6": "afgedc", "7": "abc", "8": "abcdefg", "9": "abcdfg"]

    static func draw(_ ctx: CGContext, _ text: String, right: Double, baseline: Double, height h: Double) {
        let w = h * 0.52, t = h * 0.13, g = t * 0.22, gap = h * 0.2
        func advance(_ c: Character) -> Double { c == " " ? w * 0.45 : c == "'" ? t * 2.2 : w + gap }
        let total = text.reduce(0) { $0 + advance($1) } - gap
        var x0 = right - total
        let slant = 0.1
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x + (baseline - y) * slant, y: y) }
        func seg(_ x: Double, _ y: Double, _ sw: Double, _ sh: Double) {
            let horizontal = sw > sh, k = min(sw, sh) / 2
            if horizontal {   // pointed ends
                ctx.move(to: pt(x, y + k)); ctx.addLine(to: pt(x + k, y)); ctx.addLine(to: pt(x + sw - k, y))
                ctx.addLine(to: pt(x + sw, y + k)); ctx.addLine(to: pt(x + sw - k, y + sh)); ctx.addLine(to: pt(x + k, y + sh))
            } else {
                ctx.move(to: pt(x + k, y)); ctx.addLine(to: pt(x + sw, y + k)); ctx.addLine(to: pt(x + sw, y + sh - k))
                ctx.addLine(to: pt(x + k, y + sh)); ctx.addLine(to: pt(x, y + sh - k)); ctx.addLine(to: pt(x, y + k))
            }
            ctx.closePath()
        }
        let top = baseline - h, mid = baseline - h / 2
        for c in text {
            if c == "'" {
                seg(x0, top, t, h * 0.3)
            } else if let segs = map[c] {
                for s in segs {
                    switch s {
                    case "a": seg(x0 + g, top, w - 2 * g, t)
                    case "g": seg(x0 + g, mid - t / 2, w - 2 * g, t)
                    case "d": seg(x0 + g, baseline - t, w - 2 * g, t)
                    case "f": seg(x0, top + g, t, h / 2 - 2 * g)
                    case "b": seg(x0 + w - t, top + g, t, h / 2 - 2 * g)
                    case "e": seg(x0, mid + g, t, h / 2 - 2 * g)
                    case "c": seg(x0 + w - t, mid + g, t, h / 2 - 2 * g)
                    default: break
                    }
                }
            }
            x0 += advance(c)
        }
        let path = ctx.path
        if let path {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: h * 0.13, color: CGColor(gray: 0, alpha: 0.85))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0.36, blue: 0.06, alpha: 0.92))
            ctx.fillPath()
            ctx.restoreGState()
            ctx.addPath(path)
        }
        ctx.saveGState()
        // 底层 #FF4500 大半径光学柔光晕（模拟石英背盖穿透乳剂层散射）
        ctx.setBlendMode(.screen)
        ctx.setShadow(offset: .zero, blur: CGFloat(h * 0.42), color: CGColor(srgbRed: 1.0, green: 0.271, blue: 0.0, alpha: 0.78))
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.36, blue: 0.06, alpha: 0.92))
        ctx.fillPath()
        ctx.restoreGState()
        // 顶层 #FF9E44 带极轻柔边高亮暖芯
        if let path {
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            ctx.addPath(path)
            ctx.setShadow(offset: .zero, blur: CGFloat(max(0.4, h * 0.06)), color: CGColor(srgbRed: 1.0, green: 0.62, blue: 0.267, alpha: 0.92))
            ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.62, blue: 0.267, alpha: 0.88))
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

/// 生成带字距的富文本，且不对最后一个字符施加尾随 kern，避免 CoreText 测量宽度虚大导致居中偏左、右对齐内缩
func trackedAttributedString(_ text: String, attributes: [NSAttributedString.Key: Any], kern: Double) -> NSAttributedString {
    let mutable = NSMutableAttributedString(string: text, attributes: attributes)
    let length = text.dropLast().utf16.count
    if kern != 0, length > 0 {
        mutable.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: kern, range: NSRange(location: 0, length: length))
    }
    return mutable
}

func measure(_ s: String, _ font: CTFont) -> Double {
    let attrs: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font]
    let kern = CTFontGetSize(font) * TextWeights.current.tracking
    return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(trackedAttributedString(s, attributes: attrs, kern: kern)), nil, nil, nil)
}

/// Draws `s` with its baseline at `baseline` in a top-down context. `anchor`: 0 = left, 0.5 = centre, 1 = right of `x`.
func drawLabel(_ ctx: CGContext, _ s: String, x: Double, baseline: Double, font: CTFont, color: CGColor,
                       anchor: Double = 0, glow: CGColor? = nil, faux: Double = 0) {
    guard !s.isEmpty else { return }
    var attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
    let fx = max(faux, fauxAmount(font))      // 选了单一粗细的字体时，按粗细自动加
    if fx > 0 {   // 描边假粗：负数 = 填充 + 描边
        attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -fx
        attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = color
    }
    let kern = CTFontGetSize(font) * TextWeights.current.tracking
    let line = CTLineCreateWithAttributedString(trackedAttributedString(s, attributes: attrs, kern: kern))
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.saveGState()
    if let glow { ctx.setShadow(offset: .zero, blur: 3, color: glow) }
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = CGPoint(x: x - width * anchor, y: baseline)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

extension FilmArt {
    /// 保留给非新版路径兼容使用；所有 11 款现役水印均走 WatermarkLayouts.swift 中的 watermarked(_:wm:info:)
    static func watermarked(_ src: CGImage, style: WatermarkStyle, info: WatermarkInfo,
                            orientation: StripOrientation = .auto, textScale: Double = 1) -> CGImage {
        src
    }
}
