import SwiftUI
import UniformTypeIdentifiers
import CxoShared

private let curveTitles = ["线性", "柔和对比", "强对比", "哑光"]
private let grainFormatTitles = ["35mm", "中画幅", "大画幅", "手动"]
private let edgePositionTitles = ["全部", "左", "上", "右", "下"]
let modelImportContentTypes: [UTType] = [.folder, .zip, .package, .item]

struct PerspectiveAspectPreset: Identifiable {
    let id: String
    let label: String
    let value: Double?

    static let all: [PerspectiveAspectPreset] = [
        .init(id: "orig", label: "原比例", value: nil),
        .init(id: "3:2", label: "3:2", value: 1.5),
        .init(id: "4:3", label: "4:3", value: 4.0 / 3.0),
        .init(id: "1:1", label: "1:1", value: 1.0),
        .init(id: "16:9", label: "16:9", value: 16.0 / 9.0),
        .init(id: "2:3", label: "2:3", value: 2.0 / 3.0),
        .init(id: "3:4", label: "3:4", value: 3.0 / 4.0),
        .init(id: "9:16", label: "9:16", value: 9.0 / 16.0),
    ]

    static func match(_ aspect: Double?) -> String {
        guard let aspect else { return "orig" }
        return all.first { preset in
            guard let v = preset.value else { return false }
            return abs(v - aspect) < 0.005
        }?.id ?? "orig"
    }
}

extension PerspectiveConfig.Mode: CaseIterable, Identifiable {
    static var allCases: [PerspectiveConfig.Mode] { [.off, .vertical, .horizontal, .auto, .manual, .full] }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "关闭"
        case .auto: "自动"
        case .vertical: "垂直"
        case .horizontal: "水平"
        case .manual: "手动"
        case .full: "全向"
        }
    }
}

struct StrengthSection: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        PanelSection(title: "胶片强度") {
            ParamSlider(title: model.selectedFilm?.name ?? "强度", value: model.intBinding(\.strength),
                        range: 0...200, defaultValue: 100)
        }
    }
}

/// A switchable module: header with on/off switch and reset button; the body only shows while it is on.
struct ModuleSection<Content: View>: View {
    let title: String
    @Binding var isOn: Bool
    var enabled = true
    var reset: (() -> Void)?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Toggle(isOn: $isOn) { Text(title).font(.subheadline.weight(.semibold)) }
                    .disabled(!enabled)
                if let reset, isOn {
                    Button(action: reset) { Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            if isOn { content() }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct GroupHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.title3.weight(.semibold)).padding(.horizontal, 6).padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LightSection: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        @Bindable var m = model
        ModuleSection(title: "光线", isOn: $m.look.lightOn, reset: { model.look.resetLight() }) {
            ParamSlider(title: "曝光", value: model.floatBinding(\.exposure), range: -3...3, step: 0.05,
                        format: { String(format: "%+.2f EV", $0) })
            ParamSlider(title: "亮度", value: model.intBinding(\.brightness), range: -100...100)
            ParamSlider(title: "对比度", value: model.intBinding(\.contrast), range: -100...100)
            ParamSlider(title: "高光", value: model.intBinding(\.highlights), range: -100...100)
            ParamSlider(title: "阴影", value: model.intBinding(\.shadows), range: -100...100)
            ParamSlider(title: "白色", value: model.intBinding(\.whites), range: -100...100)
            ParamSlider(title: "黑色", value: model.intBinding(\.blacks), range: -100...100)
            Picker("色调曲线", selection: $m.look.curve) {
                ForEach(0..<curveTitles.count, id: \.self) { Text(curveTitles[$0]).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

struct ColorSection: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        @Bindable var m = model
        ModuleSection(title: "色彩", isOn: $m.look.colorOn, reset: { model.look.resetColor() }) {
            ParamSlider(title: "色温", value: model.intBinding(\.temperature), range: -100...100)
            ParamSlider(title: "色调", value: model.intBinding(\.tint), range: -100...100)
            ParamSlider(title: "色相", value: model.intBinding(\.hue), range: -180...180)
            ParamSlider(title: "饱和度", value: model.intBinding(\.saturation), range: -100...100)
            ParamSlider(title: "自然饱和度", value: model.intBinding(\.vibrance), range: -100...100)
        }
    }
}

private struct OriginalCompareButton: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: model.showOriginal ? "eye.fill" : "eye")
                .font(.caption)
            Text(UIDevice.current.userInterfaceIdiom == .pad ? "对比" : "长按对比")
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(model.showOriginal ? Color.black : Color.primary)
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
        .fixedSize(horizontal: true, vertical: false)
        .background(model.showOriginal ? Color.accentColor : Color.white.opacity(0.08), in: Capsule())
        .contentShape(Capsule())
        .accessibilityLabel("长按对比")
        .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 50, perform: {}, onPressingChanged: {
            model.showOriginal = $0
        })
    }
}

struct DenoiseSection: View {
    @Environment(EditorModel.self) private var model
    @State private var showSigmaControls = false
    @State private var showModelImporter = false

    private var route: RawRoute { model.currentRawRoute }
    private var canEnable: Bool { route == .cameraRaw && model.hasAnyDenoiseModel }

    private func shortModelLabel(_ id: String) -> String {
        switch id {
        case "drunet_rgb_512": "DRUNet"
        case "nafnet_rgb_512": "NAFNet"
        default: id
        }
    }

    var body: some View {
        @Bindable var m = model
        VStack(alignment: .leading, spacing: 10) {
            if route == .raw9Linear {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("RAW 9 已端侧降噪 · 外挂 AI 降噪已旁路")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if route != .cameraRaw {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("仅 LibRaw 单帧相机 RAW 支持外挂 AI 降噪")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if !model.hasAnyDenoiseModel {
                VStack(alignment: .leading, spacing: 8) {
                    Label("未检测到本地降噪模型权重", systemImage: "cube.transparent")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("外挂 AI 降噪已暂停，不影响光学虚化、人像精修、透视矫正与原有胶片显影。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let defaultSpec = model.denoiseModelSpecs.first(where: { $0.id == "drunet_rgb_512" }) ?? model.denoiseModelSpecs.first,
                       defaultSpec.downloadURL != nil {
                        if model.downloadingModelID == defaultSpec.id {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: model.modelDownloadProgress)
                                HStack {
                                    Text(model.modelDownloadDetail.isEmpty ? "正在下载…" : model.modelDownloadDetail)
                                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                                    Spacer()
                                    Button("取消") { model.cancelModelDownload() }
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                        } else {
                            Button {
                                model.downloadModel(defaultSpec)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.circle.fill")
                                    Text("一键下载 \(model.modelDisplayName(defaultSpec.id))")
                                }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.black)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.downloadingModelID != nil || model.isImportingModel)
                        }
                    }
                    Button {
                        showModelImporter = true
                    } label: {
                        HStack(spacing: 6) {
                            if model.isImportingModel {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                            }
                            Text(model.isImportingModel ? "正在导入模型…" : "从本地文件导入（.mlpackage / .zip）")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isImportingModel || model.downloadingModelID != nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    // Single top row: Master toggle + Model capsule + Long-press compare
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(
                            get: { canEnable && m.look.denoise.enabled },
                            set: { newValue in
                                guard canEnable else { return }
                                if newValue && !model.isDenoiseModelAvailable(m.look.denoise.model) {
                                    m.look.denoise.model = model.preferredDenoiseModelID
                                }
                                m.look.denoise.enabled = newValue
                            }
                        )) {
                            Text("AI 降噪").font(.subheadline.weight(.semibold))
                        }
                        .fixedSize()

                        Menu {
                            ForEach(model.denoiseModelSpecs, id: \.id) { spec in
                                let available = model.isDenoiseModelAvailable(spec.id)
                                Button {
                                    m.look.denoise.model = spec.id
                                } label: {
                                    let label = shortModelLabel(spec.id)
                                    if m.look.denoise.model == spec.id {
                                        Label(available ? label : "\(label)（未安装）", systemImage: "checkmark")
                                    } else {
                                        Text(available ? label : "\(label)（未安装）")
                                    }
                                }
                                .disabled(!available)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(shortModelLabel(m.look.denoise.model))
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.08), in: Capsule())
                        }

                        Spacer(minLength: 0)

                        OriginalCompareButton()
                    }

                    if m.look.denoise.enabled {
                        ParamSlider(
                            title: "色度降噪",
                            value: model.floatBinding(\.denoise.chroma_strength),
                            range: 0...1,
                            step: 0.01,
                            defaultValue: 0.85,
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )
                        ParamSlider(
                            title: "亮度降噪",
                            value: model.floatBinding(\.denoise.luma_strength),
                            range: 0...1,
                            step: 0.01,
                            defaultValue: 0.35,
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )

                        if m.look.denoise.model == "drunet_rgb_512" {
                            DisclosureGroup(isExpanded: $showSigmaControls) {
                                VStack(spacing: 6) {
                                    Toggle("Auto ISO 噪点估计", isOn: Binding(
                                        get: { m.look.denoise.sigma == nil },
                                        set: { auto in m.look.denoise.sigma = auto ? nil : 0.02 }
                                    ))
                                    .font(.footnote)
                                    if m.look.denoise.sigma != nil {
                                        ParamSlider(
                                            title: "Sigma",
                                            value: Binding(
                                                get: { Double(m.look.denoise.sigma ?? 0.02) },
                                                set: { m.look.denoise.sigma = Float($0) }
                                            ),
                                            range: 0.005...0.5,
                                            step: 0.005,
                                            defaultValue: 0.02,
                                            format: { String(format: "%.3f", $0) }
                                        )
                                    }
                                }
                                .padding(.top, 4)
                            } label: {
                                HStack {
                                    Text("Sigma / Auto ISO").font(.footnote.weight(.medium))
                                    Spacer()
                                    Text(m.look.denoise.sigma.map { String(format: "%.3f", $0) } ?? "Auto")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .tint(.secondary)
                        }

                        Text("可双指放大画布检查暗部；导出时将执行全分辨率降噪。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        .fileImporter(
            isPresented: $showModelImporter,
            allowedContentTypes: modelImportContentTypes,
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.importModelFile(from: url)
            }
        }
    }
}

struct PortraitSection: View {
    @Environment(EditorModel.self) private var model
    @State private var portraitTab: PortraitSectionTab = .blemish

    private var currentGroupHasChanges: Bool {
        switch portraitTab {
        case .blemish: model.look.portrait.hasBlemishChanges
        case .skin: model.look.portrait.hasSkinChanges
        case .face: model.look.portrait.hasFaceChanges
        case .body: model.look.portrait.hasBodyChanges
        }
    }

    private func resetCurrentGroup() {
        switch portraitTab {
        case .blemish:
            model.look.portrait.resetBlemish()
            model.isBlemishSpotTapActive = false
        case .skin:
            model.look.portrait.resetSkin()
        case .face:
            model.look.portrait.resetFace()
        case .body:
            model.look.portrait.resetBody()
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    var body: some View {
        @Bindable var m = model
        let enablePortrait = {
            if !model.look.portrait.enabled { model.look.portrait.enabled = true }
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Toggle(isOn: $m.look.portrait.enabled) {
                    Text("人像精修").font(.subheadline.weight(.semibold))
                }
                .fixedSize()

                Spacer(minLength: 0)

                OriginalCompareButton()

                Button("重置本组") {
                    resetCurrentGroup()
                }
                .font(.footnote)
                .frame(minHeight: 44)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(!currentGroupHasChanges)
            }

            if m.look.portrait.enabled {
                // 4-Section 44pt Liquid Glass Segmented Pills
                GlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(PortraitSectionTab.allCases) { tab in
                            let selected = (portraitTab == tab)
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { portraitTab = tab }
                                if tab != .blemish { model.isBlemishSpotTapActive = false }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Text(tab.title)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Color.black : Color.primary)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                        }
                    }
                }

                if portraitTab != .body && model.currentPortraitFaceCount == 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "person.slash")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("未检测到人脸，面部修容已安全旁路")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if portraitTab == .body && model.currentPortraitBodyCount == 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "figure.stand")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("未检测到身体骨骼，身材瘦身已安全旁路")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                switch portraitTab {
                case .blemish:
                    if model.isSkinRetouchModelAvailable {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                            Text("AI 祛痘已就绪")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    ParamSlider(
                        title: "自动祛痘",
                        value: Binding(
                            get: { Double(model.look.portrait.acne) },
                            set: { model.look.portrait.acne = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自动祛斑",
                        value: Binding(
                            get: { Double(model.look.portrait.freckles) },
                            set: { model.look.portrait.freckles = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "祛油光",
                        value: Binding(
                            get: { Double(model.look.portrait.deShine) },
                            set: { model.look.portrait.deShine = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "黑眼圈 / 泪沟",
                        value: Binding(
                            get: { Double(model.look.portrait.darkCircles) },
                            set: { model.look.portrait.darkCircles = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "法令纹",
                        value: Binding(
                            get: { Double(model.look.portrait.smileLines) },
                            set: { model.look.portrait.smileLines = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "抬头 / 眼尾纹",
                        value: Binding(
                            get: { Double(model.look.portrait.wrinkles) },
                            set: { model.look.portrait.wrinkles = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )

                    HStack(spacing: 6) {
                        Button {
                            model.isBlemishSpotTapActive.toggle()
                            if model.isBlemishSpotTapActive { enablePortrait() }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "wand.and.stars")
                                    .font(.caption)
                                Text(model.isBlemishSpotTapActive ? "点按祛痘中" : "点按祛痘笔")
                                    .font(.caption.weight(.semibold))
                                if !model.look.portrait.blemishSpots.isEmpty {
                                    Text("(\(model.look.portrait.blemishSpots.count))")
                                        .font(.caption.monospacedDigit())
                                }
                            }
                            .foregroundStyle(model.isBlemishSpotTapActive ? Color.black : Color.primary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .glass(in: Capsule(), interactive: true, tint: model.isBlemishSpotTapActive ? Color.accentColor : nil)

                        if model.isBlemishSpotTapActive {
                            ForEach(BlemishSpotBrushSize.allCases) { sz in
                                let isSel = (model.blemishSpotSize == sz)
                                Button {
                                    model.blemishSpotSize = sz
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                } label: {
                                    Text(sz.title)
                                        .font(.caption.weight(isSel ? .semibold : .regular))
                                        .foregroundStyle(isSel ? Color.black : Color.primary)
                                        .frame(minWidth: 36, minHeight: 44)
                                }
                                .buttonStyle(.plain)
                                .glass(in: Capsule(), interactive: true, tint: isSel ? Color.accentColor : nil)
                            }
                        }

                        Spacer(minLength: 0)

                        Button {
                            model.undoLastBlemishSpot()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(model.look.portrait.blemishSpots.isEmpty ? Color.secondary : Color.primary)
                        .glass(in: Circle(), interactive: true)
                        .disabled(model.look.portrait.blemishSpots.isEmpty)
                    }

                case .skin:
                    GlassGroup(spacing: 6) {
                        HStack(spacing: 6) {
                            ForEach(PortraitSmoothMode.allCases) { mode in
                                let selected = (model.look.portrait.smoothMode == mode)
                                Button {
                                    model.look.portrait.smoothMode = mode
                                    enablePortrait()
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                } label: {
                                    Text(mode == .neutralGray ? "中性灰磨皮" : "高低频磨皮")
                                        .font(.caption.weight(selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? Color.black : Color.primary)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.plain)
                                .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                            }
                        }
                    }

                    ParamSlider(
                        title: "磨皮强度",
                        value: Binding(
                            get: { Double(model.look.portrait.smooth) },
                            set: { model.look.portrait.smooth = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "质感保留",
                        value: Binding(
                            get: { Double(model.look.portrait.texture) },
                            set: { model.look.portrait.texture = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0.65,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "肤色透亮",
                        value: Binding(
                            get: { Double(model.look.portrait.skinTone) },
                            set: { model.look.portrait.skinTone = Float($0); enablePortrait() }
                        ),
                        range: -1...1, step: 0.02, defaultValue: 0,
                        format: { String(format: "%+d", Int(($0 * 100).rounded())) }
                    )
                    ParamSlider(
                        title: "统一色相",
                        value: Binding(
                            get: { Double(model.look.portrait.skinEven) },
                            set: { model.look.portrait.skinEven = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "统一饱和度",
                        value: Binding(
                            get: { Double(model.look.portrait.skinSatEven) },
                            set: { model.look.portrait.skinSatEven = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "柔化阴影",
                        value: Binding(
                            get: { Double(model.look.portrait.skinShadowLift) },
                            set: { model.look.portrait.skinShadowLift = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "肤色红润",
                        value: Binding(
                            get: { Double(model.look.portrait.skinRosy) },
                            set: { model.look.portrait.skinRosy = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )

                case .face:
                    ParamSlider(
                        title: "自动瘦脸",
                        value: Binding(
                            get: { Double(model.look.portrait.faceSlim) },
                            set: { model.look.portrait.faceSlim = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "V 脸微收",
                        value: Binding(
                            get: { Double(model.look.portrait.vFace) },
                            set: { model.look.portrait.vFace = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "颧骨微收",
                        value: Binding(
                            get: { Double(model.look.portrait.cheekboneSlim) },
                            set: { model.look.portrait.cheekboneSlim = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自然大眼",
                        value: Binding(
                            get: { Double(model.look.portrait.eyeEnlarge) },
                            set: { model.look.portrait.eyeEnlarge = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "亮眼 / 眼神光",
                        value: Binding(
                            get: { Double(model.look.portrait.eyeBrighten) },
                            set: { model.look.portrait.eyeBrighten = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自然洁牙",
                        value: Binding(
                            get: { Double(model.look.portrait.teethWhiten) },
                            set: { model.look.portrait.teethWhiten = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自然唇色",
                        value: Binding(
                            get: { Double(model.look.portrait.lipTint) },
                            set: { model.look.portrait.lipTint = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )

                case .body:
                    ParamSlider(
                        title: "一键整体瘦身",
                        value: Binding(
                            get: { Double(model.look.portrait.bodySlim) },
                            set: { model.look.portrait.bodySlim = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自动瘦腰",
                        value: Binding(
                            get: { Double(model.look.portrait.waistSlim) },
                            set: { model.look.portrait.waistSlim = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "长腿 / 增高",
                        value: Binding(
                            get: { Double(model.look.portrait.legLengthen) },
                            set: { model.look.portrait.legLengthen = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "自然小头",
                        value: Binding(
                            get: { Double(model.look.portrait.headShrink) },
                            set: { model.look.portrait.headShrink = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                    ParamSlider(
                        title: "瘦臂瘦腿",
                        value: Binding(
                            get: { Double(model.look.portrait.limbSlim) },
                            set: { model.look.portrait.limbSlim = Float($0); enablePortrait() }
                        ),
                        range: 0...1, step: 0.01, defaultValue: 0,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onChange(of: m.look.portrait.enabled) { _, enabled in
            if !enabled { model.isBlemishSpotTapActive = false }
        }
    }
}

struct BokehSection: View {
    @Environment(EditorModel.self) private var model
    @State private var showDepthImporter = false
    @State private var showAdvancedOptics = false

    var body: some View {
        @Bindable var m = model
        let enableBokeh = {
            if !model.look.bokeh.enabled { model.look.bokeh.enabled = true }
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Toggle(isOn: $m.look.bokeh.enabled) {
                    Text("物理光学虚化").font(.subheadline.weight(.semibold))
                }
                .fixedSize()

                Spacer(minLength: 0)

                OriginalCompareButton()

                Button("重置") {
                    model.look.resetBokeh()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .font(.footnote)
                .disabled(!model.look.hasBokehChanges)
            }

            if m.look.bokeh.enabled {
                if let depthSource = model.currentDepthSource {
                    HStack(spacing: 6) {
                        Image(systemName: depthSource == .personSegmentation ? "person.fill.viewfinder" : "cube.fill")
                            .font(.caption)
                            .foregroundStyle(depthSource == .personSegmentation ? Color.orange : Color.accentColor)
                        Text("深度来源：\(depthSource.displayLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }

                if !model.isDepthModelAvailable && model.currentDepthSource != .hardwareDisparity {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("未安装 AI 深度模型，当前使用人像分割兜底。一键下载 Depth Anything V2 可解锁全场景真景深。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let depthSpec = model.depthModelSpec, depthSpec.downloadURL != nil {
                            if model.downloadingModelID == depthSpec.id {
                                VStack(alignment: .leading, spacing: 4) {
                                    ProgressView(value: model.modelDownloadProgress)
                                    HStack {
                                        Text(model.modelDownloadDetail.isEmpty ? "正在下载…" : model.modelDownloadDetail)
                                            .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                                        Spacer()
                                        Button("取消") { model.cancelModelDownload() }
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.orange)
                                    }
                                }
                            } else {
                                Button {
                                    model.downloadModel(depthSpec)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "arrow.down.circle.fill")
                                        Text("一键下载深度模型")
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.black)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(model.downloadingModelID != nil || model.isImportingModel)
                            }
                        }
                        Button {
                            showDepthImporter = true
                        } label: {
                            HStack(spacing: 6) {
                                if model.isImportingModel {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "square.and.arrow.down")
                                }
                                Text(model.isImportingModel ? "正在导入…" : "或从本地导入（.mlpackage / .zip）")
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isImportingModel || model.downloadingModelID != nil)
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)], spacing: 6) {
                    ForEach(LensBokehProfile.allCases) { profile in
                        let selected = m.look.bokeh.lensProfile == profile
                        Button {
                            var next = m.look.bokeh
                            next.applyProfileDefaults(profile)
                            next.enabled = true
                            m.look.bokeh = next
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text(profile.title)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(selected ? Color.black : Color.primary)
                                .background(
                                    selected ? Color.accentColor : Color.white.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                ParamSlider(
                    title: "模拟光圈",
                    value: Binding(
                        get: { Double(model.look.bokeh.aperture) },
                        set: { model.look.bokeh.aperture = Float($0); enableBokeh() }
                    ),
                    range: 0.95...8.0, step: 0.05, defaultValue: 1.4,
                    format: { String(format: "f/%.2g", $0) }
                )

                ParamSlider(
                    title: "焦平面景深",
                    value: Binding(
                        get: { Double(model.look.bokeh.dofWidth) },
                        set: { model.look.bokeh.dofWidth = Float($0); enableBokeh() }
                    ),
                    range: 0.02...0.45, step: 0.01, defaultValue: 0.14,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )

                DisclosureGroup(isExpanded: $showAdvancedOptics) {
                    VStack(spacing: 4) {
                        ParamSlider(
                            title: "口径蚀（猫眼）",
                            value: Binding(
                                get: { Double(model.look.bokeh.catEye) },
                                set: { model.look.bokeh.catEye = Float($0); enableBokeh() }
                            ),
                            range: 0...1, step: 0.01, defaultValue: Double(m.look.bokeh.lensProfile.defaultCatEye),
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )
                        ParamSlider(
                            title: "旋焦",
                            value: Binding(
                                get: { Double(model.look.bokeh.swirl) },
                                set: { model.look.bokeh.swirl = Float($0); enableBokeh() }
                            ),
                            range: 0...1, step: 0.01, defaultValue: Double(m.look.bokeh.lensProfile.defaultSwirl),
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )
                        ParamSlider(
                            title: "高光光斑保护",
                            value: Binding(
                                get: { Double(model.look.bokeh.highlightBoost) },
                                set: { model.look.bokeh.highlightBoost = Float($0); enableBokeh() }
                            ),
                            range: 0...1, step: 0.01, defaultValue: Double(m.look.bokeh.lensProfile.defaultHighlightBoost),
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )
                        ParamSlider(
                            title: "轴向色散 LoCA",
                            value: Binding(
                                get: { Double(model.look.bokeh.chromatic) },
                                set: { model.look.bokeh.chromatic = Float($0); enableBokeh() }
                            ),
                            range: 0...1, step: 0.01, defaultValue: Double(m.look.bokeh.lensProfile.defaultChromatic),
                            format: { "\(Int(($0 * 100).rounded()))%" }
                        )
                    }
                    .padding(.top, 4)
                } label: {
                    Text("镜头光学特性微调").font(.footnote.weight(.medium))
                }
                .tint(.secondary)

                Text(String(
                    format: "轻点画布可重设对焦点（当前 %.0f%%, %.0f%%）",
                    m.look.bokeh.focusX * 100,
                    m.look.bokeh.focusY * 100
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .fileImporter(
            isPresented: $showDepthImporter,
            allowedContentTypes: modelImportContentTypes,
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.importModelFile(from: url)
            }
        }
    }
}

struct CompositionEntryCard: View {
    @Environment(EditorModel.self) private var model

    private var summary: String {
        let p = model.look.perspective
        if !p.appliesGeometry { return "未调整" }
        var parts: [String] = []
        if p.correctsPerspective && (p.mode != .full || p.hasManualAngles) {
            if p.mode == .manual {
                parts.append("透视 手动")
            } else {
                parts.append("透视 \(p.mode.title) \(Int((p.strength * 100).rounded()))%")
            }
        }
        if p.normalizedQuarterTurns != 0 {
            parts.append("\(p.normalizedQuarterTurns * 90)°")
        }
        if abs(p.rotation_deg) > 0.05 {
            parts.append(String(format: "旋转 %+.1f°", p.rotation_deg))
        }
        if let aspect = p.aspect {
            parts.append(String(format: "画幅 %.2f", aspect))
        }
        return parts.isEmpty ? "已开启" : parts.joined(separator: " · ")
    }

    var body: some View {
        Button { model.enterCompositionMode() } label: {
            HStack(spacing: 10) {
                Image(systemName: "crop.rotate")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("裁切与自动透视")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(summary)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Optional external PurePhoto-SPAN / Real-ESRGAN Super-Resolution inspector section (export-only, 50MP cap).
struct SuperResSection: View {
    @Environment(EditorModel.self) private var model
    @State private var showModelImporter = false
    @State private var showSRCompare = false

    private var requestedScaleForPlan: SuperResScale {
        model.look.superRes.scale == .off ? .x2 : model.look.superRes.scale
    }

    private var predictedPlan: SuperResPlan? {
        guard let photo = model.currentPhoto else { return nil }
        let eff = model.estimatedPostCropSize(for: photo)
        return SuperRes.plan(width: eff.width, height: eff.height, requestedScale: requestedScaleForPlan)
    }

    var body: some View {
        @Bindable var m = model
        let installed = model.isSuperResModelAvailable
        let plan = predictedPlan
        let bypassed = plan?.bypassedBecauseAlreadyHighRes ?? false

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("AI 超分").font(.subheadline.weight(.semibold))

                Text(installed ? model.activeSuperResModelName : "导出时执行")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.07), in: Capsule())

                Spacer(minLength: 0)

                Button("重置") {
                    model.look.resetSuperRes()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .font(.footnote)
                .frame(minHeight: 44)
                .disabled(!model.look.hasSuperResChanges)
            }

            Picker("超分倍率", selection: Binding(
                get: { installed ? model.look.superRes.scale : .off },
                set: { newScale in
                    guard installed else { return }
                    model.look.superRes.scale = newScale
                }
            )) {
                ForEach(SuperResScale.allCases) { scale in
                    Text(scale.title).tag(scale)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!installed)

            if !installed {
                VStack(alignment: .leading, spacing: 8) {
                    Label("未安装外置 AI 超分模型（优先 PurePhoto_SPAN_x4.mlpackage）", systemImage: "cube.transparent")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    if let srSpec = model.downloadableSuperResSpec {
                        if model.downloadingModelID == srSpec.id {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: model.modelDownloadProgress)
                                HStack {
                                    Text(model.modelDownloadDetail.isEmpty ? "正在下载超分模型…" : model.modelDownloadDetail)
                                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                                    Spacer()
                                    Button("取消") { model.cancelModelDownload() }
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                        } else {
                            Button {
                                model.downloadModel(srSpec)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.circle.fill")
                                    Text("一键下载 \(model.modelDisplayName(srSpec.id))")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.black)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.downloadingModelID != nil || model.isImportingModel)
                        }
                    }

                    Button {
                        showModelImporter = true
                    } label: {
                        HStack(spacing: 6) {
                            if model.isImportingModel {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                            }
                            Text(model.isImportingModel ? "正在导入模型…" : "从本地导入 PurePhoto-SPAN / 超分模型（.mlpackage / .zip）")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isImportingModel || model.downloadingModelID != nil)
                }
                .padding(10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                if let plan {
                    if bypassed {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.seal")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text("原图已达 5000 万像素以上，AI 超分已旁路")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("预计输出")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(SuperRes.formattedSummary(width: plan.inputWidth, height: plan.inputHeight, requestedScale: requestedScaleForPlan))
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(model.look.superRes.enabled ? Color.accentColor : Color.primary)
                            }
                            Text("16-bit Display P3 亮度细节迁移 · 上限 5000 万像素 · 胶片颗粒在超分后原生合成")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                if model.look.superRes.enabled && !bypassed {
                    ParamSlider(
                        title: "AI 细节融合",
                        value: Binding(
                            get: { Double(model.look.superRes.detail) },
                            set: { model.look.superRes.detail = Float($0) }
                        ),
                        range: 0...1,
                        step: 0.01,
                        defaultValue: 0.75,
                        format: { "\(Int(($0 * 100).rounded()))%" }
                    )
                }

                Button {
                    showSRCompare = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.split.2x1")
                        Text("局部对比（\(model.activeSuperResModelName)）")
                    }
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.currentPhoto == nil)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .sheet(isPresented: $showSRCompare) {
            SRCompareView()
                .environment(model)
        }
        .fileImporter(
            isPresented: $showModelImporter,
            allowedContentTypes: modelImportContentTypes,
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.importModelFile(from: url)
            }
        }
    }
}

/// The single scrolling "Customize" list: Film / Composition / Development / Graphical effects.
struct CustomizeView: View {
    var body: some View {
        VStack(spacing: 12) {
            GroupHeader("胶片")
            StrengthSection()
            GrainView()
            GroupHeader("构图与降噪")
            CompositionEntryCard()
            DenoiseSection()
            GroupHeader("人像与光学虚化")
            PortraitSection()
            BokehSection()
            GroupHeader("显影")
            LightSection()
            ColorSection()
            GroupHeader("图形效果")
            EdgeView()
        }
    }
}

struct AdjustView: View {
    var body: some View { CustomizeView() }
}

struct GrainView: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        @Bindable var m = model
        let runtime = model.runtime
        ModuleSection(title: "颗粒", isOn: $m.look.grainOn, enabled: runtime?.grainAvailable ?? false,
                      reset: { model.look.grainID = ""; model.look.grainIntensity = 100; model.look.grainFormat = 0; model.look.grainSize = 1 }) {
            let follows = runtime?.grainIdentifiers.contains(model.selectedFilm?.token ?? "") ?? false
            Picker("颗粒样式", selection: $m.look.grainID) {
                if follows { Text("跟随胶片").tag("") }
                ForEach(runtime?.grainIdentifiers ?? [], id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            if !follows && model.look.grainID.isEmpty {
                Text("该胶片没有对应颗粒，已使用第一种颗粒").font(.footnote).foregroundStyle(.secondary)
            }
            Picker("画幅", selection: $m.look.grainFormat) {
                ForEach(0..<grainFormatTitles.count, id: \.self) { Text(grainFormatTitles[$0]).tag($0) }
            }
            .pickerStyle(.segmented)
            ParamSlider(title: "强度", value: model.intBinding(\.grainIntensity), range: 0...200, defaultValue: 100)
            if model.look.grainFormat == 3 {
                ParamSlider(title: "颗粒大小", value: model.floatBinding(\.grainSize), range: 0.5...5, step: 0.1,
                            defaultValue: 1, format: { String(format: "%.1f", $0) })
            }
            HStack {
                Text("随机种子").font(.footnote)
                Spacer()
                Text("\(model.look.grainSeed)").monospacedDigit().foregroundStyle(.secondary).font(.footnote)
                Button { model.look.grainSeed = Int64.random(in: 0...999_999) } label: { Image(systemName: "dice") }
                    .buttonStyle(.bordered)
            }
        }
        if !(runtime?.grainAvailable ?? false) {
            Text("内置颗粒包未找到").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
        }
    }
}

struct EdgeView: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        @Bindable var m = model
        let choices = model.runtime?.edgeDefects ?? []
        let current = choices.first { $0.id == model.look.edgeID }
        ModuleSection(title: "边缘与漏光", isOn: $m.look.edgeOn,
                      reset: { model.look.edgeID = ""; model.look.edgeIntensity = 50; model.look.edgePosition = 0 }) {
            Picker("效果", selection: $m.look.edgeID) {
                Text("无").tag("")
                ForEach(choices, id: \.id) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            if current != nil {
                ParamSlider(title: "强度", value: model.intBinding(\.edgeIntensity), range: 0...100, defaultValue: 50)
                if current?.isNotEdge == false {
                    Picker("位置", selection: $m.look.edgePosition) {
                        ForEach(0..<edgePositionTitles.count, id: \.self) { Text(edgePositionTitles[$0]).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                HStack {
                    Text("随机种子").font(.footnote)
                    Spacer()
                    Text("\(model.look.edgeSeed)").monospacedDigit().foregroundStyle(.secondary).font(.footnote)
                    Button { model.look.edgeSeed = Int64.random(in: 0...999_999) } label: { Image(systemName: "dice") }
                        .buttonStyle(.bordered)
                }
            }
        }
    }
}

/// Full-screen export: a live preview of the result next to the options.
struct ExportView: View {
    // The export sheet owns an explicit reference to the existing editor model.
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    let mode: ExportMode      // .single: export panel; .sheet: the contact-sheet panel
    var embedded = false      // true when hosted inside the iPad side panel (no nav bar / 完成)
    @State private var editing: PhotoRef?

    private struct PhotoRef: Identifiable { let id: UUID }
    @State private var scope: ExportScope = .current
    @State private var preview: UIImage?

    /// Falls back to the current photo when the chosen scope no longer applies.
    private var effectiveScope: ExportScope {
        if model.photos.count < 2 { return .current }
        if scope == .selected && model.selection.isEmpty { return .current }
        return scope
    }

    private struct PreviewKey: Hashable {
        let mode: ExportMode, watermark: Watermark?, format: SheetFormat, columns: Int, vertical: Bool, perPhoto: [Bool], crops: [SheetCrop], photo: UUID?, count: Int, picked: Set<UUID>, indigoMode: IndigoColorMode, renderVersion: Int
    }

    @State private var encodedSummary: String?

    private func dimensions(_ size: (width: Int, height: Int)) -> String {
        let mp = Double(size.width) * Double(size.height) / 1_000_000
        return "\(size.width)×\(size.height) · \(String(format: "%.2f", mp)) MP"
    }

    private func sourceDetails(_ photo: Photo) -> some View {
        let source = photo.source
        let ext = source.url.pathExtension.uppercased()
        let bytes = source.fileBytes.map { String(format: "%.1f MB", Double($0) / 1_000_000) } ?? "大小未知"
        let kind = source.detectedType.flatMap { UTType($0)?.preferredFilenameExtension?.uppercased() }
        let detected = kind.flatMap { $0 == ext ? nil : " · ImageIO \($0)" } ?? ""
        let route = photo.thumb?.cameraRaw != nil ? "LibRaw" : (photo.thumb?.linearRaw != nil ? "系统 RAW" : "图像")
        let edge = model.exportOptions.maxEdge
        return VStack(alignment: .leading, spacing: 5) {
            Text("当前照片 · \(photo.name)").fontWeight(.medium)
            Text("导入  \(ext.isEmpty ? "无后缀" : ext) · \(bytes)\(detected)")
            Text("原图  \(dimensions(source.pixelSize))")
            if source.imageIOSize.width > 0 && source.imageIOSize != source.pixelSize {
                Text("ImageIO  \(dimensions(source.imageIOSize))")
            }
            if photo.ready { Text("预览解码  \(photo.source.isIndigoDNG ? "Indigo" : route)") }
            let baseEst = source.estimatedSize(maxEdge: edge)
            let superResActive = photo.look.superRes.enabled && model.isSuperResModelAvailable
            if superResActive {
                let eff = model.estimatedPostCropSize(for: photo, maxEdge: 0)
                let reqScale = photo.look.superRes.scale
                let srPlan = SuperRes.plan(width: eff.width, height: eff.height, requestedScale: reqScale)
                if srPlan.bypassedBecauseAlreadyHighRes {
                    Text("预计输出  \(dimensions((srPlan.outputWidth, srPlan.outputHeight)))")
                    Text("原图已达 5000 万像素以上，AI 超分已旁路。").foregroundStyle(.secondary)
                } else {
                    Text("预计输出  \(SuperRes.formattedSummary(width: srPlan.inputWidth, height: srPlan.inputHeight, requestedScale: reqScale))")
                        .foregroundStyle(Color.accentColor)
                }
            } else {
                Text("预计输出  \(dimensions(baseEst))")
            }
            if edge > 0 {
                if superResActive {
                    Text("已开启 AI 超分：导出时将自动忽略 \(edge) px 长边限制，按超分原尺寸输出。").foregroundStyle(.secondary)
                } else {
                    Text("长边限制为 \(edge) px，需要全像素请选择「原尺寸」。").foregroundStyle(.orange)
                }
            }
            if photo.look.perspective.appliesGeometry || photo.look.watermark != nil {
                Text("估算未计入透视裁切和边框。")
            }
            if !source.isRaw {
                Text("当前文件不是 RAW。如需 RAW，请确认相册中有原件且已授权访问该照片，再重新导入。")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote).monospacedDigit().textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var currentExportSignature: String {
        let o = model.exportOptions
        let targetIDs: String
        if mode == .sheet {
            targetIDs = model.sheetPhotos.map { "\($0.id.uuidString):\($0.filmID):\($0.sheetVertical):\($0.sheetCrop.x):\($0.sheetCrop.y):\($0.sheetCrop.zoom)" }.joined(separator: ",")
        } else {
            switch effectiveScope {
            case .current:
                targetIDs = "\(model.currentID?.uuidString ?? "none"):\(model.selectedFilm?.id ?? ""):\(model.renderVersion):\(model.look.watermark?.hashValue ?? 0)"
            case .selected:
                targetIDs = model.photos.filter { model.selection.contains($0.id) }.map { "\($0.id.uuidString):\($0.filmID):\($0.look.watermark?.hashValue ?? 0)" }.joined(separator: ",")
            case .all:
                targetIDs = model.photos.map { "\($0.id.uuidString):\($0.filmID):\($0.look.watermark?.hashValue ?? 0)" }.joined(separator: ",")
            }
        }
        return "\(mode)|\(effectiveScope)|\(targetIDs)|\(model.indigoColorMode.rawValue)|\(o.format.rawValue)|\(o.quality)|\(o.maxEdge)|\(o.sheetFormat.rawValue)|\(o.sheetColumns)|\(o.sheetVertical)|\(o.stripGPS)"
    }

    var body: some View {
        let o = model.exportOptions
        let signature = currentExportSignature
        Group {
            if embedded {
                content
            } else {
                NavigationStack {
                    content
                        .navigationTitle(mode == .sheet ? "胶片索引图" : "导出")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
                }
            }
        }
        .onAppear {
            if model.photos.count > 1, !model.selection.isEmpty { scope = .selected }
            model.clearStaleExport(matching: currentExportSignature)
        }
        .onChange(of: signature) { _, newSignature in
            model.clearStaleExport(matching: newSignature)
        }
        .sheet(item: $editing) { ref in
            SheetCropEditor(photoID: ref.id, windowAspect: model.exportOptions.sheetFormat == .f135 ? 1.5 : 1.0)
                .environment(model)
                .presentationDetents([.large])
                .interactiveDismissDisabled()      // dragging the photo must not pull the sheet down; use 完成
        }
        .task(id: PreviewKey(mode: mode, watermark: model.look.watermark, format: o.sheetFormat, columns: o.sheetColumns, vertical: o.sheetVertical,
                             perPhoto: model.photos.map(\.sheetVertical), crops: model.photos.map(\.sheetCrop), photo: model.currentID, count: model.photos.count, picked: model.selection, indigoMode: model.indigoColorMode, renderVersion: model.renderVersion)) {
            try? await Task.sleep(nanoseconds: 80_000_000)
            if Task.isCancelled { return }
            let image = await model.exportPreview(mode: mode, options: model.exportOptions)
            if !Task.isCancelled { preview = image }
        }
    }

    private var content: some View {
        GeometryReader { geo in
            let wide = geo.size.width > 760
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                previewPane
                    .frame(maxWidth: .infinity, maxHeight: wide ? .infinity : geo.size.height * (embedded ? 0.34 : 0.4))
                ScrollView { options.padding(embedded ? 4 : 14) }
                    .frame(width: wide ? 380 : nil)
            }
        }
    }

    private var previewPane: some View {
        ZStack {
            Color.black.opacity(0.25)
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit().padding(16)
            } else if model.photos.isEmpty {
                Text("没有照片").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
    }

    private var options: some View {
        @Bindable var m = model
        return VStack(spacing: 12) {
            if mode == .single {
                if m.photos.count > 1 {
                    Picker("范围", selection: $scope) {
                        Text("当前照片").tag(ExportScope.current)
                        if !m.selection.isEmpty { Text("所选 \(m.selection.count) 张").tag(ExportScope.selected) }
                        Text("全部 \(m.photos.count) 张").tag(ExportScope.all)
                    }
                    .pickerStyle(.segmented)
                }
            } else {
                PanelSection(title: "索引图") {
                    Picker("画幅", selection: $m.exportOptions.sheetFormat) {
                        ForEach(SheetFormat.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("方向", selection: $m.exportOptions.sheetVertical) {
                        Text("横排").tag(false)
                        Text("竖排").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Stepper(m.exportOptions.sheetVertical ? "每列 \(m.exportOptions.sheetColumns) 张" : "每行 \(m.exportOptions.sheetColumns) 张",
                            value: $m.exportOptions.sheetColumns, in: 2...8)
                    if m.exportOptions.sheetFormat == .f135 {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 14) {
                                Text("每张照片的方向").font(.footnote.weight(.medium))
                                Spacer(minLength: 0)
                                Button("全部横向") { m.setAllSheetVertical(false) }.font(.footnote)
                                Button("全部竖向") { m.setAllSheetVertical(true) }.font(.footnote)
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
                                ForEach(m.sheetPhotos) { photo in SheetOrientationTile(photo: photo) { editing = PhotoRef(id: photo.id) } }
                            }
                            Text("点一下照片调整：横向 / 竖向，再用手指拖动、捏合来调整构图。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("\(m.selection.isEmpty ? "全部" : "所选") \(m.sheetPhotos.count) 张，各自套用自己的胶片和调整。").font(.footnote).foregroundStyle(.secondary)
                }
            }

            PanelSection(title: "输出") {
                Picker("格式", selection: $m.exportOptions.format) {
                    ForEach(OutputFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if m.exportOptions.format == .jpeg {
                    ParamSlider(title: "JPEG 质量", value: Binding(
                        get: { Double(m.exportOptions.quality) }, set: { m.exportOptions.quality = Int($0.rounded()) }),
                        range: 50...100, defaultValue: 98)
                }
                if mode == .single {
                    let currentSuperResActive = (effectiveScope == .current)
                        && (m.currentPhoto?.look.superRes.enabled == true)
                        && m.isSuperResModelAvailable
                    if let photo = m.currentPhoto { sourceDetails(photo) }
                    Picker("长边", selection: $m.exportOptions.maxEdge) {
                        Text("原尺寸").tag(0)
                        ForEach([4096, 3072, 2048, 1080], id: \.self) { Text("\($0) px").tag($0) }
                    }
                    .pickerStyle(.menu)
                    .disabled(currentSuperResActive)
                    if currentSuperResActive {
                        Text("AI 超分已开启，已自动锁定原尺寸输出。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Toggle("移除位置信息（GPS）", isOn: $m.exportOptions.stripGPS)
                }
            }

            PanelSection(title: "导出") {
                let hasFreshExport = !m.exportedURLs.isEmpty && m.exportSignature == currentExportSignature
                if m.isExporting {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(m.exportStageLabel.isEmpty ? (m.exportProgress.isEmpty ? "正在处理全尺寸照片…" : "正在处理 \(m.exportProgress)") : m.exportStageLabel)
                                .font(.footnote.weight(.medium))
                                .monospacedDigit()
                            Spacer(minLength: 0)
                            Button("取消", role: .destructive) { m.cancelExport() }
                                .font(.footnote.weight(.semibold))
                        }
                        if let fraction = m.exportStageFraction {
                            ProgressView(value: fraction, total: 1.0)
                                .tint(Color.accentColor)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    GlassTextButton(title: hasFreshExport ? "重新渲染" : "渲染并导出", systemName: "wand.and.stars", prominent: true) {
                        m.startExport(mode: mode, scope: effectiveScope, signature: currentExportSignature)
                    }
                    .disabled(m.photos.isEmpty)
                }
                if let status = m.exportStatus, !m.isExporting {
                    Label(status.text, systemImage: status.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(status.ok ? Color.green : Color.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if hasFreshExport, !m.isExporting {
                    if let url = m.exportedURLs.first {
                        Group {
                            if let encodedSummary {
                                Text((m.exportedURLs.count > 1 ? "首个文件实测  " : "导出文件实测  ") + encodedSummary)
                                    .font(.footnote).monospacedDigit().textSelection(.enabled)
                            } else {
                                Text("正在核对导出尺寸…").font(.footnote)
                            }
                        }
                        .task(id: url) {
                            encodedSummary = nil
                            let size = await Task.detached { Encoder.encodedSize(url) }.value
                            guard !Task.isCancelled else { return }
                            encodedSummary = size.map(dimensions) ?? "无法读取"
                        }
                    }
                    HStack(spacing: 10) {
                        ShareLink(items: m.exportedURLs) { Label("分享 / 存到文件", systemImage: "square.and.arrow.up").font(.subheadline.weight(.semibold)) }
                            .id(m.exportedURLs)
                            .buttonStyle(.bordered)
                        Button { Task { await m.saveToPhotos() } } label: {
                            if m.isSavingToPhotos {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("存入中…").font(.subheadline.weight(.semibold))
                                }
                            } else {
                                Label("存入相册", systemImage: "photo.badge.plus").font(.subheadline.weight(.semibold))
                            }
                        }
                        .disabled(m.isSavingToPhotos)
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}

/// One photo in the contact-sheet panel; tap to open its framing editor.
struct SheetOrientationTile: View {
    let photo: Photo
    let onEdit: () -> Void

    var body: some View {
        Button(action: onEdit) {
            Color.white.opacity(0.06)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = photo.stripImage ?? photo.originalThumb ?? photo.placeholder {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 3) {
                        Image(systemName: photo.sheetVertical ? "rectangle.portrait" : "rectangle")
                        Text(photo.sheetVertical ? "竖" : "横")
                        if !photo.sheetCrop.isDefault { Image(systemName: "crop") }
                    }
                    .font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .padding(5)
                }
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Frame one photo inside its contact-sheet window by touch: drag to move, pinch (or the slider) to zoom.
/// Uses the same maths as the renderer, so what is framed here is what the sheet shows.
struct SheetCropEditor: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let photoID: UUID
    let windowAspect: Double          // window width / height

    @State private var dragStart: SheetCrop?
    @State private var zoomStart: Double?

    private var photo: Photo? { model.photos.first { $0.id == photoID } }

    var body: some View {
        NavigationStack {
            Group {
                if let photo, let image = photo.stripImage ?? photo.originalThumb ?? photo.placeholder {
                    editor(photo, image)
                } else {
                    Text("照片已移除").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("调整构图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
    }

    private func editor(_ photo: Photo, _ image: UIImage) -> some View {
        let portrait = image.size.height > image.size.width
        let rotate = portrait && !photo.sheetVertical
        let crop = photo.sheetCrop
        return VStack(spacing: 18) {
            GeometryReader { geo in
                let winH = min(360.0, (geo.size.width - 32) / windowAspect)
                let winW = winH * windowAspect
                let aw = rotate ? image.size.height : image.size.width
                let ah = rotate ? image.size.width : image.size.height
                let k = max(winW / aw, winH / ah) * max(1, crop.zoom)
                let dispW = aw * k, dispH = ah * k
                let overflowX = max(0, (dispW - winW) / 2), overflowY = max(0, (dispH - winH) / 2)
                ZStack {
                    Color.black
                    Image(uiImage: image).resizable()
                        .frame(width: rotate ? dispH : dispW, height: rotate ? dispW : dispH)
                        .rotationEffect(rotate ? .degrees(90) : .zero)
                        .offset(x: crop.x * overflowX, y: crop.y * overflowY)
                }
                .frame(width: winW, height: winH)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .gesture(dragGesture(overflowX: overflowX, overflowY: overflowY))
                .simultaneousGesture(pinchGesture())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 380)

            VStack(spacing: 14) {
                if portrait {
                    Picker("方向", selection: Binding(get: { photo.sheetVertical }, set: { model.setSheetVertical(photoID, $0) })) {
                        Text("横向（转 90°，完整）").tag(false)
                        Text("竖向（摆正，裁切）").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                HStack(spacing: 10) {
                    Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { crop.zoom }, set: { setZoom($0) }), in: 1...4)
                    Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
                }
                Button("还原构图") { model.setSheetCrop(photoID, SheetCrop()) }
                    .disabled(crop.isDefault)
                Text("拖动照片移动位置，双指捏合或用滑块缩放。").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            Spacer(minLength: 0)
        }
        .padding(.top, 12)
    }

    private func dragGesture(overflowX: Double, overflowY: Double) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard let current = photo?.sheetCrop else { return }
                let start = dragStart ?? current
                dragStart = start
                var c = current
                if overflowX > 0.5 { c.x = min(1, max(-1, start.x + value.translation.width / overflowX)) }
                if overflowY > 0.5 { c.y = min(1, max(-1, start.y + value.translation.height / overflowY)) }
                model.setSheetCrop(photoID, c)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func pinchGesture() -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard let current = photo?.sheetCrop else { return }
                let start = zoomStart ?? current.zoom
                zoomStart = start
                setZoom(start * value.magnification)
            }
            .onEnded { _ in zoomStart = nil }
    }

    private func setZoom(_ zoom: Double) {
        guard var c = photo?.sheetCrop else { return }
        c.zoom = min(4, max(1, zoom))
        model.setSheetCrop(photoID, c)
    }
}

struct SettingsView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClearLibrary = false
    @State private var showModelImporter = false
    @State private var storageText = ""
    @State private var storageBytes: Int64 = 0
    @State private var isLoadingStorage = false
    @State private var storageRefreshNonce = 0

    private var totalTrackedPhotos: Int {
        model.photos.count + model.unreadablePhotoCount + model.recoverableMediaCount
    }

    private var canClearLibrary: Bool {
        !model.photos.isEmpty || model.unreadablePhotoCount > 0 || model.recoverableMediaCount > 0 || model.manifestLoadFailed || storageBytes > 0
    }

    private var storageTaskKey: String {
        "\(model.photos.count)-\(model.unreadablePhotoCount)-\(model.recoverableMediaCount)-\(model.manifestLoadFailed)-\(storageRefreshNonce)"
    }

    var body: some View {
        @Bindable var m = model
        NavigationStack {
            Form {
                Section {
                    LabeledContent("已保留照片", value: "\(model.photos.count) 张")
                    if model.unreadablePhotoCount > 0 {
                        LabeledContent("暂时无法读取") {
                            Text("\(model.unreadablePhotoCount) 张")
                                .foregroundStyle(.orange)
                        }
                        Button(model.isRetryingUnreadable ? "正在重新加载…" : "重新加载不可读照片") {
                            model.retryUnreadablePhotos()
                        }
                        .disabled(model.isRetryingUnreadable)
                    }
                    if model.manifestLoadFailed {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.recoverableMediaCount > 0 ? "图库记录缺失（已保护本地照片文件）" : "图库记录读取失败（已保护本地照片文件）")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.orange)
                            if let reason = model.manifestLoadError {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if model.recoverableMediaCount > 0 {
                            Button(model.isRebuildingLibrary ? "正在重建图库索引…" : "重建图库索引（恢复 \(model.recoverableMediaCount) 张）") {
                                model.rebuildLibraryFromDisk()
                            }
                            .disabled(model.isRebuildingLibrary)
                        }
                        Button("重试加载图库记录") {
                            model.retryManifestLoad()
                        }
                        .disabled(model.isRebuildingLibrary)
                    }
                    if let saveError = model.persistenceError {
                        Text(saveError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        Button("重试保存图库状态") {
                            model.retryPendingSessionSave()
                        }
                    }
                    if isLoadingStorage && storageText.isEmpty {
                        LabeledContent("本地占用") {
                            ProgressView().controlSize(.small)
                        }
                    } else if !storageText.isEmpty {
                        LabeledContent("本地占用", value: storageText)
                    }
                    if canClearLibrary {
                        Button("清空已导入图库", role: .destructive) {
                            confirmClearLibrary = true
                        }
                    }
                } header: { Text("已导入图库") } footer: {
                    Text("导入的照片与调色参数会自动保存在本地，下次打开应用无需重新导入。")
                }
                Section {
                    LabeledContent("相机 RAW", value: "LibRaw · 机身标定")
                    LabeledContent("ProRAW", value: "Core Image · 线性浮点")
                    Picker("Indigo DNG", selection: $m.indigoColorMode) {
                        ForEach(IndigoColorMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } header: { Text("RAW 处理管线") } footer: {
                    Text("线性直通仅应用增益图并保留完整高光宽容度，适合套用 CXO 胶片与精修；Adobe 原厂色彩保留 Indigo 内置色彩表与语义蒙版（SDR 直出观感）。手机 DNG 按支持版本由高到低自动回退解码；相机 RAW 需要对应机身标定。")
                }
                Section {
                    if model.modelSpecs.isEmpty {
                        Text(model.modelInventoryError ?? "未检测到模型清单")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.modelSpecs, id: \.id) { spec in
                            let source = model.modelSource(spec.id)
                            let sizeBytes = model.modelSizes[spec.id]
                            let isDownloadingThis = (model.downloadingModelID == spec.id)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.modelDisplayName(spec.id))
                                            .font(.subheadline)
                                        HStack(spacing: 6) {
                                            Text(
                                                spec.isDepthModel ? "光学深度"
                                                : spec.isFaceParsingModel ? "人脸分割"
                                                : spec.isSkinRetouchModel ? "人像祛痘"
                                                : spec.isSuperResModel ? "AI 超分"
                                                : "AI 降噪"
                                            )
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            if let sizeBytes, source == .external {
                                                Text("· \(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    Spacer()
                                    if isDownloadingThis {
                                        Button("取消") {
                                            model.cancelModelDownload()
                                        }
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.orange)
                                        .buttonStyle(.borderless)
                                    } else if source == .missing && spec.downloadURL != nil {
                                        Button {
                                            model.downloadModel(spec)
                                        } label: {
                                            Label("一键下载", systemImage: "arrow.down.circle.fill")
                                                .font(.footnote.weight(.semibold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(model.downloadingModelID != nil || model.isImportingModel)
                                    } else {
                                        Text(source.displayLabel)
                                            .font(.footnote.weight(.medium))
                                            .foregroundStyle(source.isInstalled ? Color.green : Color.secondary)
                                        if source == .external {
                                            Button(role: .destructive) {
                                                model.deleteExternalModel(spec)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.footnote)
                                                    .frame(width: 44, height: 44)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.borderless)
                                            .accessibilityLabel("删除外置模型 \(model.modelDisplayName(spec.id))")
                                        }
                                    }
                                }
                                if isDownloadingThis {
                                    VStack(alignment: .leading, spacing: 2) {
                                        ProgressView(value: model.modelDownloadProgress)
                                        Text(model.modelDownloadDetail.isEmpty ? "正在下载…" : model.modelDownloadDetail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .monospacedDigit()
                                    }
                                }
                            }
                        }
                    }

                    Button {
                        showModelImporter = true
                    } label: {
                        HStack(spacing: 8) {
                            if model.isImportingModel {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                            }
                            Text(model.isImportingModel ? "正在导入模型…" : "导入外置模型（.mlpackage / .zip）")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44)
                    }
                    .disabled(model.isImportingModel)
                } header: { Text("AI 模型") } footer: {
                    Text("优先检索「文件 → 我的 iPhone/iPad → CXO FilmPack → Models」中的外置模型，其次检索包内模型。仅标准相机 RAW 启用外挂 AI 降噪；光学虚化支持硬件视差、Depth Anything V2 深度模型与人像分割三路回退。")
                }
                Section("关于") {
                    #if canImport(CxoRaw)
                    Text("LLVM OpenMP 19.1.7 · Apache 2.0 with LLVM Exceptions。许可随应用提供。")
                        .font(.footnote)
                    Text("LibRaw 0.22.3 · CDDL 1.0。相机 RAW 解码组件，许可与版权声明随应用提供。")
                        .font(.footnote)
                    #endif
                    Text("本应用基于 Macchen666816 的 CXO FilmPack（非商用、源码可见授权），已获作者同意。iOS 版为移植与重写界面，保留原授权与修改说明。")
                        .font(.footnote)
                    Text("胶片边框与索引图的片基、齿孔和边字比例参照 film-index-generator（MIT 许可，Copyright (c) 2026 Judian99，ohsobrkn 的 fork），以 Core Graphics 重新实现。")
                        .font(.footnote)
                }
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
            .task(id: storageTaskKey) {
                isLoadingStorage = true
                let bytes = await model.libraryStorageBytesAsync()
                guard !Task.isCancelled else { return }
                storageBytes = bytes
                storageText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                isLoadingStorage = false
            }
            .confirmationDialog("清空已导入图库？", isPresented: $confirmClearLibrary, titleVisibility: .visible) {
                Button(totalTrackedPhotos > 0 ? "清空全部 \(totalTrackedPhotos) 张照片" : "清空本地图库缓存", role: .destructive) {
                    model.clearAllPhotos()
                    storageBytes = 0
                    storageText = ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)
                    storageRefreshNonce += 1
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会清除应用内缓存的副本和所有未导出的调色记录，不会删除原相册或文件里的原图。")
            }
            .fileImporter(
                isPresented: $showModelImporter,
                allowedContentTypes: modelImportContentTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    model.importModelFile(from: url)
                }
            }
        }
    }
}
