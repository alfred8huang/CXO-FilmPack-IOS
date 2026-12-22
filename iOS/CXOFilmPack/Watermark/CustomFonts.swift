import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// App 自带的轻量「4 性格」字体矩阵 + 0KB 中西文混排级联契约：
/// 1. 镜头刻度 / 工业机械无衬线：LG 1056 / F5.6 + Oxanium（级联降半档字重 PingFang SC）
/// 2. 画廊 / 杂志高反差衬线：Cormorant Garamond 优先，回退系统 New York 衬线（强制级联 Songti SC + 中文 +0.06em 字距 & -1.5% 基线）
/// 3. 胶片片边 / 暗房编码：DIN Condensed Bold + 等宽数字（级联降半档 PingFang SC）
/// 4. 石英光学日期戳：DSEG7 Classic 优先（无则由 DateStamp 精修 7 段数码管矢量兜底）
enum CustomFonts {
    /// 一个字重的文件：PostScript 名、字体家族、粗细（-1...1，和 UIFont.Weight 同一个尺度）
    struct Face { let name: String; let family: String; let weight: Double }

    private static let lock = NSLock()
    private static var cachedNames: [String]?
    private static var cachedFaces: [Face]?
    private static var extraDirectories: [URL] = []

    /// 用户导入字体的存放目录：Application Support/Fonts/
    static var userFontsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 供命令行测试探针或外部模块显式注册额外字体目录（例如 FilmEdit/Fonts）
    static func registerDirectory(_ dir: URL) {
        lock.lock()
        if !extraDirectories.contains(dir) {
            extraDirectories.append(dir)
        }
        cachedNames = nil
        cachedFaces = nil
        _ = scanLocked()
        lock.unlock()
    }

    private static func scanLocked() -> (names: [String], faces: [Face]) {
        if let n = cachedNames, let f = cachedFaces { return (n, f) }
        var urls: [URL] = []
        for ext in ["otf", "ttf"] {
            urls += Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: nil) ?? []
            urls += Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: "Fonts") ?? []
            urls += Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: "Assets/Fonts") ?? []
        }
        var searchDirs: [URL] = [userFontsDir] + extraDirectories
        // 避免重复扫描同一目录
        var seenDirs = Set<String>()
        searchDirs = searchDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }
        for dir in searchDirs {
            if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                let fonts = files
                    .filter { ["otf", "ttf"].contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                urls += fonts
            }
        }
        var outNames: [String] = []
        for url in urls {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            if let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] {
                for d in descs {
                    if let n = CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute) as? String, !outNames.contains(n) {
                        outNames.append(n)
                    }
                }
            }
        }
        var outFaces: [Face] = []
        for n in outNames {
            let d = CTFontDescriptorCreateWithNameAndSize(n as CFString, 12)
            let fam = CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute) as? String ?? n
            let traits = CTFontDescriptorCopyAttribute(d, kCTFontTraitsAttribute) as? [String: Any]
            let w = (traits?[kCTFontWeightTrait as String] as? NSNumber)?.doubleValue ?? 0
            outFaces.append(Face(name: n, family: fam, weight: w))
        }
        cachedNames = outNames
        cachedFaces = outFaces
        return (outNames, outFaces)
    }

    static var faces: [Face] {
        lock.lock(); defer { lock.unlock() }
        return scanLocked().faces
    }

    /// 字体家族（按放进来的顺序，不重复）
    static var families: [String] {
        var seen: [String] = []
        for f in faces where !seen.contains(f.family) { seen.append(f.family) }
        return seen
    }

    /// 家族里最接近这个粗细的那个文件；家族只有一个粗细时告诉调用方要描边假粗
    static func face(family: String, weight: Double) -> (name: String, single: Bool)? {
        let fs = faces.filter { $0.family == family }
        guard let best = fs.min(by: { abs($0.weight - weight) < abs($1.weight - weight) }) else { return nil }
        return (best.name, fs.count == 1)
    }

    /// 家族的常规体（按钮上显示用）
    static func regularName(_ family: String) -> String? { face(family: family, weight: 0)?.name }

    static var names: [String] {
        lock.lock(); defer { lock.unlock() }
        return scanLocked().names
    }

    /// 刷新字体缓存（导入新字体后自动调用）
    static func reload() {
        lock.lock()
        cachedNames = nil
        cachedFaces = nil
        _ = scanLocked()
        lock.unlock()
    }

    /// 导入 .ttf / .otf 字体文件到用户字体目录并立即注册，返回注册后的字体家族名
    @discardableResult
    static func importFont(from url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        guard ext == "ttf" || ext == "otf" else { return nil }
        let dest = userFontsDir.appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            return nil
        }
        CTFontManagerRegisterFontsForURL(dest as CFURL, .process, nil)
        guard let descs = CTFontManagerCreateFontDescriptorsFromURL(dest as CFURL) as? [CTFontDescriptor],
              let first = descs.first else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        let family = (CTFontDescriptorCopyAttribute(first, kCTFontFamilyNameAttribute) as? String)
            ?? (CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String)
            ?? dest.deletingPathExtension().lastPathComponent
        reload()
        return family
    }

    // MARK: - 0KB 中西文级联与等宽数字辅助

    /// 安全检测系统字体是否真实存在（避免 CTFontCreateWithName 静默替代）
    private static func systemFontIfAvailable(_ name: String, size: Double) -> CTFont? {
        let f = CTFontCreateWithName(name as CFString, CGFloat(size), nil)
        let ps = CTFontCopyPostScriptName(f) as String
        return ps.caseInsensitiveCompare(name) == .orderedSame ? f : nil
    }

    /// 按西文字重返回降半档的 PingFang SC PostScript 名称，消除汉字高笔画密度造成的墨团感：
    /// - Bold / Semibold / Heavy → PingFangSC-Medium
    /// - Medium → PingFangSC-Regular
    /// - Regular / Light → PingFangSC-Light
    static func halfStepDownPingFangName(for latinWeight: PlatformFont.Weight) -> String {
        if latinWeight.rawValue >= PlatformFont.Weight.semibold.rawValue {
            return "PingFangSC-Medium"
        } else if latinWeight.rawValue >= PlatformFont.Weight.medium.rawValue {
            return "PingFangSC-Regular"
        } else {
            return "PingFangSC-Light"
        }
    }

    /// 挂载降半档字重的 PingFang SC 级联回退（0 KB 包体增量）
    static func withPingFangHalfStepCascade(_ font: CTFont, latinWeight: PlatformFont.Weight) -> CTFont {
        let size = CTFontGetSize(font)
        let preferred = halfStepDownPingFangName(for: latinWeight)
        let candidates: [String]
        switch preferred {
        case "PingFangSC-Medium":
            candidates = ["PingFangSC-Medium", "PingFangSC-Regular", "PingFangSC-Light"]
        case "PingFangSC-Regular":
            candidates = ["PingFangSC-Regular", "PingFangSC-Light"]
        default:
            candidates = ["PingFangSC-Light", "PingFangSC-Regular"]
        }
        let fallbacks = candidates.compactMap { name -> CTFontDescriptor? in
            guard systemFontIfAvailable(name, size: Double(size)) != nil else { return nil }
            return CTFontDescriptorCreateWithNameAndSize(name as CFString, size)
        }
        guard !fallbacks.isEmpty else { return font }
        let desc = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: fallbacks] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, size, nil, desc)
    }

    /// 强制挂载 iOS 系统内置 Songti SC（宋体）级联回退（0 KB 包体增量）
    static func withSongtiCascade(_ font: CTFont, bold: Bool) -> CTFont {
        let size = CTFontGetSize(font)
        let candidates = bold
            ? ["STSongti-SC-Bold", "HiraMinProN-W6", "STSongti-SC-Regular"]
            : ["STSongti-SC-Regular", "HiraMinProN-W3", "STSongti-SC-Light"]
        let fallbacks = candidates.compactMap { name -> CTFontDescriptor? in
            guard systemFontIfAvailable(name, size: Double(size)) != nil else { return nil }
            return CTFontDescriptorCreateWithNameAndSize(name as CFString, size)
        }
        guard !fallbacks.isEmpty else { return font }
        let desc = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: fallbacks] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, size, nil, desc)
    }

    /// 判断 Unicode 标量是否属于中日韩（CJK）字符/全角标点区段
    static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)      // CJK Unified Ideographs
            || (0x3400...0x4DBF).contains(v)      // CJK Ext A
            || (0xF900...0xFAFF).contains(v)      // CJK Compatibility Ideographs
            || (0x3000...0x303F).contains(v)      // CJK Symbols & Punctuation
            || (0xFF00...0xFFEF).contains(v)      // Halfwidth & Fullwidth Forms
    }

    // MARK: - 性格 0：现代系统无衬线（SF Pro Display / Text，全水印统一默认主力）

    /// 现代极简系统无衬线（SF Pro Display / Text）：按需启用等宽数字 + 降半档 PingFang SC 中文级联，原生全字重零假粗
    static func systemModern(_ size: Double, weight: PlatformFont.Weight = .regular, monospacedDigits: Bool = false) -> CTFont {
        let base: CTFont = (monospacedDigits
            ? PlatformFont.monospacedDigitSystemFont(ofSize: CGFloat(size), weight: weight)
            : PlatformFont.systemFont(ofSize: CGFloat(size), weight: weight)) as CTFont
        let tabular = monospacedDigits ? withTabularFigures(base) : base
        return withPingFangHalfStepCascade(tabular, latinWeight: weight)
    }

    // MARK: - 性格 1：镜头刻度 / 工业机械无衬线

    /// 兼容旧调用：优先匹配 Leica / LG1056 / F5.6，挂载降半档 PingFang SC 级联
    static func leica(_ size: Double, bold: Bool) -> CTFont? {
        let lower = names.map { ($0, $0.lowercased()) }
        func heavy(_ s: String) -> Bool { s.contains("bold") || s.contains("semi") || s.contains("medium") || s.contains("heavy") }
        var pool = lower.filter { $0.1.contains("leica") }
        if pool.isEmpty { pool = lower.filter { $0.1.contains("lg1056") } }
        if pool.isEmpty { pool = lower.filter { $0.1.contains("f5.6") || $0.1.contains("f56") || $0.1.contains("f5_6") } }
        guard let pick = pool.first(where: { heavy($0.1) == bold })?.0 ?? pool.first?.0 else { return nil }
        let base = ctFont(pick, size)
        return withPingFangHalfStepCascade(base, latinWeight: bold ? .semibold : .regular)
    }

    /// 性格 1A — 镜头刻度几何字体：优先 `LG1056-Regular` / `F5.6-Regular`，无匹配时回退 `Oxanium` / 系统几何无衬线；挂载降半档 PingFang SC 级联
    static func leicaGeometric(_ size: Double, bold: Bool = false) -> CTFont {
        let lower = faces.map { ($0, $0.name.lowercased()) }
        let latinWeight: PlatformFont.Weight = bold ? .semibold : .regular
        if let lg = lower.first(where: { $0.1.contains("lg1056") })?.0 {
            let f = withTabularFigures(ctFont(lg.name, size))
            return withPingFangHalfStepCascade(f, latinWeight: latinWeight)
        }
        if let f56 = lower.first(where: { $0.1.contains("f5.6") || $0.1.contains("f56") || $0.1.contains("f5_6") })?.0 {
            let f = withTabularFigures(ctFont(f56.name, size))
            return withPingFangHalfStepCascade(f, latinWeight: latinWeight)
        }
        return mechanicalSans(size, weight: latinWeight, monospacedDigits: true)
    }

    /// 性格 1B — 工业机械无衬线：优先 `Oxanium` Regular / Medium / Bold，无匹配时回退系统几何无衬线；挂载降半档 PingFang SC 级联
    static func mechanicalSans(_ size: Double, weight: PlatformFont.Weight = .regular, monospacedDigits: Bool = false) -> CTFont {
        let oxanium = faces.filter {
            $0.family.lowercased().contains("oxanium") || $0.name.lowercased().contains("oxanium")
        }
        let base: CTFont
        if !oxanium.isEmpty {
            let chosen: Face
            if weight.rawValue >= PlatformFont.Weight.semibold.rawValue {
                chosen = oxanium.first { $0.name.lowercased().contains("bold") }
                    ?? oxanium.max { $0.weight < $1.weight }!
            } else if weight.rawValue >= PlatformFont.Weight.medium.rawValue {
                chosen = oxanium.first { $0.name.lowercased().contains("medium") }
                    ?? oxanium.min { abs($0.weight - 0.2) < abs($1.weight - 0.2) }!
            } else {
                chosen = oxanium.first { $0.name.lowercased().contains("regular") }
                    ?? oxanium.min { abs($0.weight) < abs($1.weight) }!
            }
            base = ctFont(chosen.name, size)
        } else {
            let sysName: String
            if weight.rawValue >= PlatformFont.Weight.bold.rawValue {
                sysName = "AvenirNext-Bold"
            } else if weight.rawValue >= PlatformFont.Weight.semibold.rawValue {
                sysName = "AvenirNext-DemiBold"
            } else if weight.rawValue >= PlatformFont.Weight.medium.rawValue {
                sysName = "AvenirNext-Medium"
            } else {
                sysName = "AvenirNext-Regular"
            }
            base = systemFontIfAvailable(sysName, size: size)
                ?? (PlatformFont.systemFont(ofSize: CGFloat(size), weight: weight) as CTFont)
        }
        let tabular = monospacedDigits ? withTabularFigures(base) : base
        return withPingFangHalfStepCascade(tabular, latinWeight: weight)
    }

    // MARK: - 性格 2：画廊 / 杂志高反差衬线

    /// 是否已自动检测到 Cormorant Garamond（放入 FilmEdit/Fonts/ 或用户导入后自动生效）
    static var hasCormorantGaramond: Bool {
        faces.contains { $0.family.lowercased().contains("cormorant") || $0.name.lowercased().contains("cormorant") }
    }

    /// 优先匹配 Cormorant Garamond（支持静态 Regular/SemiBold/Bold 与可变字体 [wght].ttf，零假粗）
    static func cormorantGaramond(_ size: Double, bold: Bool, italic: Bool = false) -> CTFont? {
        let matched = faces.filter {
            $0.family.lowercased().contains("cormorant") || $0.name.lowercased().contains("cormorant")
        }
        guard !matched.isEmpty else { return nil }
        let italicPool = matched.filter { $0.name.lowercased().contains("italic") == italic }
        let pool = italicPool.isEmpty ? matched : italicPool

        let targetWeight = bold ? 0.30 : 0.0
        let chosen: Face = {
            if bold {
                if let semi = pool.first(where: { let l = $0.name.lowercased(); return l.contains("semibold") || l.contains("semi") }) {
                    return semi
                }
                if let b = pool.first(where: { $0.name.lowercased().contains("bold") }) {
                    return b
                }
            } else {
                if let reg = pool.first(where: { $0.name.lowercased().contains("regular") }) {
                    return reg
                }
            }
            return pool.min(by: { abs($0.weight - targetWeight) < abs($1.weight - targetWeight) }) ?? pool[0]
        }()

        let base = ctFont(chosen.name, size)
        // 可变字体（如 CormorantGaramond[wght].ttf）：仅一个静态 face 时通过 wght 轴精准切换 400 / 600
        if pool.count == 1, let axes = CTFontCopyVariationAxes(base) as? [[CFString: Any]] {
            let wghtTag: Int = 0x77676874 // 'wght'
            let hasWght = axes.contains { ($0[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.intValue == wghtTag }
            if hasWght {
                let variation: [CFNumber: CFNumber] = [
                    NSNumber(value: wghtTag): NSNumber(value: bold ? 600.0 : 400.0)
                ]
                let desc = CTFontDescriptorCreateWithAttributes([kCTFontVariationAttribute: variation] as CFDictionary)
                return CTFontCreateCopyWithAttributes(base, CGFloat(size), nil, desc)
            }
        }
        return base
    }

    /// 性格 2 — 画廊 / 杂志衬线：Cormorant Garamond 优先，否则使用 iOS 内置 New York 衬线（0 KB），强制级联 Songti SC（宋体）
    static func gallerySerif(_ size: Double, bold: Bool = false, italic: Bool = false) -> CTFont {
        let base: CTFont
        if let cg = cormorantGaramond(size, bold: bold, italic: italic) {
            base = cg
        } else {
            let weight: PlatformFont.Weight = bold ? .bold : .regular
            let sys = PlatformFont.systemFont(ofSize: CGFloat(size), weight: weight)
            if var desc = sys.fontDescriptor.withDesign(.serif) {
                if italic {
                    #if canImport(UIKit)
                    if let itDesc = desc.withSymbolicTraits(desc.symbolicTraits.union(.traitItalic)) {
                        desc = itDesc
                    }
                    #else
                    desc = desc.withSymbolicTraits(desc.symbolicTraits.union(.italic))
                    #endif
                }
                #if canImport(UIKit)
                base = PlatformFont(descriptor: desc, size: CGFloat(size)) as CTFont
                #else
                base = (PlatformFont(descriptor: desc, size: CGFloat(size)) ?? sys) as CTFont
                #endif
            } else {
                let georgiaName = italic ? (bold ? "Georgia-BoldItalic" : "Georgia-Italic") : (bold ? "Georgia-Bold" : "Georgia")
                base = systemFontIfAvailable(georgiaName, size: size) ?? (sys as CTFont)
            }
        }
        return withSongtiCascade(base, bold: bold)
    }

    /// 画廊富文本构造方法：西文衬线 + 中文强制 Songti SC，并对 CJK 字符区段自动施加 +0.06em 字距与 -1.5% 光学基线对齐
    static func galleryAttributedString(
        _ text: String,
        size: Double,
        bold: Bool = false,
        italic: Bool = false,
        color: CGColor,
        extraTrackingEm: Double = 0
    ) -> NSAttributedString {
        let font = gallerySerif(size, bold: bold, italic: italic)
        let out = NSMutableAttributedString()
        guard !text.isEmpty else { return out }

        let latinAttrs: [NSAttributedString.Key: Any] = {
            var a: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            if extraTrackingEm != 0 {
                a[NSAttributedString.Key(kCTKernAttributeName as String)] = size * extraTrackingEm
            }
            return a
        }()
        let cjkAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): size * (extraTrackingEm + 0.06),
            NSAttributedString.Key(kCTBaselineOffsetAttributeName as String): -0.015 * size
        ]

        var buffer = ""
        var bufferIsCJK: Bool? = nil
        for ch in text {
            let charIsCJK = ch.unicodeScalars.contains(where: isCJK)
            if let cur = bufferIsCJK, cur != charIsCJK {
                out.append(NSAttributedString(string: buffer, attributes: cur ? cjkAttrs : latinAttrs))
                buffer = ""
            }
            bufferIsCJK = charIsCJK
            buffer.append(ch)
        }
        if let cur = bufferIsCJK, !buffer.isEmpty {
            out.append(NSAttributedString(string: buffer, attributes: cur ? cjkAttrs : latinAttrs))
        }
        return out
    }

    // MARK: - 性格 3：胶片片边 / 暗房编码

    /// 胶片片边压缩字体：iOS 内置 DINCondensed-Bold + 降半档 PingFang SC 级联（0 KB）
    static func filmRebateCondensed(_ size: Double) -> CTFont {
        let base = systemFontIfAvailable("DINCondensed-Bold", size: size)
            ?? (PlatformFont.systemFont(ofSize: CGFloat(size), weight: .bold) as CTFont)
        return withPingFangHalfStepCascade(base, latinWeight: .bold)
    }

    /// 胶片片边等宽数字字体（用于帧号 → 23A、DX 编号等）
    static func filmRebateMono(_ size: Double, bold: Bool = false) -> CTFont {
        let w: PlatformFont.Weight = bold ? .bold : .medium
        let base = withTabularFigures(PlatformFont.monospacedSystemFont(ofSize: CGFloat(size), weight: w) as CTFont)
        return withPingFangHalfStepCascade(base, latinWeight: w)
    }

    // MARK: - 性格 4：石英光学日期戳

    /// 是否已自动检测到 DSEG7 Classic（放入 FilmEdit/Fonts/ 或用户导入后自动生效）
    static var hasDSEG7: Bool {
        faces.contains { $0.family.lowercased().contains("dseg7") || $0.name.lowercased().contains("dseg7") }
    }

    /// 优先匹配 DSEG7 Classic（Regular / Bold，优先非斜体）；返回 nil 时由 DateStamp 精修 7 段数码管矢量兜底
    static func dseg7(_ size: Double, bold: Bool) -> CTFont? {
        let matched = faces.filter {
            $0.family.lowercased().contains("dseg7") || $0.name.lowercased().contains("dseg7")
        }
        guard !matched.isEmpty else { return nil }
        let nonItalic = matched.filter { !$0.name.lowercased().contains("italic") }
        let pool = nonItalic.isEmpty ? matched : nonItalic
        let classic = pool.filter { $0.name.lowercased().contains("classic") || $0.family.lowercased().contains("classic") }
        let candidates = classic.isEmpty ? pool : classic

        let chosen: Face = {
            if bold {
                if let b = candidates.first(where: { $0.name.lowercased().contains("bold") }) { return b }
                return candidates.max(by: { $0.weight < $1.weight }) ?? candidates[0]
            } else {
                if let r = candidates.first(where: { $0.name.lowercased().contains("regular") }) { return r }
                return candidates.min(by: { abs($0.weight) < abs($1.weight) }) ?? candidates[0]
            }
        }()
        return withTabularFigures(ctFont(chosen.name, size))
    }
}
