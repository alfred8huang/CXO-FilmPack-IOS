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
    case auto = "全自动"

    var id: String { rawValue }

    var backendMode: PerspectiveConfig.Mode {
        switch self {
        case .off: .off
        case .vertical: .vertical
        case .horizontal: .horizontal
        case .auto: .auto
        }
    }

    static func from(_ config: PerspectiveConfig) -> CompositionPerspectiveMode {
        switch config.mode {
        case .off: return .off
        case .vertical: return .vertical
        case .horizontal: return .horizontal
        case .auto: return .auto
        case .full:
            let pureManualZero = config.manual_pitch == 0 && config.manual_roll == 0 && config.manual_yaw == 0
            return pureManualZero ? .off : .auto
        }
    }
}

/// Full-screen darkroom composition mode combining interactive crop, tick rotation dial, and auto perspective.
struct CompositionModeView: View {
    @Environment(EditorModel.self) private var model

    @State private var activeTab: CompositionTab = .frame
    @State private var selectedAspectID: String = "orig"
    @State private var isFreeAspect = false
    @State private var showFineTune = false
    @State private var isDraggingDial = false
    @State private var isDraggingPerspective = false
    @State private var isDraggingCrop = false

    // Normalized crop box (0...1 in current displayed image coordinates) while actively dragging handles.
    @State private var cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)

    private var showArchitecturalGrid: Bool {
        isDraggingDial || isDraggingPerspective || isDraggingCrop
    }

    private var isRawSupported: Bool {
        model.currentRawRoute != .standard
    }

    private var hasChanges: Bool {
        model.look.perspective != PerspectiveConfig()
    }

    private var displayImage: UIImage? {
        model.result ?? model.original
    }

    private var sourceAspectRatio: Double {
        if let size = model.currentPhoto?.source.pixelSize, size.height > 0 {
            return Double(size.width) / Double(size.height)
        }
        if let img = displayImage, img.size.height > 0 {
            return Double(img.size.width / img.size.height)
        }
        return 1.5
    }

    var body: some View {
        ZStack {
            Color(white: 0.05).ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                canvasArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomControls
            }
        }
        .onAppear { syncSelectedAspectFromModel() }
        .onChange(of: model.renderVersion) { _, _ in
            if !isDraggingCrop {
                cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack {
            Button("取消") {
                model.cancelCompositionMode()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(minWidth: 52, alignment: .leading)

            Spacer()

            Text("构图")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Spacer()

            HStack(spacing: 14) {
                Button("重置") {
                    model.resetComposition()
                    selectedAspectID = "orig"
                    isFreeAspect = false
                    cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(hasChanges ? Color.primary : Color.secondary.opacity(0.45))
                .disabled(!hasChanges)

                Button("完成") {
                    model.commitCompositionMode()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
            .frame(minWidth: 92, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .background(Color(white: 0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    // MARK: - Full-Screen Canvas & Crop Overlay

    private var canvasArea: some View {
        GeometryReader { geo in
            let container = geo.size
            let inset: CGFloat = 20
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

            ZStack {
                if let image = displayImage {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitSize.width, height: fitSize.height)
                        .position(x: imgRect.midX, y: imgRect.midY)
                }

                if isRawSupported {
                    CropOverlayView(
                        imageRect: imgRect,
                        cropBox: $cropBox,
                        isDraggingCrop: $isDraggingCrop,
                        lockedAspect: activeLockedAspectForOverlay(imageAspect: Double(imgRatio)),
                        denseGrid: showArchitecturalGrid,
                        onCommitCrop: { finalBox in
                            commitInteractiveCrop(finalBox, imageAspect: Double(imgRatio))
                        }
                    )
                } else {
                    Text("仅 RAW 照片支持裁切与透视矫正")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.72), in: Capsule())
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.isRendering {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(7)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: model.isRendering)
        }
    }

    // MARK: - Bottom 2-Tab Control Dock

    private var bottomControls: some View {
        VStack(spacing: 10) {
            Picker("构图控制", selection: $activeTab) {
                ForEach(CompositionTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 10)

            if activeTab == .frame {
                frameTabBody
            } else {
                perspectiveTabBody
            }
        }
        .padding(.bottom, 10)
        .background(Color(white: 0.08))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.1)).frame(height: 0.5)
        }
    }

    // MARK: Frame Tab (Aspect Capsules + Flip + Tick Rotation Dial)

    private var frameTabBody: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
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
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(
                                        selected ? Color.accentColor : Color.white.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(!isRawSupported)
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 4)
                }

                Button {
                    flipAspectOrientation()
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isRawSupported ? Color.primary : Color.secondary)
                        .frame(width: 34, height: 30)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!isRawSupported)
                .padding(.trailing, 14)
                .accessibilityLabel("横竖翻转")
            }

            RotationDialView(
                angle: Binding(
                    get: { model.look.perspective.rotation_deg },
                    set: { newAngle in
                        ensureGeometryEnabledForCropOrRotate()
                        model.look.perspective.rotation_deg = newAngle
                    }
                ),
                isDragging: $isDraggingDial,
                disabled: !isRawSupported
            )
            .padding(.horizontal, 16)
        }
    }

    // MARK: Perspective Tab (Mode + Strength + Auto-Crop + Folded Fine-Tune)

    private var perspectiveTabBody: some View {
        @Bindable var m = model
        let uiMode = Binding<CompositionPerspectiveMode>(
            get: { CompositionPerspectiveMode.from(m.look.perspective) },
            set: { newMode in
                guard isRawSupported else { return }
                switch newMode {
                case .off:
                    let hasFrameAdjust = abs(m.look.perspective.rotation_deg) > 0.01
                        || m.look.perspective.aspect != nil
                        || m.look.perspective.zoom > 1.001
                    if hasFrameAdjust {
                        m.look.perspective.mode = .full
                        m.look.perspective.strength = 1.0
                        m.look.perspective.manual_pitch = 0
                        m.look.perspective.manual_roll = 0
                        m.look.perspective.manual_yaw = 0
                    } else {
                        m.look.perspective.mode = .off
                        m.look.perspective.manual_pitch = nil
                        m.look.perspective.manual_roll = nil
                        m.look.perspective.manual_yaw = nil
                    }
                case .vertical, .horizontal, .auto:
                    m.look.perspective.mode = newMode.backendMode
                    m.look.perspective.manual_pitch = nil
                    m.look.perspective.manual_roll = nil
                    m.look.perspective.manual_yaw = nil
                    if m.look.perspective.strength <= 0.001 {
                        m.look.perspective.strength = 0.85
                    }
                }
            }
        )

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                Picker("透视模式", selection: uiMode) {
                    ForEach(CompositionPerspectiveMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!isRawSupported)

                if uiMode.wrappedValue != .off && isRawSupported {
                    GridAwareSlider(
                        title: "矫正强度",
                        value: model.doubleBinding(\.perspective.strength),
                        range: 0...1,
                        step: 0.01,
                        defaultValue: 0.85,
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        isDragging: $isDraggingPerspective
                    )

                    HStack(spacing: 10) {
                        Toggle(isOn: $m.look.perspective.auto_crop) {
                            Text("自动去黑边")
                                .font(.caption.weight(.medium))
                        }
                        .controlSize(.mini)
                        .fixedSize()

                        Spacer(minLength: 4)

                        if let pose = model.currentPose, pose.confidence > 0 {
                            Text(String(format: "%+.1f° / %+.1f° / %+.1f°",
                                        pose.pitch_deg, pose.roll_deg, pose.yaw_deg))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Button("锁定") {
                                model.lockCurrentPoseToManual()
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .buttonStyle(.plain)
                        }
                    }

                    DisclosureGroup(isExpanded: $showFineTune) {
                        VStack(spacing: 6) {
                            GridAwareSlider(
                                title: "俯仰",
                                value: Binding(
                                    get: { m.look.perspective.manual_pitch ?? model.currentPose?.pitch_deg ?? 0 },
                                    set: { m.look.perspective.manual_pitch = $0 }
                                ),
                                range: -45...45,
                                step: 0.1,
                                defaultValue: 0,
                                format: { String(format: "%+.1f°", $0) },
                                isDragging: $isDraggingPerspective
                            )
                            GridAwareSlider(
                                title: "滚转",
                                value: Binding(
                                    get: { m.look.perspective.manual_roll ?? model.currentPose?.roll_deg ?? 0 },
                                    set: { m.look.perspective.manual_roll = $0 }
                                ),
                                range: -45...45,
                                step: 0.1,
                                defaultValue: 0,
                                format: { String(format: "%+.1f°", $0) },
                                isDragging: $isDraggingPerspective
                            )
                            GridAwareSlider(
                                title: "偏航",
                                value: Binding(
                                    get: { m.look.perspective.manual_yaw ?? model.currentPose?.yaw_deg ?? 0 },
                                    set: { m.look.perspective.manual_yaw = $0 }
                                ),
                                range: -45...45,
                                step: 0.1,
                                defaultValue: 0,
                                format: { String(format: "%+.1f°", $0) },
                                isDragging: $isDraggingPerspective
                            )
                        }
                        .padding(.top, 6)
                    } label: {
                        HStack(spacing: 6) {
                            Text("微调")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            if m.look.perspective.manual_pitch != nil || m.look.perspective.manual_roll != nil || m.look.perspective.manual_yaw != nil {
                                Text("已手动")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .tint(.secondary)
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(maxHeight: showFineTune ? 210 : 122)
    }

    // MARK: - Geometry Helpers

    private func ensureGeometryEnabledForCropOrRotate() {
        guard model.look.perspective.mode == .off else { return }
        model.look.perspective.mode = .full
        model.look.perspective.strength = 1.0
        model.look.perspective.manual_pitch = 0
        model.look.perspective.manual_roll = 0
        model.look.perspective.manual_yaw = 0
    }

    private func syncSelectedAspectFromModel() {
        guard let aspect = model.look.perspective.aspect else {
            selectedAspectID = isFreeAspect ? "free" : "orig"
            return
        }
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
    }

    private func activeLockedAspectForOverlay(imageAspect: Double) -> Double? {
        if isFreeAspect { return nil }
        return model.look.perspective.aspect ?? imageAspect
    }

    private func applyAspectOption(_ option: CompositionAspectOption) {
        guard isRawSupported else { return }
        selectedAspectID = option.id
        isFreeAspect = option.isFree
        if option.id == "orig" {
            model.look.perspective.aspect = nil
            model.look.perspective.zoom = 1.0
            model.look.perspective.pan_x = 0.0
            model.look.perspective.pan_y = 0.0
        } else if option.isFree {
            ensureGeometryEnabledForCropOrRotate()
        } else if let ratio = option.ratio {
            ensureGeometryEnabledForCropOrRotate()
            model.look.perspective.aspect = ratio
        }
        cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func flipAspectOrientation() {
        guard isRawSupported else { return }
        ensureGeometryEnabledForCropOrRotate()
        let current = model.look.perspective.aspect ?? sourceAspectRatio
        let flipped = min(20.0, max(0.05, 1.0 / max(0.05, current)))
        model.look.perspective.aspect = flipped
        cropBox = CGRect(x: 0, y: 0, width: 1, height: 1)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func commitInteractiveCrop(_ box: CGRect, imageAspect: Double) {
        guard isRawSupported else { return }
        let w = max(0.12, min(1.0, Double(box.width)))
        let h = max(0.12, min(1.0, Double(box.height)))
        let moved = abs(w - 1.0) > 0.005 || abs(h - 1.0) > 0.005 || abs(Double(box.minX)) > 0.005 || abs(Double(box.minY)) > 0.005
        guard moved else { return }

        ensureGeometryEnabledForCropOrRotate()
        if isFreeAspect {
            let newAspect = min(20.0, max(0.05, (w * imageAspect) / h))
            model.look.perspective.aspect = newAspect
        }
        let scaleFactor = 1.0 / min(w, h)
        let nextZoom = min(50.0, max(1.0, model.look.perspective.zoom * scaleFactor))
        model.look.perspective.zoom = nextZoom

        let dx = Double(box.midX) - 0.5
        let dy = Double(box.midY) - 0.5
        let panGain = max(0.5, 1.0 / max(0.05, 1.0 - min(w, h)))
        model.look.perspective.pan_x = min(1.0, max(-1.0, model.look.perspective.pan_x + dx * panGain * 0.6))
        model.look.perspective.pan_y = min(1.0, max(-1.0, model.look.perspective.pan_y + dy * panGain * 0.6))
    }
}

// MARK: - Interactive Crop Frame + Adaptive Grid Overlay

private struct CropOverlayView: View {
    let imageRect: CGRect
    @Binding var cropBox: CGRect
    @Binding var isDraggingCrop: Bool
    let lockedAspect: Double?
    let denseGrid: Bool
    let onCommitCrop: (CGRect) -> Void

    @State private var dragStartBox: CGRect?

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
            // Dimmed surround outside the crop frame
            Canvas { ctx, size in
                var path = Path()
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
                ctx.fill(path, with: .color(Color.black.opacity(0.62)), style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)

            // Grid lines (3x3 default; 9x9 architectural fine grid while dragging)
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
                ctx.stroke(Path(rect), with: .color(Color.white.opacity(0.92)), lineWidth: 1)

                // Corner L-brackets
                let arm: CGFloat = min(18, rect.width * 0.25, rect.height * 0.25)
                var corners = Path()
                // Top-left
                corners.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
                corners.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
                // Top-right
                corners.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
                // Bottom-left
                corners.move(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
                corners.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
                // Bottom-right
                corners.move(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                corners.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
                ctx.stroke(corners, with: .color(.white), lineWidth: 2.6)

                // Edge mid-bars
                let bar: CGFloat = min(20, rect.width * 0.2, rect.height * 0.2)
                var edges = Path()
                edges.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.minY))
                edges.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.minY))
                edges.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.maxY))
                edges.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.maxY))
                edges.move(to: CGPoint(x: rect.minX, y: rect.midY - bar / 2))
                edges.addLine(to: CGPoint(x: rect.minX, y: rect.midY + bar / 2))
                edges.move(to: CGPoint(x: rect.maxX, y: rect.midY - bar / 2))
                edges.addLine(to: CGPoint(x: rect.maxX, y: rect.midY + bar / 2))
                ctx.stroke(edges, with: .color(.white), lineWidth: 2.4)
            }
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.14), value: denseGrid)

            // Interior pan drag
            Color.clear
                .frame(width: max(20, rect.width - 44), height: max(20, rect.height - 44))
                .contentShape(Rectangle())
                .position(x: rect.midX, y: rect.midY)
                .gesture(dragGesture(for: .move))

            // 4 edges
            handleTarget(at: CGPoint(x: rect.midX, y: rect.minY), size: CGSize(width: max(36, rect.width - 44), height: 32), handle: .top)
            handleTarget(at: CGPoint(x: rect.midX, y: rect.maxY), size: CGSize(width: max(36, rect.width - 44), height: 32), handle: .bottom)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.midY), size: CGSize(width: 32, height: max(36, rect.height - 44)), handle: .left)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.midY), size: CGSize(width: 32, height: max(36, rect.height - 44)), handle: .right)

            // 4 corners (on top for priority hit-testing)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.minY), size: CGSize(width: 40, height: 40), handle: .topLeft)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.minY), size: CGSize(width: 40, height: 40), handle: .topRight)
            handleTarget(at: CGPoint(x: rect.minX, y: rect.maxY), size: CGSize(width: 40, height: 40), handle: .bottomLeft)
            handleTarget(at: CGPoint(x: rect.maxX, y: rect.maxY), size: CGSize(width: 40, height: 40), handle: .bottomRight)
        }
    }

    private func handleTarget(at point: CGPoint, size: CGSize, handle: Handle) -> some View {
        Color.clear
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .position(point)
            .gesture(dragGesture(for: handle))
    }

    private func dragGesture(for handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 2)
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
                let committed = cropBox
                dragStartBox = nil
                isDraggingCrop = false
                onCommitCrop(committed)
            }
    }

    private func updatedBox(from start: CGRect, handle: Handle, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minSide: CGFloat = 0.18
        var minX = start.minX
        var maxX = start.maxX
        var minY = start.minY
        var maxY = start.maxY

        switch handle {
        case .move:
            let nx = min(1 - start.width, max(0, start.minX + dx))
            let ny = min(1 - start.height, max(0, start.minY + dy))
            return CGRect(x: nx, y: ny, width: start.width, height: start.height)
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
        }

        if let targetAspect = lockedAspect, imageRect.height > 1 {
            let imgAspect = Double(imageRect.width / imageRect.height)
            let normAspect = CGFloat(targetAspect / max(0.05, imgAspect))
            var w = maxX - minX
            var h = maxY - minY
            if handle == .top || handle == .bottom {
                w = min(1, h * normAspect)
                h = w / normAspect
                let cx = start.midX
                minX = max(0, min(1 - w, cx - w / 2))
                maxX = minX + w
                if handle == .top { minY = max(0, maxY - h) } else { maxY = min(1, minY + h) }
            } else {
                h = min(1, w / normAspect)
                w = h * normAspect
                if handle == .left || handle == .topLeft || handle == .bottomLeft {
                    minX = max(0, maxX - w)
                } else {
                    maxX = min(1, minX + w)
                }
                if handle == .topLeft || handle == .topRight {
                    minY = max(0, maxY - h)
                } else if handle == .bottomLeft || handle == .bottomRight {
                    maxY = min(1, minY + h)
                } else {
                    let cy = start.midY
                    minY = max(0, min(1 - h, cy - h / 2))
                    maxY = minY + h
                }
            }
        }

        return CGRect(x: minX, y: minY, width: max(minSide, maxX - minX), height: max(minSide, maxY - minY))
    }
}

// MARK: - Tick-Marked Horizontal Rotation Dial (-45° ~ +45°, snap-to-zero + Haptics)

private struct RotationDialView: View {
    @Binding var angle: Double
    @Binding var isDragging: Bool
    var disabled = false

    @State private var startAngle: Double?
    @State private var lastSnapZero = false
    @State private var lastMajorStep: Int?

    private let minAngle: Double = -45
    private let maxAngle: Double = 45
    private let pixelsPerDegree: CGFloat = 6.5

    var body: some View {
        VStack(spacing: 4) {
            Button {
                guard !disabled, abs(angle) > 0.01 else { return }
                angle = 0
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                HStack(spacing: 4) {
                    Text(String(format: "%+.1f°", abs(angle) < 0.05 ? 0 : angle))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(abs(angle) > 0.05 ? Color.accentColor : Color.secondary)
                    if abs(angle) > 0.05 {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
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
                            let h: CGFloat = isZero ? 18 : (isMajor ? 14 : 8)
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
                        .frame(width: 2, height: 22)
                        .position(x: midX, y: geo.size.height - 11)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            guard !disabled else { return }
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
                            startAngle = nil
                            isDragging = false
                        }
                )
            }
            .frame(height: 30)
            .opacity(disabled ? 0.35 : 1)
        }
    }
}

// MARK: - Grid-Aware Compact Slider

private struct GridAwareSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var defaultValue: Double = 0
    var format: (Double) -> String
    @Binding var isDragging: Bool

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
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Text(format(value))
                        .font(.caption.weight(isModified ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(isModified ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
            }
            Slider(value: $value, in: range, step: step) { editing in
                isDragging = editing
            }
            .controlSize(.small)
            .frame(height: 24)
        }
    }
}
