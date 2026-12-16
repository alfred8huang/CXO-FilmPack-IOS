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
        lhs.rotation_deg == rhs.rotation_deg && lhs.quarter_turns == rhs.quarter_turns &&
        lhs.auto_crop == rhs.auto_crop && lhs.aspect == rhs.aspect &&
        lhs.zoom == rhs.zoom && lhs.pan_x == rhs.pan_x && lhs.pan_y == rhs.pan_y
    }
}

extension Pose: Equatable {
    static func == (lhs: Pose, rhs: Pose) -> Bool {
        lhs.pitch_deg == rhs.pitch_deg && lhs.roll_deg == rhs.roll_deg && lhs.yaw_deg == rhs.yaw_deg &&
        lhs.focal_length_px == rhs.focal_length_px && lhs.confidence == rhs.confidence
    }
}

/// High/low-frequency portrait retouching parameters.
struct PortraitConfig: Equatable, Codable, Sendable {
    var enabled: Bool = false
    var smooth: Float = 0          // 0...1 high/low-freq skin smoothing
    var texture: Float = 0.65      // 0...1 pore/micro-texture preservation (default 65% prevents plastic look)
    var skinTone: Float = 0        // -1...1 skin tone brightening & evening
    var darkCircles: Float = 0     // 0...1 under-eye tear trough softening
    var smileLines: Float = 0      // 0...1 nasolabial fold softening
    var eyeBrighten: Float = 0     // 0...1 iris contrast & catchlight
    var teethWhiten: Float = 0     // 0...1 natural yellow removal & whitening
    var faceSlim: Float = 0        // 0...0.35 subtle jawline contour tightening

    enum CodingKeys: String, CodingKey {
        case enabled, smooth, texture, skinTone, darkCircles, smileLines, eyeBrighten, teethWhiten, faceSlim
    }

    init(
        enabled: Bool = false,
        smooth: Float = 0,
        texture: Float = 0.65,
        skinTone: Float = 0,
        darkCircles: Float = 0,
        smileLines: Float = 0,
        eyeBrighten: Float = 0,
        teethWhiten: Float = 0,
        faceSlim: Float = 0
    ) {
        self.enabled = enabled
        self.smooth = smooth
        self.texture = texture
        self.skinTone = skinTone
        self.darkCircles = darkCircles
        self.smileLines = smileLines
        self.eyeBrighten = eyeBrighten
        self.teethWhiten = teethWhiten
        self.faceSlim = faceSlim
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        smooth = try c.decodeIfPresent(Float.self, forKey: .smooth) ?? 0
        texture = try c.decodeIfPresent(Float.self, forKey: .texture) ?? 0.65
        skinTone = try c.decodeIfPresent(Float.self, forKey: .skinTone) ?? 0
        darkCircles = try c.decodeIfPresent(Float.self, forKey: .darkCircles) ?? 0
        smileLines = try c.decodeIfPresent(Float.self, forKey: .smileLines) ?? 0
        eyeBrighten = try c.decodeIfPresent(Float.self, forKey: .eyeBrighten) ?? 0
        teethWhiten = try c.decodeIfPresent(Float.self, forKey: .teethWhiten) ?? 0
        faceSlim = min(0.35, max(0, try c.decodeIfPresent(Float.self, forKey: .faceSlim) ?? 0))
    }

    var isActive: Bool {
        enabled && (
            smooth > 0.0001 || abs(skinTone) > 0.0001 || darkCircles > 0.0001 ||
            smileLines > 0.0001 || eyeBrighten > 0.0001 || teethWhiten > 0.0001 ||
            faceSlim > 0.0001
        )
    }

    var hasChanges: Bool {
        enabled || smooth > 0.0001 || abs(texture - 0.65) > 0.0001 ||
        abs(skinTone) > 0.0001 || darkCircles > 0.0001 || smileLines > 0.0001 ||
        eyeBrighten > 0.0001 || teethWhiten > 0.0001 || faceSlim > 0.0001
    }
}

/// Classical physical optical lens bokeh profiles.
enum LensBokehProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case summilux50
    case noctilux50
    case zeissBiotar
    case zeissPlanar
    case bubble
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .summilux50: "徕卡 Summilux"
        case .noctilux50: "徕卡夜神"
        case .zeissBiotar: "蔡司旋焦"
        case .zeissPlanar: "蔡司 Planar"
        case .bubble: "泡泡焦外"
        case .standard: "标准多边形"
        }
    }

    var shortTitle: String {
        switch self {
        case .summilux50: "Summilux"
        case .noctilux50: "夜神"
        case .zeissBiotar: "旋焦"
        case .zeissPlanar: "Planar"
        case .bubble: "泡泡"
        case .standard: "标准"
        }
    }

    var defaultCatEye: Float {
        switch self {
        case .summilux50: 0.42
        case .noctilux50: 0.80
        case .zeissBiotar: 0.72
        case .zeissPlanar: 0.28
        case .bubble: 0.20
        case .standard: 0.12
        }
    }

    var defaultSwirl: Float {
        switch self {
        case .summilux50: 0.14
        case .noctilux50: 0.34
        case .zeissBiotar: 0.88
        case .zeissPlanar: 0.08
        case .bubble: 0.16
        case .standard: 0.0
        }
    }

    var defaultHighlightBoost: Float {
        switch self {
        case .summilux50: 0.45
        case .noctilux50: 0.65
        case .zeissBiotar: 0.58
        case .zeissPlanar: 0.35
        case .bubble: 0.82
        case .standard: 0.30
        }
    }

    var defaultChromatic: Float {
        switch self {
        case .summilux50: 0.22
        case .noctilux50: 0.42
        case .zeissBiotar: 0.30
        case .zeissPlanar: 0.15
        case .bubble: 0.28
        case .standard: 0.08
        }
    }

    var bladeCount: Int {
        switch self {
        case .summilux50: 9
        case .noctilux50: 11
        case .zeissBiotar: 11
        case .zeissPlanar: 9
        case .bubble: 0      // smooth circular Trioplan soap-bubble bokeh
        case .standard: 7
        }
    }

    var bladeRoundness: Float {
        switch self {
        case .summilux50: 0.72
        case .noctilux50: 0.85
        case .zeissBiotar: 0.80
        case .zeissPlanar: 0.60
        case .bubble: 1.0
        case .standard: 0.25
        }
    }

    /// Negative = creamy Gaussian-weighted center; Positive = soap-bubble bright outer ring.
    var sphericalRing: Float {
        switch self {
        case .summilux50: -0.45
        case .noctilux50: -0.30
        case .zeissBiotar: 0.32
        case .zeissPlanar: -0.15
        case .bubble: 0.92
        case .standard: 0.0
        }
    }
}

/// Physical 16-bit linear optical lens bokeh parameters.
struct BokehConfig: Equatable, Codable, Sendable {
    var enabled: Bool = false
    var lensProfile: LensBokehProfile = .summilux50
    var aperture: Float = 1.4          // f/0.95 ... f/8.0
    var focusX: Float = 0.5            // 0...1 normalized image X
    var focusY: Float = 0.5            // 0...1 normalized image Y
    var dofWidth: Float = 0.14         // 0.02...0.45
    var catEye: Float = LensBokehProfile.summilux50.defaultCatEye
    var swirl: Float = LensBokehProfile.summilux50.defaultSwirl
    var highlightBoost: Float = LensBokehProfile.summilux50.defaultHighlightBoost
    var chromatic: Float = LensBokehProfile.summilux50.defaultChromatic

    enum CodingKeys: String, CodingKey {
        case enabled, lensProfile, aperture, focusX, focusY, dofWidth, catEye, swirl, highlightBoost, chromatic
    }

    init(
        enabled: Bool = false,
        lensProfile: LensBokehProfile = .summilux50,
        aperture: Float = 1.4,
        focusX: Float = 0.5,
        focusY: Float = 0.5,
        dofWidth: Float = 0.14,
        catEye: Float? = nil,
        swirl: Float? = nil,
        highlightBoost: Float? = nil,
        chromatic: Float? = nil
    ) {
        self.enabled = enabled
        self.lensProfile = lensProfile
        self.aperture = aperture
        self.focusX = focusX
        self.focusY = focusY
        self.dofWidth = dofWidth
        self.catEye = catEye ?? lensProfile.defaultCatEye
        self.swirl = swirl ?? lensProfile.defaultSwirl
        self.highlightBoost = highlightBoost ?? lensProfile.defaultHighlightBoost
        self.chromatic = chromatic ?? lensProfile.defaultChromatic
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let profile = try c.decodeIfPresent(LensBokehProfile.self, forKey: .lensProfile) ?? .summilux50
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.lensProfile = profile
        self.aperture = min(8.0, max(0.95, try c.decodeIfPresent(Float.self, forKey: .aperture) ?? 1.4))
        self.focusX = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .focusX) ?? 0.5))
        self.focusY = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .focusY) ?? 0.5))
        self.dofWidth = min(0.45, max(0.02, try c.decodeIfPresent(Float.self, forKey: .dofWidth) ?? 0.14))
        self.catEye = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .catEye) ?? profile.defaultCatEye))
        self.swirl = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .swirl) ?? profile.defaultSwirl))
        self.highlightBoost = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .highlightBoost) ?? profile.defaultHighlightBoost))
        self.chromatic = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .chromatic) ?? profile.defaultChromatic))
    }

    mutating func applyProfileDefaults(_ profile: LensBokehProfile) {
        lensProfile = profile
        catEye = profile.defaultCatEye
        swirl = profile.defaultSwirl
        highlightBoost = profile.defaultHighlightBoost
        chromatic = profile.defaultChromatic
    }

    var isActive: Bool {
        enabled && aperture < 7.99
    }

    var hasChanges: Bool {
        enabled || lensProfile != .summilux50 || abs(aperture - 1.4) > 0.01 ||
        abs(focusX - 0.5) > 0.005 || abs(focusY - 0.5) > 0.005 ||
        abs(dofWidth - 0.14) > 0.005 ||
        abs(catEye - lensProfile.defaultCatEye) > 0.01 ||
        abs(swirl - lensProfile.defaultSwirl) > 0.01 ||
        abs(highlightBoost - lensProfile.defaultHighlightBoost) > 0.01 ||
        abs(chromatic - lensProfile.defaultChromatic) > 0.01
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
    var portrait = PortraitConfig()
    var bokeh = BokehConfig()

    enum CodingKeys: String, CodingKey {
        case strength, lightOn, colorOn, edgeOn, grainOn, grainID, grainIntensity, grainFormat, grainSize, grainSeed
        case exposure, brightness, contrast, highlights, shadows, whites, blacks
        case temperature, tint, hue, saturation, vibrance, curve
        case edgeID, edgeIntensity, edgePosition, edgeSeed
        case denoise, perspective, portrait, bokeh
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        strength = try c.decodeIfPresent(Int.self, forKey: .strength) ?? 100
        lightOn = try c.decodeIfPresent(Bool.self, forKey: .lightOn) ?? true
        colorOn = try c.decodeIfPresent(Bool.self, forKey: .colorOn) ?? true
        edgeOn = try c.decodeIfPresent(Bool.self, forKey: .edgeOn) ?? false
        grainOn = try c.decodeIfPresent(Bool.self, forKey: .grainOn) ?? false
        grainID = try c.decodeIfPresent(String.self, forKey: .grainID) ?? ""
        grainIntensity = try c.decodeIfPresent(Int.self, forKey: .grainIntensity) ?? 100
        grainFormat = try c.decodeIfPresent(Int.self, forKey: .grainFormat) ?? 0
        grainSize = try c.decodeIfPresent(Float.self, forKey: .grainSize) ?? 1
        grainSeed = try c.decodeIfPresent(Int64.self, forKey: .grainSeed) ?? 17
        exposure = try c.decodeIfPresent(Float.self, forKey: .exposure) ?? 0
        brightness = try c.decodeIfPresent(Int.self, forKey: .brightness) ?? 0
        contrast = try c.decodeIfPresent(Int.self, forKey: .contrast) ?? 0
        highlights = try c.decodeIfPresent(Int.self, forKey: .highlights) ?? 0
        shadows = try c.decodeIfPresent(Int.self, forKey: .shadows) ?? 0
        whites = try c.decodeIfPresent(Int.self, forKey: .whites) ?? 0
        blacks = try c.decodeIfPresent(Int.self, forKey: .blacks) ?? 0
        temperature = try c.decodeIfPresent(Int.self, forKey: .temperature) ?? 0
        tint = try c.decodeIfPresent(Int.self, forKey: .tint) ?? 0
        hue = try c.decodeIfPresent(Int.self, forKey: .hue) ?? 0
        saturation = try c.decodeIfPresent(Int.self, forKey: .saturation) ?? 0
        vibrance = try c.decodeIfPresent(Int.self, forKey: .vibrance) ?? 0
        curve = try c.decodeIfPresent(Int.self, forKey: .curve) ?? 0
        edgeID = try c.decodeIfPresent(String.self, forKey: .edgeID) ?? ""
        edgeIntensity = try c.decodeIfPresent(Int.self, forKey: .edgeIntensity) ?? 50
        edgePosition = try c.decodeIfPresent(Int.self, forKey: .edgePosition) ?? 0
        edgeSeed = try c.decodeIfPresent(Int64.self, forKey: .edgeSeed) ?? 0
        denoise = try c.decodeIfPresent(DenoiseConfig.self, forKey: .denoise) ?? DenoiseConfig()
        perspective = try c.decodeIfPresent(PerspectiveConfig.self, forKey: .perspective) ?? PerspectiveConfig()
        portrait = try c.decodeIfPresent(PortraitConfig.self, forKey: .portrait) ?? PortraitConfig()
        bokeh = try c.decodeIfPresent(BokehConfig.self, forKey: .bokeh) ?? BokehConfig()
    }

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
    mutating func resetPortrait() {
        portrait = PortraitConfig()
    }
    mutating func resetBokeh() {
        bokeh = BokehConfig()
    }
    mutating func resetAdjustments() {
        lightOn = true
        colorOn = true
        resetLight()
        resetColor()
        resetEdge()
        resetDenoise()
        resetPerspective()
        resetPortrait()
        resetBokeh()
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
    var hasPortraitChanges: Bool {
        portrait.hasChanges
    }
    var hasBokehChanges: Bool {
        bokeh.hasChanges
    }
    var hasAnyAdjustChanges: Bool {
        hasLightChanges || hasColorChanges || hasCurveChanges || hasEdgeChanges
            || hasDenoiseChanges || hasPerspectiveChanges || hasPortraitChanges || hasBokehChanges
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
            portrait = source.portrait
            bokeh = source.bokeh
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
