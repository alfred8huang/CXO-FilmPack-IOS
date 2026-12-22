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

/// Preset brush sizes for optional tap-to-remove blemish spots.
enum BlemishSpotBrushSize: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: "小"
        case .medium: "中"
        case .large: "大"
        }
    }

    /// Normalized radius relative to image width.
    var normalizedRadius: Float {
        switch self {
        case .small: 0.009
        case .medium: 0.016
        case .large: 0.026
        }
    }
}

/// 4-section PixelCake-style portrait workbench categories.
enum PortraitSectionTab: String, CaseIterable, Identifiable, Sendable {
    case blemish
    case skin
    case face
    case body

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blemish: "祛瑕"
        case .skin: "磨皮肤色"
        case .face: "面部"
        case .body: "瘦身"
        }
    }
}

/// Skin smoothing algorithm mode for portrait retouching.
enum PortraitSmoothMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case neutralGray
    case frequencySeparation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .neutralGray: "中性灰"
        case .frequencySeparation: "高低频"
        }
    }
}

/// Optional manual tap-to-remove blemish spot in normalized [0, 1] top-left image coordinates.
struct BlemishSpot: Equatable, Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var x: Float
    var y: Float
    var radius: Float

    enum CodingKeys: String, CodingKey {
        case id, x, y, radius
    }

    init(id: UUID = UUID(), x: Float, y: Float, radius: Float) {
        self.id = id
        self.x = x
        self.y = y
        self.radius = radius
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        x = try c.decodeIfPresent(Float.self, forKey: .x) ?? 0.5
        y = try c.decodeIfPresent(Float.self, forKey: .y) ?? 0.5
        radius = try c.decodeIfPresent(Float.self, forKey: .radius) ?? 0.015
    }
}

/// PixelCake-grade 4-section portrait & full-body retouching parameters.
struct PortraitConfig: Equatable, Codable, Sendable {
    var enabled: Bool = false

    // ① 面部祛瑕疵 (Pass 1, before skin smoothing)
    var acne: Float = 0              // 0...1 auto acne & red blemish removal
    var freckles: Float = 0          // 0...1 auto freckle/spot removal (separate from acne)
    var deShine: Float = 0           // 0...1 oil/specular shine removal on skin
    var wrinkles: Float = 0          // 0...1 forehead & crow's-feet fine wrinkle reduction
    var blemishSpots: [BlemishSpot] = []
    var darkCircles: Float = 0       // 0...1 under-eye tear trough softening (preserves aegyo-sal)
    var smileLines: Float = 0        // 0...1 nasolabial fold softening

    // ② 皮肤磨皮与肤色 (Pass 2)
    var smoothMode: PortraitSmoothMode = .neutralGray
    var smooth: Float = 0            // 0...1 neutral-gray or frequency-separation skin smoothing
    var texture: Float = 0.65        // 0...1 pore/micro-texture preservation (default 65% prevents plastic look)
    var skinTone: Float = 0          // -1...1 skin tone brightening & evening
    var skinEven: Float = 0          // 0...1 Oklch hue evening (reduces local redness/yellowness drift)
    var skinSatEven: Float = 0       // 0...1 Oklch chroma/saturation evening (reduces uneven blotchy saturation)
    var skinShadowLift: Float = 0    // 0...1 gentle low-frequency shadow softening on skin (preserves pores/structure)
    var skinRosy: Float = 0          // 0...1 healthy natural rosy glow

    // ③ 面部自动重塑 & 眼牙气色 (Pass 3)
    var faceSlim: Float = 0          // 0...1 multi-point jawline tightening
    var vFace: Float = 0             // 0...1 lower jaw angle / V-face taper
    var cheekboneSlim: Float = 0     // 0...1 outer cheekbone contour refinement
    var eyeEnlarge: Float = 0        // 0...1 subtle natural eye enlargement (capped <= 12%)
    var eyeBrighten: Float = 0       // 0...1 iris contrast & catchlight
    var teethWhiten: Float = 0       // 0...1 natural yellow removal & whitening
    var lipTint: Float = 0           // 0...1 natural healthy lip tint

    // ④ 一键身材瘦身 / 全身美型 (Pass 4, skeleton-driven + anti-warp background protection)
    var bodySlim: Float = 0          // 0...1 one-tap proportional overall slimming
    var waistSlim: Float = 0         // 0...1 automatic waist slimming
    var legLengthen: Float = 0       // 0...1 natural leg lengthening (hip-to-ankle only)
    var headShrink: Float = 0        // 0...1 subtle head shrink anchored at neck (<= 8%)
    var limbSlim: Float = 0          // 0...1 arms, thighs & calves slimming

    enum CodingKeys: String, CodingKey {
        case enabled
        case acne, freckles, deShine, wrinkles, blemishSpots, darkCircles, smileLines
        case smoothMode, smooth, texture, skinTone, skinEven, skinSatEven, skinShadowLift, skinRosy
        case faceSlim, vFace, cheekboneSlim, eyeEnlarge, eyeBrighten, teethWhiten, lipTint
        case bodySlim, waistSlim, legLengthen, headShrink, limbSlim
    }

    init(
        enabled: Bool = false,
        acne: Float = 0,
        freckles: Float = 0,
        deShine: Float = 0,
        wrinkles: Float = 0,
        blemishSpots: [BlemishSpot] = [],
        darkCircles: Float = 0,
        smileLines: Float = 0,
        smoothMode: PortraitSmoothMode = .neutralGray,
        smooth: Float = 0,
        texture: Float = 0.65,
        skinTone: Float = 0,
        skinEven: Float = 0,
        skinSatEven: Float = 0,
        skinShadowLift: Float = 0,
        skinRosy: Float = 0,
        faceSlim: Float = 0,
        vFace: Float = 0,
        cheekboneSlim: Float = 0,
        eyeEnlarge: Float = 0,
        eyeBrighten: Float = 0,
        teethWhiten: Float = 0,
        lipTint: Float = 0,
        bodySlim: Float = 0,
        waistSlim: Float = 0,
        legLengthen: Float = 0,
        headShrink: Float = 0,
        limbSlim: Float = 0
    ) {
        self.enabled = enabled
        self.acne = acne
        self.freckles = freckles
        self.deShine = deShine
        self.wrinkles = wrinkles
        self.blemishSpots = blemishSpots
        self.darkCircles = darkCircles
        self.smileLines = smileLines
        self.smoothMode = smoothMode
        self.smooth = smooth
        self.texture = texture
        self.skinTone = skinTone
        self.skinEven = skinEven
        self.skinSatEven = skinSatEven
        self.skinShadowLift = skinShadowLift
        self.skinRosy = skinRosy
        self.faceSlim = faceSlim
        self.vFace = vFace
        self.cheekboneSlim = cheekboneSlim
        self.eyeEnlarge = eyeEnlarge
        self.eyeBrighten = eyeBrighten
        self.teethWhiten = teethWhiten
        self.lipTint = lipTint
        self.bodySlim = bodySlim
        self.waistSlim = waistSlim
        self.legLengthen = legLengthen
        self.headShrink = headShrink
        self.limbSlim = limbSlim
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false

        acne = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .acne) ?? 0))
        freckles = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .freckles) ?? 0))
        deShine = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .deShine) ?? 0))
        wrinkles = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .wrinkles) ?? 0))
        blemishSpots = try c.decodeIfPresent([BlemishSpot].self, forKey: .blemishSpots) ?? []
        darkCircles = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .darkCircles) ?? 0))
        smileLines = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .smileLines) ?? 0))

        smoothMode = try c.decodeIfPresent(PortraitSmoothMode.self, forKey: .smoothMode) ?? .neutralGray
        smooth = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .smooth) ?? 0))
        texture = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .texture) ?? 0.65))
        skinTone = min(1, max(-1, try c.decodeIfPresent(Float.self, forKey: .skinTone) ?? 0))
        skinEven = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .skinEven) ?? 0))
        skinSatEven = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .skinSatEven) ?? 0))
        skinShadowLift = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .skinShadowLift) ?? 0))
        skinRosy = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .skinRosy) ?? 0))

        faceSlim = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .faceSlim) ?? 0))
        vFace = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .vFace) ?? 0))
        cheekboneSlim = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .cheekboneSlim) ?? 0))
        eyeEnlarge = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .eyeEnlarge) ?? 0))
        eyeBrighten = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .eyeBrighten) ?? 0))
        teethWhiten = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .teethWhiten) ?? 0))
        lipTint = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .lipTint) ?? 0))

        bodySlim = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .bodySlim) ?? 0))
        waistSlim = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .waistSlim) ?? 0))
        legLengthen = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .legLengthen) ?? 0))
        headShrink = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .headShrink) ?? 0))
        limbSlim = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .limbSlim) ?? 0))
    }

    var hasBlemishWork: Bool {
        acne > 0.0001 || freckles > 0.0001 || deShine > 0.0001 || wrinkles > 0.0001 ||
        !blemishSpots.isEmpty || darkCircles > 0.0001 || smileLines > 0.0001
    }

    var hasSkinWork: Bool {
        smooth > 0.0001 || abs(skinTone) > 0.0001 || skinEven > 0.0001 ||
        skinSatEven > 0.0001 || skinShadowLift > 0.0001 || skinRosy > 0.0001
    }

    var hasFaceReshapeWork: Bool {
        faceSlim > 0.0001 || vFace > 0.0001 || cheekboneSlim > 0.0001 || eyeEnlarge > 0.0001
    }

    var hasFaceFeatureWork: Bool {
        eyeBrighten > 0.0001 || teethWhiten > 0.0001 || lipTint > 0.0001
    }

    var hasBodyWork: Bool {
        bodySlim > 0.0001 || waistSlim > 0.0001 || legLengthen > 0.0001 ||
        headShrink > 0.0001 || limbSlim > 0.0001
    }

    var isActive: Bool {
        enabled && (
            hasBlemishWork || hasSkinWork || hasFaceReshapeWork || hasFaceFeatureWork || hasBodyWork
        )
    }

    var hasBlemishChanges: Bool {
        hasBlemishWork
    }

    var hasSkinChanges: Bool {
        smoothMode != .neutralGray || hasSkinWork || abs(texture - 0.65) > 0.0001
    }

    var hasFaceChanges: Bool {
        hasFaceReshapeWork || hasFaceFeatureWork
    }

    var hasBodyChanges: Bool {
        hasBodyWork
    }

    var hasChanges: Bool {
        enabled || hasBlemishChanges || hasSkinChanges || hasFaceChanges || hasBodyChanges
    }

    mutating func resetBlemish() {
        acne = 0
        freckles = 0
        deShine = 0
        wrinkles = 0
        blemishSpots = []
        darkCircles = 0
        smileLines = 0
    }

    mutating func resetSkin() {
        smoothMode = .neutralGray
        smooth = 0
        texture = 0.65
        skinTone = 0
        skinEven = 0
        skinSatEven = 0
        skinShadowLift = 0
        skinRosy = 0
    }

    mutating func resetFace() {
        faceSlim = 0
        vFace = 0
        cheekboneSlim = 0
        eyeEnlarge = 0
        eyeBrighten = 0
        teethWhiten = 0
        lipTint = 0
    }

    mutating func resetBody() {
        bodySlim = 0
        waistSlim = 0
        legLengthen = 0
        headShrink = 0
        limbSlim = 0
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

/// Export super-resolution target scale (Off / 2× / 4×).
enum SuperResScale: Int, CaseIterable, Identifiable, Codable, Sendable {
    case off = 0
    case x2 = 2
    case x4 = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: "关闭"
        case .x2: "2×"
        case .x4: "4×"
        }
    }

    var title: String { label }

    var factor: Int { rawValue }
}

/// PurePhoto-SPAN 16-bit Display P3 AI Super-Resolution parameters (export-only, 50MP cap).
struct SuperResConfig: Equatable, Codable, Sendable {
    var scale: SuperResScale = .off
    var detail: Float = 0.75   // 0...1 linear luminance detail transfer strength (default 75%)

    /// Backward-compatible toggle accessor (false = .off, true = .x2 if currently off).
    var enabled: Bool {
        get { scale != .off }
        set {
            if newValue {
                if scale == .off { scale = .x2 }
            } else {
                scale = .off
            }
        }
    }

    enum CodingKeys: String, CodingKey {
        case scale, enabled, detail
    }

    init(scale: SuperResScale = .off, detail: Float = 0.75) {
        self.scale = scale
        self.detail = detail
    }

    init(enabled: Bool, detail: Float = 0.75) {
        self.scale = enabled ? .x2 : .off
        self.detail = detail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let decodedScale = try c.decodeIfPresent(SuperResScale.self, forKey: .scale) {
            scale = decodedScale
        } else {
            let legacyEnabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            scale = legacyEnabled ? .x2 : .off
        }
        detail = min(1, max(0, try c.decodeIfPresent(Float.self, forKey: .detail) ?? 0.75))
    }

    func encode(to encoder: Swift.Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scale, forKey: .scale)
        try c.encode(scale != .off, forKey: .enabled)
        try c.encode(detail, forKey: .detail)
    }

    var isActive: Bool { scale != .off }

    var hasChanges: Bool {
        scale != .off || abs(detail - 0.75) > 0.001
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
    var superRes = SuperResConfig()
    var watermark: Watermark? = nil

    enum CodingKeys: String, CodingKey {
        case strength, lightOn, colorOn, edgeOn, grainOn, grainID, grainIntensity, grainFormat, grainSize, grainSeed
        case exposure, brightness, contrast, highlights, shadows, whites, blacks
        case temperature, tint, hue, saturation, vibrance, curve
        case edgeID, edgeIntensity, edgePosition, edgeSeed
        case denoise, perspective, portrait, bokeh, superRes, watermark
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
        superRes = try c.decodeIfPresent(SuperResConfig.self, forKey: .superRes) ?? SuperResConfig()
        watermark = try c.decodeIfPresent(Watermark.self, forKey: .watermark)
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
    mutating func resetSuperRes() {
        superRes = SuperResConfig()
    }
    mutating func resetWatermark() {
        watermark = nil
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
        resetSuperRes()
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
    var hasSuperResChanges: Bool {
        superRes.hasChanges
    }
    var hasWatermarkChanges: Bool {
        watermark != nil
    }
    var hasAnyAdjustChanges: Bool {
        hasLightChanges || hasColorChanges || hasCurveChanges || hasEdgeChanges
            || hasDenoiseChanges || hasPerspectiveChanges || hasPortraitChanges || hasBokehChanges
            || hasSuperResChanges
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
            superRes = source.superRes
        }
        if modules.contains(.watermark) {
            watermark = source.watermark
        }
    }
}

/// Bitmask of edit modules for selective copy/paste/sync.
struct CopyModules: OptionSet, Equatable {
    let rawValue: Int
    static let film = CopyModules(rawValue: 1 << 0)
    static let grain = CopyModules(rawValue: 1 << 1)
    static let adjustAndEdge = CopyModules(rawValue: 1 << 2)
    static let watermark = CopyModules(rawValue: 1 << 3)
    static let all: CopyModules = [.film, .grain, .adjustAndEdge, .watermark]

    var label: String {
        if self == .all { return "全部设置" }
        var parts: [String] = []
        if contains(.film) { parts.append("胶片与强度") }
        if contains(.grain) { parts.append("颗粒") }
        if contains(.adjustAndEdge) { parts.append("调色与边缘") }
        if contains(.watermark) { parts.append("装裱") }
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
    var format: OutputFormat = .jpeg
    var quality = 98
    var maxEdge = 0                    // 0 = original size
    var stripGPS = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sheetFormat = try c.decodeIfPresent(SheetFormat.self, forKey: .sheetFormat) ?? .f135
        sheetColumns = try c.decodeIfPresent(Int.self, forKey: .sheetColumns) ?? 4
        sheetVertical = try c.decodeIfPresent(Bool.self, forKey: .sheetVertical) ?? false
        format = try c.decodeIfPresent(OutputFormat.self, forKey: .format) ?? .jpeg
        quality = try c.decodeIfPresent(Int.self, forKey: .quality) ?? 98
        maxEdge = try c.decodeIfPresent(Int.self, forKey: .maxEdge) ?? 0
        stripGPS = try c.decodeIfPresent(Bool.self, forKey: .stripGPS) ?? false
    }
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
