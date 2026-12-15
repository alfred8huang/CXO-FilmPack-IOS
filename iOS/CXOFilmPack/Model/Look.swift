import Foundation

extension DenoiseConfig: Equatable {
    static func == (lhs: DenoiseConfig, rhs: DenoiseConfig) -> Bool {
        lhs.enabled == rhs.enabled && lhs.model == rhs.model && lhs.sigma == rhs.sigma &&
        lhs.k == rhs.k && lhs.luma_strength == rhs.luma_strength && lhs.chroma_strength == rhs.chroma_strength
    }
}

extension PerspectiveConfig: Equatable {
    static func == (lhs: PerspectiveConfig, rhs: PerspectiveConfig) -> Bool {
        lhs.mode == rhs.mode && lhs.strength == rhs.strength &&
        lhs.manual_pitch == rhs.manual_pitch && lhs.manual_roll == rhs.manual_roll && lhs.manual_yaw == rhs.manual_yaw &&
        lhs.rotation_deg == rhs.rotation_deg && lhs.auto_crop == rhs.auto_crop && lhs.aspect == rhs.aspect &&
        lhs.zoom == rhs.zoom && lhs.pan_x == rhs.pan_x && lhs.pan_y == rhs.pan_y
    }
}

extension Pose: Equatable {
    static func == (lhs: Pose, rhs: Pose) -> Bool {
        lhs.pitch_deg == rhs.pitch_deg && lhs.roll_deg == rhs.roll_deg && lhs.yaw_deg == rhs.yaw_deg &&
        lhs.focal_length_px == rhs.focal_length_px && lhs.confidence == rhs.confidence
    }
}

/// Everything the user can change about the look. Equatable so edits can be coalesced.
struct Look: Equatable, Codable {
    var strength = 100                 // 0...200
    var lightOn = true                 // module switches: off = bypassed, values are kept
    var colorOn = true
    var edgeOn = false
    var grainOn = false
    var grainID = ""                   // "" = follow the film
    var grainIntensity = 100           // 0...200
    var grainFormat = 0                // index into grainFormatNames()
    var grainSize: Float = 1           // manual format only, 0.5...5
    var grainSeed: Int64 = 17
    var exposure: Float = 0            // -3...3 EV
    var brightness = 0
    var contrast = 0
    var highlights = 0
    var shadows = 0
    var whites = 0
    var blacks = 0
    var temperature = 0
    var tint = 0
    var hue = 0                        // -180...180
    var saturation = 0
    var vibrance = 0
    var curve = 0                      // index into toneCurveNames()
    var edgeID = ""
    var edgeIntensity = 50
    var edgePosition = 0
    var edgeSeed: Int64 = 0
    var denoise = DenoiseConfig()
    var perspective = PerspectiveConfig()

    mutating func resetLight() {
        exposure = 0; brightness = 0; contrast = 0; highlights = 0; shadows = 0; whites = 0; blacks = 0; curve = 0
    }
    mutating func resetLightSliders() {
        lightOn = true
        exposure = 0; brightness = 0; contrast = 0; highlights = 0; shadows = 0; whites = 0; blacks = 0
    }
    mutating func resetColor() {
        temperature = 0; tint = 0; hue = 0; saturation = 0; vibrance = 0
    }
    mutating func resetColorGroup() {
        colorOn = true
        resetColor()
    }
    mutating func resetCurve() {
        curve = 0
    }
    mutating func resetGrain() {
        grainOn = false
        grainID = ""
        grainIntensity = 100
        grainFormat = 0
        grainSize = 1
    }
    mutating func resetEdge() {
        edgeOn = false
        edgeID = ""
        edgeIntensity = 50
        edgePosition = 0
    }
    mutating func resetDenoise(defaultModel: String? = nil) {
        let model = defaultModel ?? denoise.model
        denoise = DenoiseConfig()
        denoise.model = model
    }
    mutating func resetPerspective() {
        perspective = PerspectiveConfig()
    }
    mutating func resetAdjustments() {
        lightOn = true
        colorOn = true
        resetLight()
        resetColor()
        resetEdge()
        resetDenoise()
        resetPerspective()
    }

    var hasLightChanges: Bool {
        !lightOn || abs(exposure) > 0.0001 || brightness != 0 || contrast != 0
            || highlights != 0 || shadows != 0 || whites != 0 || blacks != 0
    }
    var hasColorChanges: Bool {
        !colorOn || temperature != 0 || tint != 0 || hue != 0 || saturation != 0 || vibrance != 0
    }
    var hasCurveChanges: Bool {
        lightOn && curve != 0
    }
    var hasEdgeChanges: Bool {
        edgeOn || !edgeID.isEmpty || edgeIntensity != 50 || edgePosition != 0
    }
    var hasGrainChanges: Bool {
        grainOn || !grainID.isEmpty || grainIntensity != 100 || grainFormat != 0 || abs(grainSize - 1) > 0.0001
    }
    var hasDenoiseChanges: Bool {
        denoise.enabled
    }
    var hasPerspectiveChanges: Bool {
        perspective.appliesGeometry
    }
    var hasAnyAdjustChanges: Bool {
        hasLightChanges || hasColorChanges || hasCurveChanges || hasEdgeChanges || hasDenoiseChanges || hasPerspectiveChanges
    }

    mutating func apply(from source: Look, modules: CopyModules) {
        if modules.contains(.film) {
            strength = source.strength
        }
        if modules.contains(.grain) {
            grainOn = source.grainOn
            grainID = source.grainID
            grainIntensity = source.grainIntensity
            grainFormat = source.grainFormat
            grainSize = source.grainSize
            grainSeed = source.grainSeed
        }
        if modules.contains(.adjustAndEdge) {
            lightOn = source.lightOn
            colorOn = source.colorOn
            edgeOn = source.edgeOn
            exposure = source.exposure
            brightness = source.brightness
            contrast = source.contrast
            highlights = source.highlights
            shadows = source.shadows
            whites = source.whites
            blacks = source.blacks
            temperature = source.temperature
            tint = source.tint
            hue = source.hue
            saturation = source.saturation
            vibrance = source.vibrance
            curve = source.curve
            edgeID = source.edgeID
            edgeIntensity = source.edgeIntensity
            edgePosition = source.edgePosition
            edgeSeed = source.edgeSeed
            denoise = source.denoise
            perspective = source.perspective
        }
    }
}

/// Bitmask of edit modules for selective copy/paste/sync.
struct CopyModules: OptionSet, Equatable {
    let rawValue: Int
    static let film = CopyModules(rawValue: 1 << 0)
    static let grain = CopyModules(rawValue: 1 << 1)
    static let adjustAndEdge = CopyModules(rawValue: 1 << 2)
    static let all: CopyModules = [.film, .grain, .adjustAndEdge]

    var label: String {
        if self == .all { return "全部设置" }
        var parts: [String] = []
        if contains(.film) { parts.append("胶片与强度") }
        if contains(.grain) { parts.append("颗粒") }
        if contains(.adjustAndEdge) { parts.append("调色与边缘") }
        return parts.joined(separator: "、")
    }
}

struct SettingsClipboard: Equatable {
    var look: Look
    var filmID: String
    var modules: CopyModules
}

final class Counter: @unchecked Sendable {
    private var storage = 0
    private let lock = NSLock()
    @discardableResult func next() -> Int { lock.lock(); defer { lock.unlock() }; storage += 1; return storage }
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
}

enum OutputFormat: String, CaseIterable, Identifiable, Codable {
    case jpeg = "JPEG", tiff = "TIFF"
    var id: String { rawValue }
    var fileExtension: String { self == .jpeg ? "jpg" : "tif" }
}

/// Watermark drawn on an exported photo.
enum WatermarkStyle: String, CaseIterable, Identifiable, Codable {
    case none = "无", film135 = "胶片 135", film120 = "中画幅扫描", infoBar = "参数信息条"
    case dateStamp = "日期戳", print = "相纸白边", cornerTag = "角标"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .none: "nosign"
        case .film135: "film"
        case .film120: "film.stack"
        case .infoBar: "rectangle.bottomthird.inset.filled"
        case .dateStamp: "calendar"
        case .print: "photo.on.rectangle"
        case .cornerTag: "tag"
        }
    }
}

enum ExportMode: Hashable { case single, sheet }

/// Contact-sheet framing of one photo: pan within the window (-1...1 of the available overflow, window axes) and zoom.
struct SheetCrop: Hashable, Codable {
    var x = 0.0
    var y = 0.0
    var zoom = 1.0
    var isDefault: Bool { x == 0 && y == 0 && zoom == 1 }
}

/// Which way the film strip runs around a single photo. A portrait photo in a horizontal strip is turned 90°
/// into the frame (as on a contact sheet) so the edge print reads upright.
enum StripOrientation: String, CaseIterable, Identifiable, Codable {
    case auto = "自动", horizontal = "横排", vertical = "竖排"
    var id: String { rawValue }
}

enum SheetFormat: String, CaseIterable, Identifiable, Codable {
    case f135 = "135", f120 = "120"
    var id: String { rawValue }
}

struct ExportOptions: Equatable, Codable {
    var sheetFormat: SheetFormat = .f135
    var sheetColumns = 4
    var sheetVertical = false          // strips run top-to-bottom (portrait sheet)
    var style: WatermarkStyle = .none
    var orientation: StripOrientation = .auto
    var format: OutputFormat = .jpeg
    var quality = 98
    var maxEdge = 0                    // 0 = original size
}

enum RawPipeline: String, CaseIterable, Identifiable {
    case original, appleLinear, apple
    var id: String { rawValue }
}

enum IndigoColorMode: String, CaseIterable, Identifiable, Sendable {
    case linear = "linear"
    case adobeSDR = "adobeSDR"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .linear: "线性直通（高宽容度）"
        case .adobeSDR: "Adobe 原厂色彩（SDR）"
        }
    }

    var shortLabel: String {
        switch self {
        case .linear: "线性直通 · 高宽容度"
        case .adobeSDR: "Adobe 原厂色彩 · SDR"
        }
    }
}

extension Look {
    // Only the residual LUT controls opt into continuous RAW previews.
    func isRawAdjustment(from previous: Look) -> Bool {
        var unchanged = self
        unchanged.brightness = previous.brightness
        unchanged.contrast = previous.contrast
        unchanged.highlights = previous.highlights
        unchanged.shadows = previous.shadows
        unchanged.whites = previous.whites
        unchanged.blacks = previous.blacks
        unchanged.curve = previous.curve
        unchanged.hue = previous.hue
        unchanged.saturation = previous.saturation
        unchanged.vibrance = previous.vibrance
        return self != previous && unchanged == previous
    }
}
