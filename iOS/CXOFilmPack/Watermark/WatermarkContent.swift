import Foundation
import CoreGraphics
import ImageIO

// 水印内容清单（逐项开关 + 自定义文字）和几个新选项。所有水印版式共用这一份清单。

enum WatermarkTone: String, CaseIterable, Identifiable, Codable {
    case white = "白", black = "黑"
    var id: String { rawValue }
}

enum WatermarkCorner: String, CaseIterable, Identifiable, Codable {
    case left = "左下", right = "右下"
    var id: String { rawValue }
}

/// 135 / 纸卡的片带底色。auto = 跟随当前胶卷的类别。
enum FilmBase: String, CaseIterable, Identifiable, Codable {
    case auto = "跟随胶卷", orange = "橙色", olive = "橄榄绿", teal = "深青绿", black = "黑色", kodak = "柯达", fuji = "富士"
    var id: String { rawValue }
}

/// 水印信息密度 3 档一键切换：极简 / 标准（默认） / 档案（GPS与海拔默认隐藏，仅进阶可开）
enum WatermarkDensity: String, CaseIterable, Identifiable, Codable {
    case minimal = "极简"
    case standard = "标准"
    case archive = "档案"

    var id: String { rawValue }

    func apply(to content: inout WatermarkContent) {
        switch self {
        case .minimal:
            content.camera = true
            content.params = false
            content.lens = false
            content.date = false
            content.place = false
            content.film = true
            content.gps = false
            content.alt = false
        case .standard:
            content.camera = true
            content.params = true
            content.lens = false
            content.date = false
            content.place = false
            content.film = false
            content.gps = false
            content.alt = false
        case .archive:
            content.camera = true
            content.params = true
            content.lens = true
            content.date = true
            content.place = true
            content.film = true
            // GPS 经纬度与海拔默认隐藏，仅微调进阶可手动开启
            content.gps = false
            content.alt = false
        }
    }

    static func detect(from c: WatermarkContent) -> WatermarkDensity? {
        allCases.first { density in
            var preset = c
            density.apply(to: &preset)
            return preset == c
        }
    }
}

/// EXIF 字符串智能清洗器：将冗长的原生机身/镜头名规范化为干净简短的排版文本
enum EXIFCleaner {
    private static let corpSuffixes = [
        "IMAGING COMPANY, LTD.", "IMAGING CORP.", "CORPORATION", "CORP.", "CO., LTD.", "CO.,LTD.", "INC.", "CAMERA AG"
    ]

    static func cleanCamera(make: String, model: String) -> String {
        var mk = make.trimmingCharacters(in: .whitespacesAndNewlines)
        var md = model.trimmingCharacters(in: .whitespacesAndNewlines)

        // 去除厂商工业后缀
        for suffix in corpSuffixes {
            mk = mk.replacingOccurrences(of: suffix, with: "", options: .caseInsensitive)
        }
        mk = mk.replacingOccurrences(of: "RICOH IMAGING", with: "RICOH", options: .caseInsensitive)
            .replacingOccurrences(of: "OM Digital Solutions", with: "OM SYSTEM", options: .caseInsensitive)
            .replacingOccurrences(of: "LEICA CAMERA AG", with: "LEICA", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        mk = collapseSpaces(mk)
        md = collapseSpaces(md)
        while !mk.isEmpty, md.lowercased().hasPrefix(mk.lowercased() + " " + mk.lowercased() + " ") {
            md = String(md.dropFirst(mk.count + 1))
        }
        // iPhone / Apple 只保留型号（如 iPhone 16 Pro）
        if mk.lowercased().hasPrefix("apple") {
            if md.lowercased().hasPrefix("apple ") { md = String(md.dropFirst(6)) }
            return md.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 避免重复品牌名（如 "FUJIFILM FUJIFILM X-T5" 或 "NIKON NIKON Z f"）
        if !mk.isEmpty, md.lowercased().hasPrefix(mk.lowercased()) {
            return collapseSpaces(md)
        }
        let combined = [mk, md].filter { !$0.isEmpty }.joined(separator: " ")
        return collapseSpaces(combined)
    }

    static func cleanLens(_ raw: String, camera: String = "") -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // 清洗 iPhone / 手机冗长镜头描述：
        // 例："Apple iPhone 16 Pro back triple camera 6.765mm f/1.78" -> "6.8mm f/1.78"
        if s.lowercased().contains("iphone") || s.lowercased().contains("back ") || s.lowercased().contains("front ") {
            if let range = s.range(of: #"\d+(?:\.\d+)?\s*mm(?:\s*f/\d+(?:\.\d+)?)?"#, options: .regularExpression) {
                var short = String(s[range])
                // 将 6.765mm 规范为 6.8mm，保留 24mm 整数
                if let mmRange = short.range(of: #"\d+\.\d+(?=\s*mm)"#, options: .regularExpression),
                   let val = Double(short[mmRange]), val.isFinite {
                    let formatted = abs(val.rounded() - val) < 0.05 ? String(format: "%.0f", val) : String(format: "%.1f", val)
                    short.replaceSubrange(mmRange, with: formatted)
                }
                return collapseSpaces(short)
            }
        }

        // 去除开头重复的相机名
        if !camera.isEmpty, s.lowercased().hasPrefix(camera.lowercased()) {
            s = String(s.dropFirst(camera.count)).trimmingCharacters(in: .whitespaces)
        }
        // 精简常见冗余词
        for noise in ["back triple camera", "back dual wide camera", "back dual camera", "back camera", "front TrueDepth camera"] {
            s = s.replacingOccurrences(of: noise, with: "", options: .caseInsensitive)
        }
        return collapseSpaces(s)
    }

    private static func collapseSpaces(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

struct WatermarkContent: Codable, Hashable {
    var camera = true       // 机型
    var lens = false        // 镜头
    var date = true         // 日期时间
    var params = true       // 焦距 光圈 快门 ISO
    var gps = false         // GPS
    var alt = false         // 海拔 / 速度
    var place = false       // 地名（按 GPS 反查）
    var film = false        // 滤镜名（当前的品牌 / 相机 / 风格）
    var custom = false      // 自定义文字
    var logoID = "auto"     // 图标：none / auto（按 EXIF 的 Make）/ brand:xxx / user:xxx，见 LogoLibrary
    var customText = ""

    init() {}

    private enum CodingKeys: String, CodingKey { case camera, lens, date, params, gps, alt, place, film, custom, logo, logoID, customText }

    func encode(to encoder: Swift.Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(camera, forKey: .camera); try c.encode(lens, forKey: .lens); try c.encode(date, forKey: .date)
        try c.encode(params, forKey: .params); try c.encode(gps, forKey: .gps); try c.encode(alt, forKey: .alt); try c.encode(place, forKey: .place); try c.encode(film, forKey: .film)
        try c.encode(custom, forKey: .custom); try c.encode(logoID, forKey: .logoID); try c.encode(customText, forKey: .customText)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        camera = (try? c.decode(Bool.self, forKey: .camera)) ?? true
        lens = (try? c.decode(Bool.self, forKey: .lens)) ?? false
        date = (try? c.decode(Bool.self, forKey: .date)) ?? true
        params = (try? c.decode(Bool.self, forKey: .params)) ?? true
        gps = (try? c.decode(Bool.self, forKey: .gps)) ?? false
        alt = (try? c.decode(Bool.self, forKey: .alt)) ?? false
        place = (try? c.decode(Bool.self, forKey: .place)) ?? false
        film = (try? c.decode(Bool.self, forKey: .film)) ?? false
        custom = (try? c.decode(Bool.self, forKey: .custom)) ?? false
        if let id = try? c.decode(String.self, forKey: .logoID) { logoID = id }
        else if let old = try? c.decode(Bool.self, forKey: .logo) { logoID = old ? "auto" : "none" }     // 旧版本的开关
        customText = (try? c.decode(String.self, forKey: .customText)) ?? ""
    }
}

/// 已经按开关筛过的字段，空字符串 = 不显示
struct MarkFields {
    var camera = "", lens = "", date = "", params = "", gps = "", alt = "", place = "", film = "", custom = ""
    /// 信息条左块：机型、镜头、日期、滤镜名、自定义
    var left: [String] { [camera, lens, place, date, film, custom].filter { !$0.isEmpty } }
    /// 信息条右块：参数、GPS
    var right: [String] { [params, gps, alt].filter { !$0.isEmpty } }
    /// 叠加版：机型 / 参数 / 其余合成一行
    var overlayLines: [String] {
        let rest = [place, date, lens, gps, alt, film, custom].filter { !$0.isEmpty }.joined(separator: " · ")
        return [camera, params, rest].filter { !$0.isEmpty }
    }
}

extension WatermarkInfo {
    func fields(_ c: WatermarkContent) -> MarkFields {
        var f = MarkFields()
        if c.camera { f.camera = camera }
        if c.lens { f.lens = lens }
        if c.date { f.date = dateTimeText }
        if c.params { f.params = paramsText }
        if c.gps { f.gps = gps }
        if c.alt { f.alt = altitude }
        if c.place { f.place = place }
        if c.film && !film.isEmpty { f.film = film }        // 只写滤镜名，不写浓度
        if c.custom { f.custom = c.customText.trimmingCharacters(in: .whitespacesAndNewlines) }
        return f
    }
}
