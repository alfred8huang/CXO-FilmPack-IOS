import Foundation
import Combine

// MARK: 水印（12 款精品版式 + 旧存档无损映射）

enum WatermarkStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    // 小米徕卡精修系列（4 款）
    case phoneBar = "信息条", phoneLeitz = "中线", phoneCenter = "居中水印", phoneCorner = "角落水印"
    // 哈苏 Phocus 精修系列（2 款）
    case frameHassel = "哈苏", phoneHassel = "哈苏叠印"
    // 胶片扫底系列（2 款）
    case scan135 = "135 扫描", scan120 = "120 扫描"
    // 画廊与光学极简系列（4 款）
    case frameBrand = "联名", frame = "相框", frameOverlay = "叠字", dateStamp = "日期戳"

    var id: String { rawValue }

    /// 相框系列（ReframeMark.swift）
    var isFrame: Bool { [.frameBrand, .frame, .frameOverlay, .frameHassel].contains(self) }
    /// 胶片扫底系列（支持「内嵌片基」画布比例）
    var isScan: Bool { self == .scan135 || self == .scan120 }

    var title: String {
        switch self {
        case .phoneBar: return "信息条"
        case .phoneLeitz: return "中线"
        case .phoneCenter: return "居中"
        case .phoneCorner: return "角落"
        case .frameHassel: return "哈苏"
        case .phoneHassel: return "哈苏叠印"
        case .scan135: return "135 扫描"
        case .scan120: return "120 扫描"
        case .frameBrand: return "联名"
        case .frame: return "画廊"
        case .frameOverlay: return "叠字"
        case .dateStamp: return "日期戳"
        }
    }

    var icon: String {
        switch self {
        case .phoneBar: return "rectangle.bottomthird.inset.filled"
        case .phoneLeitz: return "rectangle.split.2x1"
        case .phoneCenter: return "text.alignleft"
        case .phoneCorner: return "textformat.size"
        case .frameHassel: return "camera.aperture"
        case .phoneHassel: return "text.aligncenter"
        case .scan135: return "film"
        case .scan120: return "film.stack"
        case .frameBrand: return "rectangle.topthird.inset.filled"
        case .frame: return "photo.artframe"
        case .frameOverlay: return "character.textbox"
        case .dateStamp: return "calendar"
        }
    }

    /// 旧存档安全无损映射：兼容旧版 CXO 7 款水印与 FilmEdit 历史样式
    static func migrated(from raw: String) -> (style: WatermarkStyle, enablePalette: Bool) {
        if let direct = WatermarkStyle(rawValue: raw) {
            return (direct, false)
        }
        switch raw {
        case "参数信息条", "签名条", "分栏", "infoBar":
            return (.phoneBar, false)
        case "署名":
            return (.phoneCenter, false)
        case "角标", "cornerTag":
            return (.phoneCorner, false)
        case "中画幅扫描", "film120", "120 胶片":
            return (.scan120, false)
        case "胶片 135", "film135", "135 胶片":
            return (.scan135, false)
        case "dateStamp":
            return (.dateStamp, false)
        case "器材展台":
            return (.frame, true)
        case "相纸白边", "明信片", "侧栏", "竖条", "纸卡", "print":
            return (.frame, false)
        default:
            return (.frame, false)
        }
    }
}

/// 统一留白档位
enum FramePaddingPreset: String, CaseIterable, Identifiable {
    case compact = "紧凑"
    case standard = "标准"
    case gallery = "宽画廊"

    var id: String { rawValue }

    var value: Double {
        switch self {
        case .compact: return 0
        case .standard: return 18
        case .gallery: return 44
        }
    }

    static func detect(from wm: Watermark) -> FramePaddingPreset? {
        allCases.first { preset in
            [wm.padT, wm.padL, wm.padR, wm.padB].allSatisfy { abs($0 - preset.value) < 0.01 }
        }
    }
}

/// 前台统一一级水印系列枚举（小米徕卡 · 哈苏 · 胶片扫底 · 画廊极简）
enum WatermarkGroup: String, CaseIterable, Identifiable, Codable {
    case leica = "小米徕卡"
    case hassel = "哈苏"
    case film = "胶片扫底"
    case gallery = "画廊极简"

    var id: String { rawValue }

    var styles: [WatermarkStyle] {
        switch self {
        case .leica: return [.phoneBar, .phoneLeitz, .phoneCenter, .phoneCorner]
        case .hassel: return [.frameHassel, .phoneHassel]
        case .film: return [.scan135, .scan120]
        case .gallery: return [.frameBrand, .frame, .frameOverlay, .dateStamp]
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        if let direct = WatermarkGroup(rawValue: raw) {
            self = direct
            return
        }
        switch raw {
        case "手机": self = .leica
        case "哈苏", "哈苏风格": self = .hassel
        case "胶片", "胶片与纸卡": self = .film
        default: self = .gallery
        }
    }
}

extension WatermarkStyle {
    var group: WatermarkGroup { WatermarkGroup.allCases.first { $0.styles.contains(self) } ?? .gallery }
}

struct WatermarkPreset: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var watermark: Watermark
}

struct Watermark: Codable, Hashable, Sendable {
    var style: WatermarkStyle = .phoneBar
    var orientation: StripOrientation = .auto
    var tone: WatermarkTone = .white
    var corner: WatermarkCorner = .right
    var base: FilmBase = .auto
    var content = WatermarkContent()
    var frameBG: FrameBackground = .white
    var frameBlur: FrameBlur = .medium
    var frameRatio: FrameRatio = .original
    var frameShadow = true
    var frameStroke = false
    var frameLogo = true
    var frameInner = false
    var frameStamp = false
    var stampFont: StampFont = .digital
    var stampVertical = false
    var overlayAlign: OverlayAlign = .left
    var overlayVertical = false
    var overlayV: OverlayV = .bottom
    var overlaySerif = false
    var padT = 0.0, padL = 0.0, padR = 0.0, padB = 0.0
    var offsetX = 0.0, offsetY = 0.0
    var radius = 0.0
    var shadowBottom = false
    var colorBG: RGBColor?
    var colorPri: RGBColor?
    var colorSec: RGBColor?
    var colorBorder: RGBColor?
    var colorLogo: RGBColor?
    var textScale = 1.0
    var tracking = 0.0
    var textModel = ""
    var textParams = ""
    var textLens = ""
    var extraOn = false
    var extraAlign: OverlayAlign = .corners
    var extraVertical = false
    var extraV: OverlayV = .bottom
    var logoTone: LogoTone = .auto
    var leitzV: OverlayV = .middle
    var weightModel: TextWeight = .auto
    var weightParams: TextWeight = .auto
    var weightRest: TextWeight = .auto
    var fontID = "auto"
    var fontModel = "", fontParams = "", fontRest = ""
    var extraContent: WatermarkContent = {
        var c = WatermarkContent(); c.camera = false; c.params = false; c.date = true; c.logoID = "none"; return c
    }()
    var framePalette = false

    init(style: WatermarkStyle = .phoneBar) {
        self.style = style
        if style == .phoneHassel { content.date = false }
    }

    mutating func selectStyle(_ next: WatermarkStyle) {
        if style == .dateStamp && next != .dateStamp { frameStamp = true }
        style = next
    }

    mutating func resetMount() {
        let previous = self
        self = Watermark(style: previous.style)
        content = previous.content
        textModel = previous.textModel
        textLens = previous.textLens
        textParams = previous.textParams
        extraContent = previous.extraContent
        frameStamp = previous.frameStamp
        stampFont = previous.stampFont
        stampVertical = previous.stampVertical
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let migrated: (style: WatermarkStyle, enablePalette: Bool)
        if let raw = try? c.decode(String.self, forKey: .style) {
            migrated = WatermarkStyle.migrated(from: raw)
        } else {
            migrated = (.phoneBar, false)
        }
        style = migrated.style
        orientation = (try? c.decode(StripOrientation.self, forKey: .orientation)) ?? .auto
        tone = (try? c.decode(WatermarkTone.self, forKey: .tone)) ?? .white
        corner = (try? c.decode(WatermarkCorner.self, forKey: .corner)) ?? .right
        base = (try? c.decode(FilmBase.self, forKey: .base)) ?? .auto
        content = (try? c.decode(WatermarkContent.self, forKey: .content)) ?? WatermarkContent()
        frameBG = (try? c.decode(FrameBackground.self, forKey: .frameBG)) ?? .white
        frameBlur = (try? c.decode(FrameBlur.self, forKey: .frameBlur)) ?? .medium
        frameRatio = (try? c.decode(FrameRatio.self, forKey: .frameRatio)) ?? .original
        frameShadow = (try? c.decode(Bool.self, forKey: .frameShadow)) ?? true
        frameStroke = (try? c.decode(Bool.self, forKey: .frameStroke)) ?? false
        frameLogo = (try? c.decode(Bool.self, forKey: .frameLogo)) ?? true
        frameInner = (try? c.decode(Bool.self, forKey: .frameInner)) ?? false
        frameStamp = (try? c.decode(Bool.self, forKey: .frameStamp)) ?? false
        stampFont = (try? c.decode(StampFont.self, forKey: .stampFont)) ?? .digital
        stampVertical = (try? c.decode(Bool.self, forKey: .stampVertical)) ?? false
        overlayAlign = (try? c.decode(OverlayAlign.self, forKey: .overlayAlign)) ?? .left
        overlayVertical = (try? c.decode(Bool.self, forKey: .overlayVertical)) ?? false
        overlayV = (try? c.decode(OverlayV.self, forKey: .overlayV)) ?? .bottom
        overlaySerif = (try? c.decode(Bool.self, forKey: .overlaySerif)) ?? false
        padT = (try? c.decode(Double.self, forKey: .padT)) ?? 0
        padL = (try? c.decode(Double.self, forKey: .padL)) ?? 0
        padR = (try? c.decode(Double.self, forKey: .padR)) ?? 0
        padB = (try? c.decode(Double.self, forKey: .padB)) ?? 0
        offsetX = (try? c.decodeIfPresent(Double.self, forKey: .offsetX)) ?? 0
        offsetY = (try? c.decodeIfPresent(Double.self, forKey: .offsetY)) ?? 0
        radius = (try? c.decode(Double.self, forKey: .radius)) ?? 0
        shadowBottom = (try? c.decode(Bool.self, forKey: .shadowBottom)) ?? false
        colorBG = try? c.decode(RGBColor.self, forKey: .colorBG)
        colorPri = try? c.decode(RGBColor.self, forKey: .colorPri)
        colorSec = try? c.decode(RGBColor.self, forKey: .colorSec)
        colorBorder = try? c.decode(RGBColor.self, forKey: .colorBorder)
        colorLogo = try? c.decode(RGBColor.self, forKey: .colorLogo)
        textScale = (try? c.decode(Double.self, forKey: .textScale)) ?? 1
        tracking = (try? c.decode(Double.self, forKey: .tracking)) ?? 0
        textModel = (try? c.decode(String.self, forKey: .textModel)) ?? ""
        textParams = (try? c.decode(String.self, forKey: .textParams)) ?? ""
        textLens = (try? c.decode(String.self, forKey: .textLens)) ?? ""
        extraOn = (try? c.decode(Bool.self, forKey: .extraOn)) ?? false
        extraAlign = (try? c.decode(OverlayAlign.self, forKey: .extraAlign)) ?? .corners
        extraVertical = (try? c.decode(Bool.self, forKey: .extraVertical)) ?? false
        extraV = (try? c.decode(OverlayV.self, forKey: .extraV)) ?? .bottom
        leitzV = (try? c.decode(OverlayV.self, forKey: .leitzV)) ?? .middle
        logoTone = (try? c.decode(LogoTone.self, forKey: .logoTone)) ?? .auto
        weightModel = (try? c.decode(TextWeight.self, forKey: .weightModel)) ?? .auto
        weightParams = (try? c.decode(TextWeight.self, forKey: .weightParams)) ?? .auto
        weightRest = (try? c.decode(TextWeight.self, forKey: .weightRest)) ?? .auto
        fontID = (try? c.decode(String.self, forKey: .fontID)) ?? "auto"
        fontModel = (try? c.decode(String.self, forKey: .fontModel)) ?? ""
        fontParams = (try? c.decode(String.self, forKey: .fontParams)) ?? ""
        fontRest = (try? c.decode(String.self, forKey: .fontRest)) ?? ""
        if let x = try? c.decode(WatermarkContent.self, forKey: .extraContent) { extraContent = x }
        framePalette = migrated.enablePalette || ((try? c.decode(Bool.self, forKey: .framePalette)) ?? false)
    }
}

/// 用户自定义保存的「我的边框」预设持久化存储
@MainActor
final class WatermarkPresetStore: ObservableObject {
    static let shared = WatermarkPresetStore()
    private let key = "cxo.watermark.presets.v1"

    @Published private(set) var presets: [WatermarkPreset] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatermarkPreset].self, from: data) {
            presets = decoded
        }
    }

    func save(name: String, watermark: Watermark) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? watermark.style.title : trimmed
        presets.insert(WatermarkPreset(name: title, watermark: watermark), at: 0)
        persist()
    }

    func rename(_ id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[idx].name = trimmed
        persist()
    }

    func delete(_ id: UUID) {
        presets.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
