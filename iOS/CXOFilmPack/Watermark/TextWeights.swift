#if canImport(UIKit)
import UIKit
typealias PlatformFont = UIFont
typealias PlatformFontDescriptor = UIFontDescriptor
#else
import AppKit
typealias PlatformFont = NSFont
typealias PlatformFontDescriptor = NSFontDescriptor
#endif
import CoreText

// 水印文字粗细：机型 / 参数 / 其他 三层各自选。「默认」= 每种版式原来的样子。
// 渲染一张水印时把这张的设置放进当前线程（预览、缩略图、导出各在自己的线程里，互不干扰），取字的地方按角色查。

enum TextWeight: String, CaseIterable, Identifiable, Codable {
    case auto = "默认", light = "细", regular = "常规", medium = "中", bold = "粗"
    var id: String { rawValue }

    func ui(_ base: PlatformFont.Weight) -> PlatformFont.Weight {
        switch self {
        case .auto: return base
        case .light: return .light
        case .regular: return .regular
        case .medium: return .semibold
        case .bold: return .heavy
        }
    }

    /// 只有一种粗细的字体（F5.6）：用描边加粗，单位是字号的百分比
    var faux: Double {
        switch self { case .medium: return 1.8; case .bold: return 3.2; default: return 0 }
    }

    /// 相框里机型用的 Avenir Next
    func avenir(_ s: Double) -> CTFont {
        switch self {
        case .auto: return ctFont("AvenirNext-Bold", s)
        case .light: return ctFont("AvenirNext-Regular", s)
        case .regular: return ctFont("AvenirNext-Medium", s)
        case .medium: return ctFont("AvenirNext-DemiBold", s)
        case .bold: return ctFont("AvenirNext-Heavy", s)
        }
    }
}

struct TextWeights {
    var model = TextWeight.auto, params = TextWeight.auto, rest = TextWeight.auto
    var family = "auto"
    var familyModel = "", familyParams = "", familyRest = ""     // 局部，空 = 跟随整体
    var tracking = 0.0

    enum Role { case model, params, rest }

    /// 这一层实际用的字体
    func family(_ r: Role) -> String {
        let own: String
        switch r { case .model: own = familyModel; case .params: own = familyParams; case .rest: own = familyRest }
        return own.isEmpty ? family : own
    }

    static var current: TextWeights {
        get { Thread.current.threadDictionary["FilmEdit.textWeights"] as? TextWeights ?? TextWeights() }
        set { Thread.current.threadDictionary["FilmEdit.textWeights"] = newValue }
    }

    static func use(_ wm: Watermark) {
        current = TextWeights(model: wm.weightModel, params: wm.weightParams, rest: wm.weightRest, family: wm.fontID,
                              familyModel: wm.fontModel, familyParams: wm.fontParams, familyRest: wm.fontRest,
                              tracking: wm.tracking)
        Thread.current.threadDictionary["FilmEdit.faux"] = [ObjectIdentifier: (AnyObject, Double)]()
    }
}

// MARK: 5 套摄影流派多字重配对方案（默认统一现代 SF Pro，保留德味几何/画廊衬线/暗房等宽/复古液晶可选）

enum WatermarkFontScheme: String, CaseIterable, Identifiable, Codable {
    case system = "system"        // 现代系统无衬线主力（SF Pro Display / Text + 降半档苹方）
    case geometric = "geometric"  // 德味几何无衬线（Oxanium / Avenir Next）
    case gallery = "gallery"      // 画廊人文衬线（Cormorant Garamond 优先，回退 New York + 宋体/明朝）
    case darkroom = "darkroom"    // 暗房等宽（SF Mono）
    case retro = "retro"          // 复古液晶/机打（DSEG7 Classic 优先，回退 Menlo / Courier）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "现代系统"
        case .geometric: return "德味几何"
        case .gallery: return "画廊衬线"
        case .darkroom: return "暗房等宽"
        case .retro: return "复古液晶"
        }
    }

    var fontID: String {
        switch self {
        case .system: return "auto"
        case .geometric: return "avenir"
        case .gallery: return "serif"
        case .darkroom: return "mono"
        case .retro: return "retro"
        }
    }

    static func from(fontID: String) -> WatermarkFontScheme {
        switch fontID {
        case "avenir": return .geometric
        case "serif", "songti", "mincho": return .gallery
        case "mono": return .darkroom
        case "retro": return .retro
        default: return .system
        }
    }
}

/// 强制为字体启用等宽数字（Tabular Figures），确保焦距 / 光圈 / 快门 / ISO 严格垂直对齐
func withTabularFigures(_ font: CTFont) -> CTFont {
    let size = CTFontGetSize(font)
    let feature: [CFString: Any] = [
        kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
        kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector
    ]
    let desc = CTFontDescriptorCreateWithAttributes([
        kCTFontFeatureSettingsAttribute: [feature]
    ] as CFDictionary)
    return CTFontCreateCopyWithAttributes(font, size, nil, desc)
}

// MARK: 字体选择

enum FontChoice {
    /// 面板里的一排：id、显示名
    static var all: [(id: String, title: String)] {
        [("auto", "默认"), ("sf", "系统"), ("rounded", "圆体"), ("serif", "衬线"), ("songti", "宋体"), ("mincho", "明朝"), ("mono", "等宽"), ("avenir", "Avenir")]
            + CustomFonts.families.map { ("custom:" + $0, $0) }
    }

    /// 自己放进来的字体多半只有一种粗细：粗一点的就用描边假粗
    static func fauxFor(_ w: PlatformFont.Weight) -> Double {
        w.rawValue >= PlatformFont.Weight.heavy.rawValue ? 3.2 : w.rawValue >= PlatformFont.Weight.semibold.rawValue ? 1.8 : 0
    }

    /// 按候选 PostScript 名称挑第一个系统可用的字体，找不到再回退到衬线系统字
    static func firstAvailable(_ names: [String], size: Double) -> CTFont? {
        for n in names {
            if let f = PlatformFont(name: n, size: CGFloat(size)) { return f as CTFont }
        }
        return nil
    }
}

/// 给英文字体挂接中文衬线（宋体 / 明朝）回退链，避免中英文混排时中文掉回无衬线苹方
func withCJKSerifFallback(_ font: CTFont, bold: Bool) -> CTFont {
    CustomFonts.withSongtiCascade(font, bold: bold)
}

/// 给 DSEG7 等仅含数字/基础拉丁字符的液晶字体挂接等宽与中文回退链，防止中文或符号出现方块
func withMonospaceFallback(_ font: CTFont, bold: Bool) -> CTFont {
    let size = CTFontGetSize(font)
    let candidates = bold
        ? ["Menlo-Bold", "PingFangSC-Semibold", "Courier-Bold"]
        : ["Menlo-Regular", "PingFangSC-Regular", "Courier"]
    let fallbacks = candidates.compactMap { name -> CTFontDescriptor? in
        guard PlatformFont(name: name, size: size) != nil else { return nil }
        return CTFontDescriptorCreateWithNameAndSize(name as CFString, size)
    }
    guard !fallbacks.isEmpty else { return font }
    let desc = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: fallbacks] as CFDictionary)
    return CTFontCreateCopyWithAttributes(font, size, nil, desc)
}

/// 选了字体时按它出字；「默认」返回 nil（用各版式原来的字）。role：机型 / 参数 / 其他（各层可以单独换字体）
func familyFont(_ s: Double, _ w: PlatformFont.Weight, _ role: TextWeights.Role) -> CTFont? {
    let fam = TextWeights.current.family(role)
    func design(_ d: PlatformFontDescriptor.SystemDesign) -> CTFont {
        let base = PlatformFont.systemFont(ofSize: CGFloat(s), weight: w)
        return (base.fontDescriptor.withDesign(d).map { PlatformFont(descriptor: $0, size: CGFloat(s)) } ?? base) as CTFont
    }
    let bold = w.rawValue >= PlatformFont.Weight.semibold.rawValue
    switch fam {
    case "auto", "": return nil
    case "sf": return CustomFonts.systemModern(s, weight: w)
    case "rounded": return design(.rounded)
    case "serif":
        return withTabularFigures(CustomFonts.gallerySerif(s, bold: bold))
    case "songti":
        let r = w.rawValue
        let names = r >= PlatformFont.Weight.heavy.rawValue
            ? ["STSongti-SC-Black", "STSongti-SC-Bold", "HiraMinProN-W6"]
            : r >= PlatformFont.Weight.semibold.rawValue
            ? ["STSongti-SC-Bold", "HiraMinProN-W6"]
            : r <= PlatformFont.Weight.light.rawValue
            ? ["STSongti-SC-Light", "STSongti-SC-Regular", "HiraMinProN-W3"]
            : ["STSongti-SC-Regular", "HiraMinProN-W3"]
        return FontChoice.firstAvailable(names, size: s) ?? withCJKSerifFallback(design(.serif), bold: bold)
    case "mincho":
        let names = bold ? ["HiraMinProN-W6", "STSongti-SC-Bold"] : ["HiraMinProN-W3", "STSongti-SC-Regular"]
        let f = FontChoice.firstAvailable(names, size: s) ?? withCJKSerifFallback(design(.serif), bold: bold)
        if w.rawValue >= PlatformFont.Weight.heavy.rawValue { registerFaux(f, 1.8) }
        return f
    case "mono": return PlatformFont.monospacedSystemFont(ofSize: CGFloat(s), weight: w) as CTFont
    case "retro":
        if let dseg = CustomFonts.dseg7(s, bold: bold) {
            return withTabularFigures(withMonospaceFallback(dseg, bold: bold))
        }
        let names = bold ? ["Menlo-Bold", "Courier-Bold"] : ["Menlo-Regular", "Courier"]
        return withTabularFigures(FontChoice.firstAvailable(names, size: s) ?? (PlatformFont.monospacedSystemFont(ofSize: CGFloat(s), weight: w) as CTFont))
    case "avenir":
        return CustomFonts.mechanicalSans(s, weight: w, monospacedDigits: true)
    default:
        guard fam.hasPrefix("custom:") else { return nil }
        let family = String(fam.dropFirst(7))
        // 优先真多字重；单字重自定义字体保持干净原形，不再描边假粗
        guard let face = CustomFonts.face(family: family, weight: Double(w.rawValue))
                ?? (CustomFonts.names.contains(family) ? (family, true) : nil) else { return nil }
        return withTabularFigures(ctFont(face.name, s))
    }
}

/// 记下某个字要描边加粗多少（drawLabel 画的时候查）；连字体对象一起存着，免得被释放后地址重用
func registerFaux(_ f: CTFont, _ amount: Double) {
    guard amount > 0 else { return }
    var t = Thread.current.threadDictionary["FilmEdit.faux"] as? [ObjectIdentifier: (AnyObject, Double)] ?? [:]
    let o = f as AnyObject
    t[ObjectIdentifier(o)] = (o, amount)
    Thread.current.threadDictionary["FilmEdit.faux"] = t
}

func fauxAmount(_ f: CTFont) -> Double {
    let t = Thread.current.threadDictionary["FilmEdit.faux"] as? [ObjectIdentifier: (AnyObject, Double)]
    return t?[ObjectIdentifier(f as AnyObject)]?.1 ?? 0
}

// 按角色取字（默认统一现代 SF Pro + 等宽数字参数 + 降半档苹方中文级联）
func wModelUI(_ s: Double, _ base: PlatformFont.Weight) -> CTFont {
    let w = TextWeights.current.model.ui(base)
    return familyFont(s, w, .model) ?? CustomFonts.systemModern(s, weight: w)
}
func wModelMono(_ s: Double, _ base: PlatformFont.Weight) -> CTFont {
    let w = TextWeights.current.model.ui(base)
    return familyFont(s, w, .model) ?? CustomFonts.filmRebateMono(s, bold: w.rawValue >= PlatformFont.Weight.semibold.rawValue)
}
func wModelHeavy(_ s: Double) -> CTFont {
    let w = TextWeights.current.model.ui(.bold)
    return familyFont(s, w, .model) ?? CustomFonts.systemModern(s, weight: w)
}
/// 画廊/杂志默认衬线（Cormorant Garamond 优先，回退系统 New York 衬线，强制级联 Songti SC）
func wModelSerif(_ s: Double, bold: Bool = false, italic: Bool = false) -> CTFont {
    let w = TextWeights.current.model.ui(bold ? .bold : .regular)
    if let custom = familyFont(s, w, .model) { return custom }
    return withTabularFigures(CustomFonts.gallerySerif(s, bold: bold, italic: italic))
}
/// 哈苏等现代无衬线机型默认字体（SF Pro，挂载降半档苹方级联）
func wModelEditorialSans(_ s: Double) -> CTFont {
    let w = TextWeights.current.model.ui(.semibold)
    if let custom = familyFont(s, w, .model) { return custom }
    return CustomFonts.systemModern(s, weight: w)
}
/// 署名等版式的次级无衬线
func wRestEditorialSans(_ s: Double) -> CTFont {
    let w = TextWeights.current.rest.ui(.regular)
    return familyFont(s, w, .rest) ?? CustomFonts.systemModern(s, weight: w)
}
func wParams(_ s: Double, _ base: PlatformFont.Weight = .regular) -> CTFont {
    let w = TextWeights.current.params.ui(base)
    if let fam = familyFont(s, w, .params) {
        return withTabularFigures(fam)
    }
    return CustomFonts.systemModern(s, weight: w, monospacedDigits: true)
}
func wRestUI(_ s: Double, _ base: PlatformFont.Weight) -> CTFont {
    let w = TextWeights.current.rest.ui(base)
    return familyFont(s, w, .rest) ?? CustomFonts.systemModern(s, weight: w)
}
func wRestMono(_ s: Double, _ base: PlatformFont.Weight = .regular) -> CTFont {
    let w = TextWeights.current.rest.ui(base)
    return familyFont(s, w, .rest) ?? CustomFonts.filmRebateMono(s, bold: w.rawValue >= PlatformFont.Weight.semibold.rawValue)
}
