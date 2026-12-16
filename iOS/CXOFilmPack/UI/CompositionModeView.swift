import SwiftUI
import UIKit

enum CompositionTab: String, CaseIterable, Identifiable {
    case frame = "画幅"
    case perspective = "透视"
    var id: String { rawValue }
}

struct CompositionAspectOption: Identifiable, Equatable {
    let id: String
    let label: String
    let ratio: Double?
    let isFree: Bool

    static let all: [CompositionAspectOption] = [
        .init(id: "orig", label: "原图", ratio: nil, isFree: false),
        .init(id: "free", label: "自由", ratio: nil, isFree: true),
        .init(id: "3:2", label: "3:2", ratio: 3.0 / 2.0, isFree: false),
        .init(id: "4:3", label: "4:3", ratio: 4.0 / 3.0, isFree: false),
        .init(id: "16:9", label: "16:9", ratio: 16.0 / 9.0, isFree: false),
        .init(id: "1:1", label: "1:1", ratio: 1.0, isFree: false),
        .init(id: "6:7", label: "6:7", ratio: 6.0 / 7.0, isFree: false),
        .init(id: "4:5", label: "4:5", ratio: 4.0 / 5.0, isFree: false),
        .init(id: "5:7", label: "5:7", ratio: 5.0 / 7.0, isFree: false),
        .init(id: "xpan", label: "XPan 65:24", ratio: 65.0 / 24.0, isFree: false),
        .init(id: "2.39:1", label: "2.39:1", ratio: 2.39, isFree: false),
        .init(id: "2:1", label: "2:1", ratio: 2.0, isFree: false),
    ]
}

private enum CompositionPerspectiveMode: String, CaseIterable, Identifiable {
    case off = "关闭"
    case vertical = "垂直"
    case horizontal = "水平"
    case auto = "自动"
    case manual = "手动"

    var id: String { rawValue }

    var backendMode: PerspectiveConfig.Mode {
        switch self {
        case .off: .off
        case .vertical: .vertical
        case .horizontal: .horizontal
        case .auto: .auto
        case .manual: .manual
        }
    }

    var isAutoAssisted: Bool {
        self == .vertical || self == .horizontal || self == .auto
    }

    static func from(_ config: PerspectiveConfig) -> CompositionPerspectiveMode {
        switch config.mode {
        case .off: return .off
        case .vertical: return .vertical
        case .horizontal: return .horizontal
        case .auto: return .auto
        case .manual: return .manual
        case .full:
            let pureManualZero = config.manual_pitch == 0 && config.manual_roll == 0 && config.manual_yaw == 0
            return pureManualZero ? .off : .auto
        }
    }
}

private enum PerspectiveAxis: String, CaseIterable, Identifiable {
    case roll = "拉直"
    case pitch = "垂直"
    case yaw = "水平"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .roll: "dial.medium"
        case .pitch: "trapezoid.and.line.horizontal"
        case .yaw: "trapezoid.and.line.vertical"
        }
    }
}

/// Real-time 60fps GPU 3D perspective/rotation preview while dragging dials or sliders.
private struct LivePerspectiveEffect: GeometryEffect {
    var pitchDeg: Double
    var yawDeg: Double
    var rollDeg: Double
    var autoScale: Bool

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(pitchDeg, AnimatablePair(yawDeg, rollDeg)) }
        set {
            pitchDeg = newValue.first
            yawDeg = newValue.second.first
            rollDeg = newValue.second.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let hasTransform = abs(pitchDeg) > 0.001 || abs(yawDeg) > 0.001 || abs(rollDeg) > 0.001
        guard hasTransform, size.width > 1, size.height > 1 else {
            return ProjectionTransform(.identity)
        }
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        let focal = hypot(size.width, size.height) * 0.85
        var t = CATransform3DIdentity
        t.m34 = -1.0 / max(200, focal)

        let pitchRad = CGFloat(-pitchDeg * .pi / 180.0)
        let yawRad = CGFloat(-yawDeg * .pi / 180.0)
        let rollRad = CGFloat(rollDeg * .pi / 180.0)

        let scale: CGFloat
        if autoScale {
            let absZ = abs(rollRad)
            let aspect = max(size.width / size.height, size.height / size.width)
            let rotScale = cos(absZ) + sin(absZ) * aspect
            let perspScale = 1.0 + (abs(pitchRad) + abs(yawRad)) * 0.55
            scale = min(2.4, max(1.0, rotScale * perspScale))
        } else {
            scale = 1.0
        }

        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DRotate(t, rollRad, 0, 0, 1)
        t = CATransform3DRotate(t, pitchRad, 1, 0, 0)
        t = CATransform3DRotate(t, yawRad, 0, 1, 0)

        let toOrigin = CGAffineTransform(translationX: -cx, y: -cy)
        let fromOrigin = CGAffineTransform(translationX: cx, y: cy)
        return ProjectionTransform(toOrigin)
            .concatenating(ProjectionTransform(t))
            .concatenating(ProjectionTransform(fromOrigin))
    }
}

/// Full-screen darkroom composition mode (Apple Photos / Mantis style):
/// - Always displays the full uncropped (perspective-corrected & rotated) image while cropping
///   so handles can expand/contract freely at 60fps with zero backend stutter.
/// - Supports opposite-corner anchored handle dragging, interior crop-frame panning, pinch-to-zoom,
///   double-tap reset, instant animated aspect presets, 3-axis perspective dials, 90° rotation,
///   long-press original comparison, and floating Liquid Glass chrome.
struct CompositionModeView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var activeTab: CompositionTab = .frame
    @State private var activeAxis: PerspectiveAxis = .roll
    @State private var selectedAspectID: String = "orig"
    @State private var isFreeAspect = false
    /// Target aspect ratio (nil when "原图" or "自由"); kept locally for instant 60fps cropping.
    @State private var targetAspect: Double? = nil

    @State private var isDraggingDial = false
    @State private var isDraggingStrength = false
    @State private var isDraggingCrop = false
    @State private var isComparingOriginal = false

    // Local 60fps draft values (committed to model.look.perspective only on release).
    @State private var draftRotation: Double? = nil
    @State private var draftPitch: Double? = nil
    @State private var draftRoll: Double? = nil
    @State private var draftYaw: Double? = nil
    @State private var draftStrength: Double? = nil

    // Snapshot of rendered perspective angles at drag start for delta GPU preview.
    @State private var previewBaseRotation: Double? = nil
    @State private var previewBasePitch: Double? = nil
    @State private var previewBaseRoll: Double? = nil
    @State private var previewBaseYaw: Double? = nil
    @State private var previewBaseStrength: Double? = nil

    // Normalized crop box (0...1 in the full uncropped canvas coordinates).
    @State private var cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)

    private var showArchitecturalGrid: Bool {
        isDraggingDial || isDraggingStrength || isDraggingCrop
    }

    private var isCropModified: Bool {
        abs(cropBox.minX) > 0.002 || abs(cropBox.minY) > 0.002
            || abs(cropBox.width - 1.0) > 0.002 || abs(cropBox.height - 1.0) > 0.002
            || targetAspect != nil
    }

    private var hasChanges: Bool {
        model.look.perspective != PerspectiveConfig() || isCropModified
    }

    private var displayImage: UIImage? {
        if isComparingOriginal {
            return model.original ?? model.result
        }
        return model.result ?? model.original
    }

    private var sourcePixelSize: (width: Double, height: Double) {
        if let size = model.currentPhoto?.source.pixelSize, size.width > 0, size.height > 0 {
            return (Double(size.width), Double(size.height))
        }
        if let img = displayImage, img.size.width > 0, img.size.height > 0 {
            return (Double(img.size.width), Double(img.size.height))
        }
        return (1500, 1000)
    }

    /// Aspect ratio of the current uncropped (rotated) canvas.
    private var canvasAspectRatio: Double {
        let sz = sourcePixelSize
        let qt = model.look.perspective.normalizedQuarterTurns
        return (qt % 2 == 1) ? (sz.height / max(1, sz.width)) : (sz.width / max(1, sz.height))
    }

    // MARK: - Effective Values & Live Preview Deltas

    private var currentRenderedRotation: Double {
        model.look.perspective.rotation_deg
    }

    private func currentRenderedAxisAngle(_ axis: PerspectiveAxis) -> Double {
        let p = model.look.perspective
        let pose = model.currentPose
        switch axis {
        case .pitch:
            if let manual = p.manual_pitch { return manual }
            if p.mode == .off || p.mode == .manual || p.mode == .horizontal { return 0 }
            return pose?.pitch_deg ?? 0
        case .roll:
            if let manual = p.manual_roll { return manual }
            if p.mode == .off || p.mode == .manual { return 0 }
            return pose?.roll_deg ?? 0
        case .yaw:
            if let manual = p.manual_yaw { return manual }
            if p.mode == .off || p.mode == .manual || p.mode == .vertical { return 0 }
            return pose?.yaw_deg ?? 0
        }
    }

    private func displayedAxisAngle(_ axis: PerspectiveAxis) -> Double {
        switch axis {
        case .roll: draftRoll ?? currentRenderedAxisAngle(.roll)
        case .pitch: draftPitch ?? currentRenderedAxisAngle(.pitch)
        case .yaw: draftYaw ?? currentRenderedAxisAngle(.yaw)
        }
    }

    private var displayedRotation: Double {
        draftRotation ?? currentRenderedRotation
    }

    private var displayedStrength: Double {
        draftStrength ?? model.look.perspective.strength
    }

    private var livePreviewDelta: (pitch: Double, yaw: Double, roll: Double) {
        guard !isComparingOriginal else { return (0, 0, 0) }
        let p = model.look.perspective
        let scaleFactor: Double = (p.mode == .manual || p.mode == .off) ? 1.0 : displayedStrength
        let baseScaleFactor: Double = (p.mode == .manual || p.mode == .off) ? 1.0 : (previewBaseStrength ?? p.strength)

        let rotDelta = (draftRotation ?? (previewBaseRotation ?? currentRenderedRotation))
            - (previewBaseRotation ?? currentRenderedRotation)

        let curPitch = (draftPitch ?? (previewBasePitch ?? currentRenderedAxisAngle(.pitch))) * scaleFactor
        let basePitch = (previewBasePitch ?? currentRenderedAxisAngle(.pitch)) * baseScaleFactor
        let pitchDelta = (draftPitch != nil || draftStrength != nil) ? (curPitch - basePitch) : 0

        let curYaw = (draftYaw ?? (previewBaseYaw ?? currentRenderedAxisAngle(.yaw))) * scaleFactor
        let baseYaw = (previewBaseYaw ?? currentRenderedAxisAngle(.yaw)) * baseScaleFactor
        let yawDelta = (draftYaw != nil || draftStrength != nil) ? (curYaw - baseYaw) : 0

        let curRoll = (draftRoll ?? (previewBaseRoll ?? currentRenderedAxisAngle(.roll))) * scaleFactor
        let baseRoll = (previewBaseRoll ?? currentRenderedAxisAngle(.roll)) * baseScaleFactor
        let rollPerspDelta = (draftRoll != nil || draftStrength != nil) ? (curRoll - baseRoll) : 0

        return (pitch: pitchDelta, yaw: yawDelta, roll: rotDelta - rollPerspDelta)
    }

    private var liveCropBadgeText: String {
        let sz = sourcePixelSize
        let qt = model.look.perspective.normalizedQuarterTurns
        let rw = (qt % 2 == 1) ? sz.height : sz.width
        let rh = (qt % 2 == 1) ? sz.width : sz.height
        let outW = max(1, Int((rw * Double(cropBox.width)).rounded()))
        let outH = max(1, Int((rh * Double(cropBox.height)).rounded()))
        return "\(outW) × \(outH)"
    }

    var body: some View {
        GeometryReader { geo in
            let isPad = sizeClass == .regular
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: isPad, breathingRoom: 6)
            let bottomPad = LayoutSafeClearance.bottom(safeAreaBottom: geo.safeAreaInsets.bottom, isPad: isPad, defaultPadding: 12)

            ZStack {
                Color(white: 0.04).ignoresSafeArea()

                VStack(spacing: 0) {
                    topBar(topPadding: topPad, isPad: isPad)

                    canvasArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    bottomControls(bottomPadding: bottomPad, isPad: isPad)
                }
            }
        }
        .onAppear { restoreCropStateFromModel() }
        .onChange(of: model.renderVersion) { _, _ in
            if !isDraggingDial && !isDraggingStrength {
                clearDrafts()
            }
        }
    }

    // MARK: - Floating Liquid Glass Top Bar

    private func topBar(topPadding: CGFloat, isPad: Bool) -> some View {
        GlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    clearDrafts()
                    model.cancelCompositionMode()
                } label: {
                    Text("取消")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 58, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glass(in: Capsule(), interactive: true)

                Spacer(minLength: 6)

                if isPad {
                    Text("构图与透视")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .glass(in: Capsule())

                    Spacer(minLength: 6)
                }

                // Long-press compare original button (44x44 HIG touch target)
                Image(systemName: isComparingOriginal ? "eye.fill" : "eye")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isComparingOriginal ? Color.white : Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glass(in: Circle(), interactive: true, tint: isComparingOriginal ? Color.accentColor : nil)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !isComparingOriginal {
                                    isComparingOriginal = true
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                            }
                            .onEnded { _ in
                                isComparingOriginal = false
                            }
                    )
                    .accessibilityLabel("长按对比原图")

                Button {
                    clearDrafts()
                    model.resetComposition()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selectedAspectID = "orig"
                        isFreeAspect = false
                        targetAspect = nil
                        cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
                    }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Text("重置")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(hasChanges ? Color.primary : Color.secondary.opacity(0.45))
                        .padding(.horizontal, 14)
                        .frame(minWidth: 56, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges)
                .glass(in: Capsule(), interactive: true)

                Button {
                    commitAllAndFinish()
                } label: {
                    Text("完成")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minWidth: 62, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glass(in: Capsule(), interactive: true, tint: Color.accentColor)
            }
        }
        .padding(.horizontal, isPad ? 20 : 14)
        .padding(.top, topPadding)
        .padding(.bottom, 6)
    }

    // MARK: - Full-Screen Canvas & Mantis-Style Crop Overlay

    private var canvasArea: some View {
        GeometryReader { geo in
            let container = geo.size
            // Generous inset keeps outer corner/edge handles well clear of system edge-swipe gestures.
            let inset: CGFloat = 28
            let availW = max(40, container.width - inset * 2)
            let availH = max(40, container.height - inset * 2)
            let imgSize = displayImage?.size ?? CGSize(width: 3, height: 2)
            let imgRatio = max(0.05, imgSize.width / max(1, imgSize.height))
            let fitSize: CGSize = {
                if availW / availH > imgRatio {
                    return CGSize(width: availH * imgRatio, height: availH)
                } else {
                    return CGSize(width: availW, height: availW / imgRatio)
                }
            }()
            let imgOrigin = CGPoint(
                x: (container.width - fitSize.width) / 2,
                y: (container.height - fitSize.height) / 2
            )
            let imgRect = CGRect(origin: imgOrigin, size: fitSize)
            let delta = livePreviewDelta

            ZStack {
                if let image = displayImage {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitSize.width, height: fitSize.height)
                        .modifier(
                            LivePerspectiveEffect(
                                pitchDeg: delta.pitch,
                                yawDeg: delta.yaw,
                                rollDeg: delta.roll,
                                autoScale: model.look.perspective.auto_crop
                            )
                        )
                        .clipped()
                        .position(x: imgRect.midX, y: imgRect.midY)
                }

                if !isComparingOriginal {
                    CropOverlayView(
                        imageRect: imgRect,
                        cropBox: $cropBox,
                        isDraggingCrop: $isDraggingCrop,
                        lockedAspect: activeLockedAspectForOverlay(imageAspect: Double(imgRatio)),
                        denseGrid: showArchitecturalGrid,
                        onDoubleTapReset: {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                if let locked = activeLockedAspectForOverlay(imageAspect: Double(imgRatio)) {
                                    cropBox = centeredCropBox(forAspect: locked, inImageAspect: Double(imgRatio))
                                } else {
                                    cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
                                }
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                    )
                }
            }
            .overlay(alignment: .top) {
                if isComparingOriginal {
                    Text("原图")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                } else if isDraggingCrop {
                    Text(liveCropBadgeText)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.isRendering {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(8)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.14), value: model.isRendering)
            .animation(.easeInOut(duration: 0.12), value: isComparingOriginal)
            .animation(.easeInOut(duration: 0.12), value: isDraggingCrop)
        }
    }

    // MARK: - Floating Liquid Glass Bottom Dock

    private func bottomControls(bottomPadding: CGFloat, isPad: Bool) -> some View {
        VStack(spacing: 10) {
            // Segmented tab switcher (Frame / Perspective) — 44pt minHeight
            HStack(spacing: 6) {
                ForEach(CompositionTab.allCases) { tab in
                    let selected = activeTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            activeTab = tab
                        }
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        Text(tab.rawValue)
                            .font(.subheadline.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.black : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                selected ? Color.accentColor : Color.white.opacity(0.07),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            if activeTab == .frame {
                frameTabBody
            } else {
                perspectiveTabBody
            }
        }
        .padding(.bottom, 12)
        .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .frame(maxWidth: isPad ? 680 : .infinity)
        .padding(.horizontal, isPad ? 20 : 10)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Frame Tab (Aspect Capsules + 90° Rotate + Flip + 60fps Tick Rotation Dial)

    private var frameTabBody: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(CompositionAspectOption.all) { option in
                            let selected = selectedAspectID == option.id
                            Button {
                                applyAspectOption(option)
                            } label: {
                                Text(option.label)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(selected ? Color.black : Color.primary)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                                    .background(
                                        selected ? Color.accentColor : Color.white.opacity(0.08),
                                        in: Capsule()
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 4)
                }

                // 90° Clockwise Rotate button (44x44 HIG target)
                Button {
                    rotate90Degrees()
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(model.look.perspective.normalizedQuarterTurns != 0 ? Color.accentColor : Color.primary)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.09), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("顺时针旋转 90 度")

                // Aspect orientation flip button (44x44 HIG target)
                Button {
                    flipAspectOrientation()
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.09), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .accessibilityLabel("横竖翻转")
            }

            RotationDialView(
                angle: Binding(
                    get: { displayedRotation },
                    set: { newValue in
                        if previewBaseRotation == nil {
                            previewBaseRotation = currentRenderedRotation
                        }
                        draftRotation = newValue
                    }
                ),
                isDragging: $isDraggingDial,
                onCommit: { finalAngle in
                    model.look.perspective.rotation_deg = finalAngle
                }
            )
            .padding(.horizontal, 14)
        }
    }

    // MARK: - Perspective Tab (5 Modes + Auto Controls + Always-Visible 3-Axis Apple Photos Dials)

    private var perspectiveTabBody: some View {
        @Bindable var m = model
        let currentMode = CompositionPerspectiveMode.from(m.look.perspective)

        return VStack(spacing: 10) {
            // Mode bar: 关闭 / 垂直 / 水平 / 自动 / 手动 (all >= 44pt height)
            HStack(spacing: 5) {
                ForEach(CompositionPerspectiveMode.allCases) { mode in
                    let selected = currentMode == mode
                    Button {
                        selectPerspectiveMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.black : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                selected ? Color.accentColor : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)

            // Auto-mode strength slider & detected pose controls
            if currentMode.isAutoAssisted {
                VStack(spacing: 6) {
                    CommitOnReleaseSlider(
                        title: "矫正强度",
                        value: Binding(
                            get: { displayedStrength },
                            set: { newVal in
                                if previewBaseStrength == nil {
                                    previewBaseStrength = model.look.perspective.strength
                                }
                                draftStrength = newVal
                            }
                        ),
                        range: 0...1,
                        step: 0.01,
                        defaultValue: 0.85,
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        isDragging: $isDraggingStrength,
                        onCommit: { finalStrength in
                            model.look.perspective.strength = finalStrength
                        }
                    )

                    HStack(spacing: 8) {
                        Button {
                            m.look.perspective.auto_crop.toggle()
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: m.look.perspective.auto_crop ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(m.look.perspective.auto_crop ? Color.accentColor : Color.secondary)
                                Text("自动去黑边")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        if let pose = model.currentPose, pose.confidence > 0 {
                            Text(String(format: "%+.1f°/%+.1f°/%+.1f°",
                                        pose.pitch_deg, pose.roll_deg, pose.yaw_deg))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Button {
                                clearDrafts()
                                model.lockCurrentPoseToManual()
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Text("锁定为手动")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 44)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 14)
            } else if currentMode == .manual {
                HStack(spacing: 8) {
                    Button {
                        m.look.perspective.auto_crop.toggle()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: m.look.perspective.auto_crop ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(m.look.perspective.auto_crop ? Color.accentColor : Color.secondary)
                            Text("自动去黑边")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if m.look.perspective.hasManualAngles {
                        Button {
                            clearDrafts()
                            var next = m.look.perspective
                            next.manual_pitch = 0
                            next.manual_roll = 0
                            next.manual_yaw = 0
                            m.look.perspective = next
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text("归零角度")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 44)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }

            // Always-visible Apple Photos style 3-axis selector: 拉直（滚转）/ 垂直（俯仰）/ 水平（偏航）
            HStack(spacing: 6) {
                ForEach(PerspectiveAxis.allCases) { axis in
                    let selected = activeAxis == axis
                    let angleVal = displayedAxisAngle(axis)
                    let modified = abs(angleVal) > 0.05
                    Button {
                        activeAxis = axis
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: axis.symbol)
                                .font(.system(size: 13, weight: .semibold))
                            Text(axis.rawValue)
                                .font(.caption.weight(selected ? .semibold : .medium))
                            if modified {
                                Text(String(format: "%+.1f°", angleVal))
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                            }
                        }
                        .foregroundStyle(selected ? Color.black : (modified ? Color.accentColor : Color.primary))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            selected
                                ? Color.accentColor
                                : (modified ? Color.accentColor.opacity(0.14) : Color.white.opacity(0.08)),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)

            // Active axis tick dial (60fps GPU preview while dragging, commit on release)
            RotationDialView(
                angle: Binding(
                    get: { displayedAxisAngle(activeAxis) },
                    set: { newAngle in
                        setDraftAngle(newAngle, for: activeAxis)
                    }
                ),
                isDragging: $isDraggingDial,
                onCommit: { finalAngle in
                    commitAxisAngle(finalAngle, for: activeAxis)
                }
            )
            .padding(.horizontal, 14)
        }
    }

    // MARK: - Draft & Mode Helpers

    private func clearDrafts() {
        draftRotation = nil
        draftPitch = nil
        draftRoll = nil
        draftYaw = nil
        draftStrength = nil
        previewBaseRotation = nil
        previewBasePitch = nil
        previewBaseRoll = nil
        previewBaseYaw = nil
        previewBaseStrength = nil
    }

    private func setDraftAngle(_ angle: Double, for axis: PerspectiveAxis) {
        switch axis {
        case .roll:
            if previewBaseRoll == nil { previewBaseRoll = currentRenderedAxisAngle(.roll) }
            draftRoll = angle
        case .pitch:
            if previewBasePitch == nil { previewBasePitch = currentRenderedAxisAngle(.pitch) }
            draftPitch = angle
        case .yaw:
            if previewBaseYaw == nil { previewBaseYaw = currentRenderedAxisAngle(.yaw) }
            draftYaw = angle
        }
    }

    private func commitAxisAngle(_ angle: Double, for axis: PerspectiveAxis) {
        var next = model.look.perspective
        if next.mode == .off {
            next.mode = .manual
            next.strength = 1.0
        }
        switch axis {
        case .roll: next.manual_roll = angle
        case .pitch: next.manual_pitch = angle
        case .yaw: next.manual_yaw = angle
        }
        model.look.perspective = next
    }

    private func commitAllAndFinish() {
        var next = model.look.perspective
        if let r = draftRotation { next.rotation_deg = r }
        if let s = draftStrength { next.strength = s }
        if draftPitch != nil || draftRoll != nil || draftYaw != nil {
            if next.mode == .off {
                next.mode = .manual
                next.strength = 1.0
            }
            if let p = draftPitch { next.manual_pitch = p }
            if let r = draftRoll { next.manual_roll = r }
            if let y = draftYaw { next.manual_yaw = y }
        }
        clearDrafts()

        // Solve exact (aspect, zoom, pan_x, pan_y) from the local 60fps cropBox against the uncropped base.
        var baseConfig = next
        baseConfig.aspect = nil
        baseConfig.zoom = 1.0
        baseConfig.pan_x = 0.0
        baseConfig.pan_y = 0.0

        let isFullFrame = abs(cropBox.minX) < 0.002 && abs(cropBox.minY) < 0.002
            && abs(cropBox.width - 1.0) < 0.002 && abs(cropBox.height - 1.0) < 0.002

        if isFullFrame && targetAspect == nil {
            next.aspect = nil
            next.zoom = 1.0
            next.pan_x = 0.0
            next.pan_y = 0.0
        } else {
            let solved = Warp.solveCrop(
                box: (
                    midX: Double(cropBox.midX),
                    midY: Double(cropBox.midY),
                    width: Double(cropBox.width),
                    height: Double(cropBox.height)
                ),
                sourceSize: sourcePixelSize,
                pose: model.currentPose ?? Pose(),
                current: baseConfig,
                explicitAspect: isFreeAspect ? nil : targetAspect,
                isFreeAspect: isFreeAspect
            )
            next.aspect = solved.aspect
            next.zoom = solved.zoom
            next.pan_x = solved.panX
            next.pan_y = solved.panY
        }

        model.look.perspective = next
        model.commitCompositionMode()
    }

    private func selectPerspectiveMode(_ mode: CompositionPerspectiveMode) {
        clearDrafts()
        var next = model.look.perspective
        next.mode = mode.backendMode
        switch mode {
        case .off:
            next.manual_pitch = nil
            next.manual_roll = nil
            next.manual_yaw = nil
        case .vertical, .horizontal, .auto:
            next.manual_pitch = nil
            next.manual_roll = nil
            next.manual_yaw = nil
            if next.strength <= 0.001 {
                next.strength = 0.85
            }
        case .manual:
            next.strength = 1.0
            if next.manual_pitch == nil { next.manual_pitch = 0 }
            if next.manual_roll == nil { next.manual_roll = 0 }
            if next.manual_yaw == nil { next.manual_yaw = 0 }
        }
        model.look.perspective = next
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: - Instant 60fps Crop Geometry Helpers

    private func restoreCropStateFromModel() {
        let p = model.look.perspective
        targetAspect = p.aspect
        if let aspect = p.aspect {
            if let match = CompositionAspectOption.all.first(where: { opt in
                guard let r = opt.ratio else { return false }
                return abs(r - aspect) < 0.015 || abs((1.0 / r) - aspect) < 0.015
            }) {
                selectedAspectID = match.id
                isFreeAspect = false
            } else {
                selectedAspectID = "free"
                isFreeAspect = true
            }
        } else {
            selectedAspectID = "orig"
            isFreeAspect = false
        }

        if p.aspect != nil || p.zoom > 1.001 || abs(p.pan_x) > 0.001 || abs(p.pan_y) > 0.001 {
            let b = Warp.cropBoxInUncroppedFrame(
                sourceSize: sourcePixelSize,
                pose: model.currentPose ?? Pose(),
                config: p
            )
            cropBox = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
        } else {
            cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
    }

    private func activeLockedAspectForOverlay(imageAspect: Double) -> Double? {
        if isFreeAspect { return nil }
        return targetAspect ?? imageAspect
    }

    private func centeredCropBox(forAspect aspect: Double, inImageAspect imageAspect: Double) -> CGRect {
        let normAspect = CGFloat(aspect / max(0.05, imageAspect))
        let w: CGFloat
        let h: CGFloat
        if normAspect >= 1.0 {
            w = 1.0
            h = min(1.0, 1.0 / normAspect)
        } else {
            h = 1.0
            w = min(1.0, normAspect)
        }
        return CGRect(x: (1.0 - w) * 0.5, y: (1.0 - h) * 0.5, width: w, height: h)
    }

    private func applyAspectOption(_ option: CompositionAspectOption) {
        selectedAspectID = option.id
        isFreeAspect = option.isFree
        let imgAspect = canvasAspectRatio
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if option.id == "orig" {
                targetAspect = nil
                cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
            } else if option.isFree {
                targetAspect = nil
            } else if let ratio = option.ratio {
                // Match current orientation if the photo is portrait and user picks a non-square preset.
                let oriented = (imgAspect < 0.99 && ratio > 1.01) ? (1.0 / ratio) : ratio
                targetAspect = oriented
                cropBox = centeredCropBox(forAspect: oriented, inImageAspect: imgAspect)
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func rotate90Degrees() {
        clearDrafts()
        var next = model.look.perspective
        next.quarter_turns = (next.normalizedQuarterTurns + 1) % 4
        model.look.perspective = next
        let newImgAspect = canvasAspectRatio
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if let cur = targetAspect {
                let flipped = min(20.0, max(0.05, 1.0 / max(0.05, cur)))
                targetAspect = flipped
                cropBox = centeredCropBox(forAspect: flipped, inImageAspect: newImgAspect)
            } else {
                cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func flipAspectOrientation() {
        let imgAspect = canvasAspectRatio
        let currentAspect: Double
        if let t = targetAspect {
            currentAspect = t
        } else {
            currentAspect = (Double(cropBox.width) * imgAspect) / max(0.05, Double(cropBox.height))
        }
        let flipped = min(20.0, max(0.05, 1.0 / max(0.05, currentAspect)))
        if !isFreeAspect {
            targetAspect = flipped
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            cropBox = centeredCropBox(forAspect: flipped, inImageAspect: imgAspect)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

// MARK: - Mantis / Apple Photos Interactive Crop Overlay

private struct CropOverlayView: View {
    let imageRect: CGRect
    @Binding var cropBox: CGRect
    @Binding var isDraggingCrop: Bool
    let lockedAspect: Double?
    let denseGrid: Bool
    let onDoubleTapReset: () -> Void

    @State private var dragStartBox: CGRect?
    @State private var pinchStartBox: CGRect?

    private enum Handle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    var body: some View {
        let rect = CGRect(
            x: imageRect.minX + cropBox.minX * imageRect.width,
            y: imageRect.minY + cropBox.minY * imageRect.height,
            width: cropBox.width * imageRect.width,
            height: cropBox.height * imageRect.height
        )

        ZStack {
            // Dimmed surround outside the crop frame (keeps full uncropped photo visible for context)
            Canvas { ctx, size in
                var path = Path()
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
                ctx.fill(path, with: .color(Color.black.opacity(isDraggingCrop ? 0.48 : 0.65)), style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.14), value: isDraggingCrop)

            // Grid lines (3x3 rule-of-thirds default; 9x9 architectural fine grid while dragging)
            Canvas { ctx, _ in
                let divisions = denseGrid ? 9 : 3
                let lineColor = Color.white.opacity(denseGrid ? 0.34 : 0.42)
                var grid = Path()
                for i in 1..<divisions {
                    let t = CGFloat(i) / CGFloat(divisions)
                    let x = rect.minX + rect.width * t
                    let y = rect.minY + rect.height * t
                    grid.move(to: CGPoint(x: x, y: rect.minY))
                    grid.addLine(to: CGPoint(x: x, y: rect.maxY))
                    grid.move(to: CGPoint(x: rect.minX, y: y))
                    grid.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
                ctx.stroke(grid, with: .color(lineColor), lineWidth: denseGrid ? 0.5 : 0.7)

                if denseGrid {
                    var center = Path()
                    center.move(to: CGPoint(x: rect.midX, y: rect.minY))
                    center.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                    center.move(to: CGPoint(x: rect.minX, y: rect.midY))
                    center.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                    ctx.stroke(center, with: .color(Color.accentColor.opacity(0.65)), lineWidth: 0.9)
                }

                // Frame outline
                ctx.stroke(
                    Path(rect),
                    with: .color(isDraggingCrop ? Color.white : Color.white.opacity(0.92)),
                    lineWidth: isDraggingCrop ? 1.4 : 1.0
                )

                // Corner L-brackets
                let arm: CGFloat = min(22, rect.width * 0.25, rect.height * 0.25)
                var corners = Path()
                corners.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
                corners.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))

                corners.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))

                corners.move(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
                corners.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.minX + arm, y: rect.maxY))

                corners.move(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
                ctx.stroke(corners, with: .color(.white), lineWidth: 3.0)

                // Edge mid-bars
                let bar: CGFloat = min(22, rect.width * 0.22, rect.height * 0.22)
                var edges = Path()
                edges.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.minY))
                edges.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.minY))
                edges.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.maxY))
                edges.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.maxY))
                edges.move(to: CGPoint(x: rect.minX, y: rect.midY - bar / 2))
                edges.addLine(to: CGPoint(x: rect.minX, y: rect.midY + bar / 2))
                edges.move(to: CGPoint(x: rect.maxX, y: rect.midY - bar / 2))
                edges.addLine(to: CGPoint(x: rect.maxX, y: rect.midY + bar / 2))
                ctx.stroke(edges, with: .color(.white), lineWidth: 2.6)
            }
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.14), value: denseGrid)

            // Interior pan + pinch-to-zoom + double-tap reset
            Color.clear
                .frame(width: max(24, rect.width - 44), height: max(24, rect.height - 44))
                .contentShape(Rectangle())
                .position(x: rect.midX, y: rect.midY)
                .gesture(dragGesture(for: .move))
                .simultaneousGesture(pinchGesture)
                .onTapGesture(count: 2) {
                    onDoubleTapReset()
                }

            // 4 edges (44pt touch depth)
            handleTarget(at: CGPoint(x: rect.midX, y: rect.minY), size: CGSize(width: max(44, rect.width - 52), height: 44), handle: .top)
            handleTarget(at: CGPoint(x: rect.midX, y: rect.maxY), size: CGSize(width: max(44, rect.width - 52), height: 44), handle: .bottom)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.midY), size: CGSize(width: 44, height: max(44, rect.height - 52)), handle: .left)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.midY), size: CGSize(width: 44, height: max(44, rect.height - 52)), handle: .right)

            // 4 corners (48x48 generous HIG touch targets on top for priority hit-testing)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.minY), size: CGSize(width: 48, height: 48), handle: .topLeft)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.minY), size: CGSize(width: 48, height: 48), handle: .topRight)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.maxY), size: CGSize(width: 48, height: 48), handle: .bottomLeft)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.maxY), size: CGSize(width: 48, height: 48), handle: .bottomRight)
        }
    }

    private func handleTarget(at point: CGPoint, size: CGSize, handle: Handle) -> some View {
        Color.clear
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .position(point)
            .gesture(dragGesture(for: handle))
    }

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                if pinchStartBox == nil {
                    pinchStartBox = cropBox
                    isDraggingCrop = true
                }
                guard let start = pinchStartBox else { return }
                let minSide: CGFloat = 0.14
                // Pinching outward (scale > 1) zooms in -> tighter crop box; pinching inward widens crop box.
                let factor = 1.0 / max(0.25, min(6.0, scale))
                var newW = start.width * factor
                var newH = start.height * factor

                if let targetAspect = lockedAspect, imageRect.height > 1 {
                    let imgAspect = Double(imageRect.width / imageRect.height)
                    let normAspect = CGFloat(targetAspect / max(0.05, imgAspect))
                    // Fit within [minSide, 1.0] while preserving exact aspect ratio.
                    let maxW = min(1.0, normAspect)
                    let maxH = min(1.0, 1.0 / normAspect)
                    let minW = max(minSide, minSide * normAspect)
                    let minH = max(minSide, minSide / normAspect)
                    newW = min(maxW, max(minW, newW))
                    newH = newW / normAspect
                    if newH > maxH {
                        newH = maxH
                        newW = newH * normAspect
                    } else if newH < minH {
                        newH = minH
                        newW = newH * normAspect
                    }
                } else {
                    newW = min(1.0, max(minSide, newW))
                    newH = min(1.0, max(minSide, newH))
                }

                let nx = min(1.0 - newW, max(0.0, start.midX - newW * 0.5))
                let ny = min(1.0 - newH, max(0.0, start.midY - newH * 0.5))
                cropBox = CGRect(x: nx, y: ny, width: newW, height: newH)
            }
            .onEnded { _ in
                pinchStartBox = nil
                isDraggingCrop = false
            }
    }

    private func dragGesture(for handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragStartBox == nil {
                    dragStartBox = cropBox
                    isDraggingCrop = true
                }
                guard let start = dragStartBox, imageRect.width > 1, imageRect.height > 1 else { return }
                let dx = value.translation.width / imageRect.width
                let dy = value.translation.height / imageRect.height
                cropBox = updatedBox(from: start, handle: handle, dx: dx, dy: dy)
            }
            .onEnded { _ in
                dragStartBox = nil
                isDraggingCrop = false
            }
    }

    /// Anchor-locked crop geometry: opposite corner/edge never drifts while resizing.
    private func updatedBox(from start: CGRect, handle: Handle, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minSide: CGFloat = 0.14

        if handle == .move {
            let nx = min(1.0 - start.width, max(0.0, start.minX + dx))
            let ny = min(1.0 - start.height, max(0.0, start.minY + dy))
            return CGRect(x: nx, y: ny, width: start.width, height: start.height)
        }

        // Free aspect mode: independent edges with rock-solid anchors.
        guard let targetAspect = lockedAspect, imageRect.height > 1 else {
            var minX = start.minX
            var maxX = start.maxX
            var minY = start.minY
            var maxY = start.maxY
            switch handle {
            case .topLeft:
                minX = min(maxX - minSide, max(0, start.minX + dx))
                minY = min(maxY - minSide, max(0, start.minY + dy))
            case .topRight:
                maxX = max(minX + minSide, min(1, start.maxX + dx))
                minY = min(maxY - minSide, max(0, start.minY + dy))
            case .bottomLeft:
                minX = min(maxX - minSide, max(0, start.minX + dx))
                maxY = max(minY + minSide, min(1, start.maxY + dy))
            case .bottomRight:
                maxX = max(minX + minSide, min(1, start.maxX + dx))
                maxY = max(minY + minSide, min(1, start.maxY + dy))
            case .top:
                minY = min(maxY - minSide, max(0, start.minY + dy))
            case .bottom:
                maxY = max(minY + minSide, min(1, start.maxY + dy))
            case .left:
                minX = min(maxX - minSide, max(0, start.minX + dx))
            case .right:
                maxX = max(minX + minSide, min(1, start.maxX + dx))
            case .move:
                break
            }
            return CGRect(x: minX, y: minY, width: max(minSide, maxX - minX), height: max(minSide, maxY - minY))
        }

        // Locked aspect mode: exact opposite-corner / opposite-edge anchoring.
        let imgAspect = Double(imageRect.width / imageRect.height)
        let normAspect = CGFloat(targetAspect / max(0.05, imgAspect))
        let minH = max(minSide, minSide / normAspect)

        func clampedSize(proposedW: CGFloat, proposedH: CGFloat, maxW: CGFloat, maxH: CGFloat) -> (CGFloat, CGFloat) {
            // Drive smoothly from whichever axis moved further while strictly respecting bounds.
            let hFromW = proposedW / normAspect
            var h = abs(proposedW - start.width) >= abs(proposedH - start.height) * normAspect ? hFromW : proposedH
            let upperH = min(maxH, maxW / normAspect)
            let lowerH = min(upperH, minH)
            h = min(upperH, max(lowerH, h))
            return (h * normAspect, h)
        }

        switch handle {
        case .topLeft:
            let anchorX = start.maxX
            let anchorY = start.maxY
            let (w, h) = clampedSize(
                proposedW: anchorX - (start.minX + dx),
                proposedH: anchorY - (start.minY + dy),
                maxW: anchorX,
                maxH: anchorY
            )
            return CGRect(x: anchorX - w, y: anchorY - h, width: w, height: h)

        case .topRight:
            let anchorX = start.minX
            let anchorY = start.maxY
            let (w, h) = clampedSize(
                proposedW: (start.maxX + dx) - anchorX,
                proposedH: anchorY - (start.minY + dy),
                maxW: 1.0 - anchorX,
                maxH: anchorY
            )
            return CGRect(x: anchorX, y: anchorY - h, width: w, height: h)

        case .bottomLeft:
            let anchorX = start.maxX
            let anchorY = start.minY
            let (w, h) = clampedSize(
                proposedW: anchorX - (start.minX + dx),
                proposedH: (start.maxY + dy) - anchorY,
                maxW: anchorX,
                maxH: 1.0 - anchorY
            )
            return CGRect(x: anchorX - w, y: anchorY, width: w, height: h)

        case .bottomRight:
            let anchorX = start.minX
            let anchorY = start.minY
            let (w, h) = clampedSize(
                proposedW: (start.maxX + dx) - anchorX,
                proposedH: (start.maxY + dy) - anchorY,
                maxW: 1.0 - anchorX,
                maxH: 1.0 - anchorY
            )
            return CGRect(x: anchorX, y: anchorY, width: w, height: h)

        case .top:
            let anchorY = start.maxY
            let upperH = min(anchorY, 1.0 / normAspect)
            let h = min(upperH, max(min(upperH, minH), anchorY - (start.minY + dy)))
            let w = h * normAspect
            let minX = min(1.0 - w, max(0.0, start.midX - w * 0.5))
            return CGRect(x: minX, y: anchorY - h, width: w, height: h)

        case .bottom:
            let anchorY = start.minY
            let upperH = min(1.0 - anchorY, 1.0 / normAspect)
            let h = min(upperH, max(min(upperH, minH), (start.maxY + dy) - anchorY))
            let w = h * normAspect
            let minX = min(1.0 - w, max(0.0, start.midX - w * 0.5))
            return CGRect(x: minX, y: anchorY, width: w, height: h)

        case .left:
            let anchorX = start.maxX
            let upperW = min(anchorX, normAspect)
            let minW = min(upperW, minH * normAspect)
            let w = min(upperW, max(minW, anchorX - (start.minX + dx)))
            let h = w / normAspect
            let minY = min(1.0 - h, max(0.0, start.midY - h * 0.5))
            return CGRect(x: anchorX - w, y: minY, width: w, height: h)

        case .right:
            let anchorX = start.minX
            let upperW = min(1.0 - anchorX, normAspect)
            let minW = min(upperW, minH * normAspect)
            let w = min(upperW, max(minW, (start.maxX + dx) - anchorX))
            let h = w / normAspect
            let minY = min(1.0 - h, max(0.0, start.midY - h * 0.5))
            return CGRect(x: anchorX, y: minY, width: w, height: h)

        case .move:
            return start
        }
    }
}

// MARK: - Tick-Marked Horizontal Rotation Dial (-45° ~ +45°, snap-to-zero + Haptics + Commit-on-Release)

private struct RotationDialView: View {
    @Binding var angle: Double
    @Binding var isDragging: Bool
    let onCommit: (Double) -> Void

    @State private var startAngle: Double?
    @State private var lastSnapZero = false
    @State private var lastMajorStep: Int?

    private let minAngle: Double = -45
    private let maxAngle: Double = 45
    private let pixelsPerDegree: CGFloat = 6.5

    var body: some View {
        VStack(spacing: 2) {
            Button {
                guard abs(angle) > 0.01 else { return }
                angle = 0
                onCommit(0)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                HStack(spacing: 4) {
                    Text(String(format: "%+.1f°", abs(angle) < 0.05 ? 0 : angle))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(abs(angle) > 0.05 ? Color.accentColor : Color.secondary)
                    if abs(angle) > 0.05 {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            GeometryReader { geo in
                let midX = geo.size.width / 2
                ZStack {
                    Canvas { ctx, size in
                        let center = size.width / 2
                        for deg in Int(minAngle)...Int(maxAngle) {
                            let x = center + CGFloat(Double(deg) - angle) * pixelsPerDegree
                            guard x >= -4, x <= size.width + 4 else { continue }
                            let isZero = deg == 0
                            let isMajor = deg % 5 == 0
                            let h: CGFloat = isZero ? 20 : (isMajor ? 15 : 9)
                            let alpha = max(0.15, 1.0 - abs(x - center) / (size.width * 0.52))
                            let color: Color = isZero
                                ? Color.accentColor.opacity(alpha)
                                : Color.white.opacity((isMajor ? 0.72 : 0.34) * alpha)
                            var tick = Path()
                            tick.move(to: CGPoint(x: x, y: size.height - h))
                            tick.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(tick, with: .color(color), lineWidth: isZero ? 1.8 : (isMajor ? 1.2 : 0.8))
                        }
                    }

                    // Fixed center needle
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: 2, height: 24)
                        .position(x: midX, y: geo.size.height - 12)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            if startAngle == nil {
                                startAngle = angle
                                isDragging = true
                                lastSnapZero = abs(angle) < 0.05
                                lastMajorStep = Int((angle / 5.0).rounded())
                            }
                            guard let base = startAngle else { return }
                            var next = base - Double(value.translation.width / pixelsPerDegree)
                            next = min(maxAngle, max(minAngle, next))
                            if abs(next) < 0.65 {
                                next = 0
                                if !lastSnapZero {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    lastSnapZero = true
                                }
                            } else {
                                lastSnapZero = false
                                next = (next * 10).rounded() / 10.0
                                let major = Int((next / 5.0).rounded())
                                if major != lastMajorStep, abs(next - Double(major * 5)) < 0.3 {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    lastMajorStep = major
                                }
                            }
                            angle = next
                        }
                        .onEnded { _ in
                            let finalAngle = angle
                            startAngle = nil
                            isDragging = false
                            onCommit(finalAngle)
                        }
                )
            }
            .frame(height: 44)
        }
    }
}

// MARK: - Commit-on-Release Compact Slider

private struct CommitOnReleaseSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var defaultValue: Double = 0
    var format: (Double) -> String
    @Binding var isDragging: Bool
    let onCommit: (Double) -> Void

    private var isModified: Bool { abs(value - defaultValue) > 0.001 }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button {
                    guard isModified else { return }
                    value = defaultValue
                    onCommit(defaultValue)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Text(format(value))
                        .font(.caption.weight(isModified ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(isModified ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Slider(value: $value, in: range, step: step) { editing in
                isDragging = editing
                if !editing {
                    onCommit(value)
                }
            }
            .controlSize(.small)
            .frame(minHeight: 36)
        }
    }
}
