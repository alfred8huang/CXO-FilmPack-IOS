import SwiftUI
import CxoShared

private let workbenchCurveTitles = ["线性", "柔和对比", "强对比", "哑光"]
private let workbenchGrainFormatTitles = ["35mm", "中画幅", "大画幅", "手动"]
private let workbenchEdgePositionTitles = ["全部", "左", "上", "右", "下"]
private let warmGoldDot = Color(red: 0.87, green: 0.74, blue: 0.52)

enum PhoneModule: String, CaseIterable, Identifiable {
    case film = "胶片"
    case adjust = "影调"
    case portrait = "人像"
    case optics = "光学"
    case framing = "装裱"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .film: "film.stack"
        case .adjust: "slider.horizontal.3"
        case .portrait: "face.smiling"
        case .optics: "camera.aperture"
        case .framing: "photo.artframe"
        }
    }
}

enum FilmSubTab: String, CaseIterable, Identifiable {
    case film = "胶片"
    case grain = "颗粒"
    case edge = "边缘"

    var id: String { rawValue }
}

enum OpticsSubTab: String, CaseIterable, Identifiable {
    case bokeh = "光学虚化"
    case denoise = "AI 降噪"
    case superRes = "AI 超分"

    var id: String { rawValue }
}

enum AdjustSubTab: String, CaseIterable, Identifiable {
    case light = "光效"
    case color = "颜色"
    case curve = "曲线"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .light: "sun.max"
        case .color: "paintpalette"
        case .curve: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

/// Compact status pill between the canvas and the bottom workbench.
struct RenderStatusBar: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            if let photo = model.currentPhoto, case .decoding = photo.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(photo.source.isRaw ? "正在解码 RAW 原件…" : "正在解码照片…")
                    if model.canCancelCurrentDecode {
                        Button("取消") { model.cancelCurrentDecode() }.accessibilityLabel("取消解码")
                    }
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 8).glass()
            } else if let photo = model.currentPhoto, case .cancelled = photo.phase {
                Button("解码已取消 · 重试") { model.retryCurrentDecode() }
                    .font(.caption.weight(.medium)).padding(8).glass()
            } else {
                statusPill
            }
            if let batch = model.lastBatch {
                HStack(spacing: 8) {
                    Text(batch.text)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                    Button("撤销") { model.undoLastBatch() }
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glass()
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.smooth(duration: 0.2), value: model.renderStatus)
        .animation(.smooth(duration: 0.2), value: model.lastBatch != nil)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch model.renderStatus {
        case .idle:
            EmptyView()
        case .rendering:
            let label = model.renderStageLabel.isEmpty ? "正在渲染…" : model.renderStageLabel
            HStack(spacing: 7) {
                ProgressView().controlSize(.mini)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                if let fraction = model.renderStageFraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                        .frame(width: 54)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glass()
            .transition(.opacity)
        case .ready(let duration):
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
                Text(String(format: "已就绪 · %.1fs", duration))
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glass()
            .transition(.opacity)
        case .error(let text):
            Button { model.dismissRenderError() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(text)
                        .font(.caption2.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glass(in: Capsule(), interactive: true, tint: Color.orange.opacity(0.28))
            .transition(.opacity)
        }
    }
}

/// Docked dual-tier iPhone workbench replacing the half-screen editing sheets.
struct PhoneWorkbench: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.phoneSliderFocus) private var sliderFocus
    @Binding var activeModule: PhoneModule?
    @State private var filmTab: FilmSubTab = .film
    @State private var opticsTab: OpticsSubTab = .bokeh
    @State private var activeAdjustTab: AdjustSubTab? = .light
    @State private var portraitTab: PortraitSectionTab = .blemish
    @State private var filmGroupMode: FilmGroupMode = .brand
    @State private var filmFilter = "全部"
    @State private var confirmResetAll = false
    @State private var showDenoiseSigma = false
    @State private var showModelImporter = false
    @State private var showSRCompare = false

    private var isSliding: Bool { sliderFocus?.isActive == true }

    var body: some View {
        VStack(spacing: 8) {
            if let module = activeModule {
                modulePanel(for: module)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            mainModuleBar
                .hideWhileSliding(isSliding)
        }
        .animation(.smooth(duration: 0.22), value: activeModule)
        .animation(.smooth(duration: 0.2), value: activeAdjustTab)
        .onChange(of: activeModule) { _, newValue in
            sliderFocus?.activeID = nil
            model.isBokehFocusTapActive = (newValue == .optics && opticsTab == .bokeh)
            if newValue != .portrait { model.isBlemishSpotTapActive = false }
        }
        .onChange(of: filmTab) { _, _ in
            sliderFocus?.activeID = nil
        }
        .onChange(of: opticsTab) { _, newTab in
            sliderFocus?.activeID = nil
            model.isBokehFocusTapActive = (activeModule == .optics && newTab == .bokeh)
        }
        .onChange(of: activeAdjustTab) { _, _ in
            sliderFocus?.activeID = nil
        }
        .onChange(of: portraitTab) { _, newTab in
            sliderFocus?.activeID = nil
            if newTab != .blemish { model.isBlemishSpotTapActive = false }
        }
        .onAppear {
            model.isBokehFocusTapActive = (activeModule == .optics && opticsTab == .bokeh)
        }
        .onDisappear {
            sliderFocus?.activeID = nil
            model.isBokehFocusTapActive = false
            model.isBlemishSpotTapActive = false
        }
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
        .confirmationDialog("重置调色参数", isPresented: $confirmResetAll, titleVisibility: .visible) {
            Button("重置后处理（光效、颜色、曲线、人像、虚化、降噪、透视、边缘）", role: .destructive) {
                model.look.resetAdjustments()
                model.look.denoise.model = model.preferredDenoiseModelID
                model.message = "已重置后处理参数"
            }
            Button("重置全部参数（含胶片强度与颗粒）", role: .destructive) {
                var fresh = Look()
                fresh.denoise.model = model.preferredDenoiseModelID
                model.look = fresh
                model.message = "已重置全部参数"
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Bottom Fixed Module Bar (5 balanced modules: 胶片 · 影调 · 人像 · 光学 · 装裱)

    private var mainModuleBar: some View {
        GlassGroup(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(PhoneModule.allCases) { module in
                    let selected = activeModule == module
                    let modified = isModuleModified(module)
                    Button {
                        if activeModule == module {
                            activeModule = nil
                        } else {
                            activeModule = module
                            if module == .adjust && activeAdjustTab == nil {
                                activeAdjustTab = .light
                            }
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: module.icon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(module.rawValue)
                                .font(.caption2.weight(selected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .overlay(alignment: .topTrailing) {
                            if modified {
                                Circle()
                                    .fill(warmGoldDot)
                                    .frame(width: 5, height: 5)
                                    .padding(.top, 6)
                                    .padding(.trailing, 6)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(
                        in: Capsule(),
                        interactive: true,
                        tint: selected ? Color.accentColor : nil
                    )
                }
            }
        }
    }

    private func isModuleModified(_ module: PhoneModule) -> Bool {
        switch module {
        case .film:
            model.look.strength != 100 || model.look.hasGrainChanges || model.look.hasEdgeChanges
        case .adjust:
            model.look.hasLightChanges || model.look.hasColorChanges || model.look.hasCurveChanges
        case .portrait:
            model.look.hasPortraitChanges
        case .optics:
            model.look.hasBokehChanges || model.look.hasDenoiseChanges || model.look.hasSuperResChanges
        case .framing:
            model.look.hasWatermarkChanges
        }
    }

    private var collapseHandle: some View {
        Capsule()
            .fill(Color.white.opacity(0.24))
            .frame(width: 34, height: 4)
            .padding(.top, 2)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { activeModule = nil }
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { value in
                        if value.translation.height > 24 {
                            activeModule = nil
                        }
                    }
            )
            .hideWhileSliding(isSliding)
    }

    // MARK: - Inline Module Panels

    @ViewBuilder
    private func modulePanel(for module: PhoneModule) -> some View {
        switch module {
        case .film:
            filmInlinePanel
        case .adjust:
            adjustDualTierPanel
        case .portrait:
            portraitInlinePanel
        case .optics:
            opticsInlinePanel
        case .framing:
            CXOWatermarkPanel(isPadSidebar: false, onCollapse: { activeModule = nil })
        }
    }

    // MARK: Portrait Inline Panel (4-Section PixelCake-Grade Workbench)

    private var portraitCurrentGroupHasChanges: Bool {
        switch portraitTab {
        case .blemish: model.look.portrait.hasBlemishChanges
        case .skin: model.look.portrait.hasSkinChanges
        case .face: model.look.portrait.hasFaceChanges
        case .body: model.look.portrait.hasBodyChanges
        }
    }

    private func resetCurrentPortraitGroup() {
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

    private var portraitInlinePanel: some View {
        @Bindable var m = model
        let enablePortrait = {
            if !model.look.portrait.enabled { model.look.portrait.enabled = true }
        }
        return VStack(spacing: 8) {
            collapseHandle

            // Header: Master toggle + Long-press compare + Reset current group
            HStack(spacing: 8) {
                Toggle(isOn: $m.look.portrait.enabled) {
                    Text("人像精修").font(.subheadline.weight(.semibold))
                }
                .controlSize(.mini)
                .fixedSize()

                Spacer(minLength: 0)

                HStack(spacing: 4) {
                    Image(systemName: model.showOriginal ? "eye.fill" : "eye")
                        .font(.caption2)
                    Text("长按对比")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(model.showOriginal ? Color.black : Color.primary)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(
                    model.showOriginal ? Color.accentColor : Color.white.opacity(0.08),
                    in: Capsule()
                )
                .contentShape(Capsule())
                .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 50, perform: {}, onPressingChanged: {
                    model.showOriginal = $0
                })

                Button {
                    resetCurrentPortraitGroup()
                } label: {
                    Text("重置本组")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(portraitCurrentGroupHasChanges ? Color.primary : Color.secondary)
                .glass(in: Capsule(), interactive: true)
                .disabled(!portraitCurrentGroupHasChanges)
            }
            .hideWhileSliding(isSliding)

            // 4-Section 44pt Liquid Glass Segmented Pills: 祛瑕 / 磨皮肤色 / 面部 / 瘦身
            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(PortraitSectionTab.allCases) { tab in
                        let selected = (portraitTab == tab)
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { portraitTab = tab }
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
            .hideWhileSliding(isSliding)

            // Contextual detection notices
            if model.look.portrait.enabled && portraitTab != .body && model.currentPortraitFaceCount == 0 {
                HStack(spacing: 6) {
                    Image(systemName: "person.slash")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("未检测到人脸，面部修容已安全旁路")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .hideWhileSliding(isSliding)
            }

            if model.look.portrait.enabled && portraitTab == .body && model.currentPortraitBodyCount == 0 {
                HStack(spacing: 6) {
                    Image(systemName: "figure.stand")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("未检测到身体骨骼，身材瘦身已安全旁路")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .hideWhileSliding(isSliding)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    switch portraitTab {
                    case .blemish:
                        if model.isSkinRetouchModelAvailable {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                                Text("AI 祛痘已就绪")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .hideWhileSliding(isSliding)
                        }
                        CompactParamSlider(
                            title: "自动祛痘",
                            value: model.floatBinding(\.portrait.acne),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自动祛斑",
                            value: model.floatBinding(\.portrait.freckles),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "祛油光",
                            value: model.floatBinding(\.portrait.deShine),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "黑眼圈 / 泪沟",
                            value: model.floatBinding(\.portrait.darkCircles),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "法令纹",
                            value: model.floatBinding(\.portrait.smileLines),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "抬头 / 眼尾纹",
                            value: model.floatBinding(\.portrait.wrinkles),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )

                        // Compact 44pt Tap-to-Remove Blemish Pen bar
                        HStack(spacing: 6) {
                            Button {
                                model.isBlemishSpotTapActive.toggle()
                                if model.isBlemishSpotTapActive { enablePortrait() }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "wand.and.stars")
                                        .font(.caption2)
                                    Text(model.isBlemishSpotTapActive ? "点按祛痘中" : "点按祛痘笔")
                                        .font(.caption2.weight(.semibold))
                                    if !model.look.portrait.blemishSpots.isEmpty {
                                        Text("(\(model.look.portrait.blemishSpots.count))")
                                            .font(.caption2.monospacedDigit())
                                    }
                                }
                                .foregroundStyle(model.isBlemishSpotTapActive ? Color.black : Color.primary)
                                .padding(.horizontal, 10)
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
                                            .font(.caption2.weight(isSel ? .semibold : .regular))
                                            .foregroundStyle(isSel ? Color.black : Color.primary)
                                            .frame(minWidth: 34, minHeight: 44)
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
                        .padding(.top, 2)
                        .hideWhileSliding(isSliding)

                    case .skin:
                        // Neutral Gray vs Frequency Separation 44pt mode toggle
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
                        .padding(.bottom, 2)
                        .hideWhileSliding(isSliding)

                        CompactParamSlider(
                            title: "磨皮强度",
                            value: model.floatBinding(\.portrait.smooth),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "质感保留",
                            value: model.floatBinding(\.portrait.texture),
                            range: 0...1, step: 0.01, defaultValue: 0.65,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "肤色透亮",
                            value: model.floatBinding(\.portrait.skinTone),
                            range: -1...1, step: 0.02, defaultValue: 0,
                            format: { String(format: "%+d", Int(($0 * 100).rounded())) },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "统一色相",
                            value: model.floatBinding(\.portrait.skinEven),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "统一饱和度",
                            value: model.floatBinding(\.portrait.skinSatEven),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "柔化阴影",
                            value: model.floatBinding(\.portrait.skinShadowLift),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "肤色红润",
                            value: model.floatBinding(\.portrait.skinRosy),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )

                    case .face:
                        CompactParamSlider(
                            title: "自动瘦脸",
                            value: model.floatBinding(\.portrait.faceSlim),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "V 脸微收",
                            value: model.floatBinding(\.portrait.vFace),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "颧骨微收",
                            value: model.floatBinding(\.portrait.cheekboneSlim),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自然大眼",
                            value: model.floatBinding(\.portrait.eyeEnlarge),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "亮眼 / 眼神光",
                            value: model.floatBinding(\.portrait.eyeBrighten),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自然洁牙",
                            value: model.floatBinding(\.portrait.teethWhiten),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自然唇色",
                            value: model.floatBinding(\.portrait.lipTint),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )

                    case .body:
                        CompactParamSlider(
                            title: "一键整体瘦身",
                            value: model.floatBinding(\.portrait.bodySlim),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自动瘦腰",
                            value: model.floatBinding(\.portrait.waistSlim),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "长腿 / 增高",
                            value: model.floatBinding(\.portrait.legLengthen),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "自然小头",
                            value: model.floatBinding(\.portrait.headShrink),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                        CompactParamSlider(
                            title: "瘦臂瘦腿",
                            value: model.floatBinding(\.portrait.limbSlim),
                            range: 0...1, step: 0.01, defaultValue: 0,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enablePortrait
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 188)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            Color.clear
                .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .opacity(isSliding ? 0 : 1)
                .animation(.easeOut(duration: 0.16), value: isSliding)
        }
    }

    // MARK: Optics Inline Panel (Optical Bokeh | AI Denoise | AI SuperRes)

    private func isOpticsTabModified(_ tab: OpticsSubTab) -> Bool {
        switch tab {
        case .bokeh: model.look.hasBokehChanges
        case .denoise: model.look.hasDenoiseChanges
        case .superRes: model.look.hasSuperResChanges
        }
    }

    private var opticsInlinePanel: some View {
        VStack(spacing: 8) {
            collapseHandle

            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(OpticsSubTab.allCases) { tab in
                        let selected = (opticsTab == tab)
                        let modified = isOpticsTabModified(tab)
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { opticsTab = tab }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.black : Color.primary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .overlay(alignment: .topTrailing) {
                                    if modified {
                                        Circle()
                                            .fill(selected ? Color.black.opacity(0.6) : warmGoldDot)
                                            .frame(width: 5, height: 5)
                                            .padding(.top, 6)
                                            .padding(.trailing, 8)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                    }
                }
            }
            .hideWhileSliding(isSliding)

            switch opticsTab {
            case .bokeh:
                bokehInlineContent
            case .denoise:
                denoiseInlineContent
            case .superRes:
                superResInlineContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            Color.clear
                .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .opacity(isSliding ? 0 : 1)
                .animation(.easeOut(duration: 0.16), value: isSliding)
        }
    }

    // MARK: Optical Lens Bokeh Content

    private var bokehInlineContent: some View {
        @Bindable var m = model
        let enableBokeh = {
            if !model.look.bokeh.enabled { model.look.bokeh.enabled = true }
        }
        return VStack(spacing: 8) {

            HStack(spacing: 8) {
                Toggle(isOn: $m.look.bokeh.enabled) {
                    Text("光学虚化").font(.subheadline.weight(.semibold))
                }
                .controlSize(.mini)
                .fixedSize()

                if let source = model.currentDepthSource {
                    Text(source.displayLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(source == .personSegmentation ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                HStack(spacing: 4) {
                    Image(systemName: model.showOriginal ? "eye.fill" : "eye")
                        .font(.caption2)
                    Text("长按对比")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(model.showOriginal ? Color.black : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    model.showOriginal ? Color.accentColor : Color.white.opacity(0.08),
                    in: Capsule()
                )
                .contentShape(Capsule())
                .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 50, perform: {}, onPressingChanged: {
                    model.showOriginal = $0
                })

                resetGroupCapsule(disabled: !model.look.hasBokehChanges) {
                    model.look.resetBokeh()
                }
            }
            .hideWhileSliding(isSliding)

            // Lens profile selector strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(LensBokehProfile.allCases) { profile in
                        let selected = model.look.bokeh.lensProfile == profile
                        Button {
                            var next = model.look.bokeh
                            next.applyProfileDefaults(profile)
                            next.enabled = true
                            model.look.bokeh = next
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text(profile.shortTitle)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.black : Color.primary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(
                                    selected ? Color.accentColor : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .hideWhileSliding(isSliding)

            if !model.isDepthModelAvailable && model.currentDepthSource != .hardwareDisparity {
                Group {
                    if let depthSpec = model.depthModelSpec, model.downloadingModelID == depthSpec.id {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: model.modelDownloadProgress)
                            HStack {
                                Text(model.modelDownloadDetail.isEmpty ? "正在下载深度模型…" : model.modelDownloadDetail)
                                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                                Spacer()
                                Button("取消") { model.cancelModelDownload() }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        HStack(spacing: 6) {
                            Text("人像分割兜底 · 下载深度模型解锁完整景深")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                            if let depthSpec = model.depthModelSpec, depthSpec.downloadURL != nil {
                                Button {
                                    model.downloadModel(depthSpec)
                                } label: {
                                    Text("一键下载")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.black)
                                        .padding(.horizontal, 10)
                                        .frame(minHeight: 32)
                                        .background(Color.accentColor, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(model.downloadingModelID != nil || model.isImportingModel)
                            }
                            Button {
                                showModelImporter = true
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 32, height: 32)
                                    .background(Color.accentColor.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isImportingModel || model.downloadingModelID != nil)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .hideWhileSliding(isSliding)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    CompactParamSlider(
                        title: "模拟光圈",
                        value: model.floatBinding(\.bokeh.aperture),
                        range: 0.95...8.0, step: 0.05, defaultValue: 1.4,
                        format: { String(format: "f/%.2g", $0) },
                        onModify: enableBokeh
                    )
                    CompactParamSlider(
                        title: "焦平面景深",
                        value: model.floatBinding(\.bokeh.dofWidth),
                        range: 0.02...0.45, step: 0.01, defaultValue: 0.14,
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        onModify: enableBokeh
                    )
                    CompactParamSlider(
                        title: "口径蚀（猫眼）",
                        value: model.floatBinding(\.bokeh.catEye),
                        range: 0...1, step: 0.01, defaultValue: Double(model.look.bokeh.lensProfile.defaultCatEye),
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        onModify: enableBokeh
                    )
                    CompactParamSlider(
                        title: "旋焦",
                        value: model.floatBinding(\.bokeh.swirl),
                        range: 0...1, step: 0.01, defaultValue: Double(model.look.bokeh.lensProfile.defaultSwirl),
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        onModify: enableBokeh
                    )
                    CompactParamSlider(
                        title: "高光光斑保护",
                        value: model.floatBinding(\.bokeh.highlightBoost),
                        range: 0...1, step: 0.01, defaultValue: Double(model.look.bokeh.lensProfile.defaultHighlightBoost),
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        onModify: enableBokeh
                    )
                    CompactParamSlider(
                        title: "轴向色散 LoCA",
                        value: model.floatBinding(\.bokeh.chromatic),
                        range: 0...1, step: 0.01, defaultValue: Double(model.look.bokeh.lensProfile.defaultChromatic),
                        format: { "\(Int(($0 * 100).rounded()))%" },
                        onModify: enableBokeh
                    )
                    Text("单指轻点主画布可随时重设对焦点")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .hideWhileSliding(isSliding)
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 158)
        }
    }

    // MARK: Denoise Content (Lightweight tab on main canvas for 100-200% pinch-zoom inspection)

    private func shortDenoiseModelName(_ id: String) -> String {
        switch id {
        case "drunet_rgb_512": "DRUNet"
        case "nafnet_rgb_512": "NAFNet"
        default: id
        }
    }

    private var denoiseInlineContent: some View {
        let route = model.currentRawRoute
        let canEnable = route == .cameraRaw && model.hasAnyDenoiseModel

        return VStack(spacing: 8) {

            if route == .raw9Linear {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("RAW 9 已端侧降噪 · 外挂 AI 降噪已旁路")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if route != .cameraRaw {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("仅 LibRaw 单帧相机 RAW 支持外挂 AI 降噪")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !model.hasAnyDenoiseModel {
                VStack(alignment: .leading, spacing: 8) {
                    Label("未检测到本地降噪模型权重", systemImage: "cube.transparent")
                        .font(.caption.weight(.medium))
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
                            Text(model.isImportingModel ? "正在导入模型…" : "或从本地文件导入（.mlpackage / .zip）")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isImportingModel || model.downloadingModelID != nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                let enableDenoise = {
                    if !model.isDenoiseModelAvailable(model.look.denoise.model) {
                        model.look.denoise.model = model.preferredDenoiseModelID
                    }
                    if !model.look.denoise.enabled { model.look.denoise.enabled = true }
                }

                // Top single row: Master switch + Model capsule + Long-press compare
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { canEnable && model.look.denoise.enabled },
                        set: { newValue in
                            guard canEnable else { return }
                            if newValue && !model.isDenoiseModelAvailable(model.look.denoise.model) {
                                model.look.denoise.model = model.preferredDenoiseModelID
                            }
                            model.look.denoise.enabled = newValue
                        }
                    )) {
                        Text("AI 降噪").font(.subheadline.weight(.semibold))
                    }
                    .controlSize(.mini)
                    .fixedSize()

                    Menu {
                        ForEach(model.denoiseModelSpecs, id: \.id) { spec in
                            let available = model.isDenoiseModelAvailable(spec.id)
                            Button {
                                model.look.denoise.model = spec.id
                                enableDenoise()
                            } label: {
                                let name = shortDenoiseModelName(spec.id)
                                if model.look.denoise.model == spec.id {
                                    Label(available ? name : "\(name)（未安装）", systemImage: "checkmark")
                                } else {
                                    Text(available ? name : "\(name)（未安装）")
                                }
                            }
                            .disabled(!available)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(shortDenoiseModelName(model.look.denoise.model))
                                .font(.caption2.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: Capsule())
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 4) {
                        Image(systemName: model.showOriginal ? "eye.fill" : "eye")
                            .font(.caption2)
                        Text("长按对比")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(model.showOriginal ? Color.black : Color.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        model.showOriginal ? Color.accentColor : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                    .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 50, perform: {}, onPressingChanged: {
                        model.showOriginal = $0
                    })
                }
                .hideWhileSliding(isSliding)

                if model.look.denoise.enabled {
                    VStack(spacing: 6) {
                        CompactParamSlider(
                            title: "色度降噪",
                            value: model.floatBinding(\.denoise.chroma_strength),
                            range: 0...1,
                            step: 0.01,
                            defaultValue: 0.85,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enableDenoise
                        )
                        CompactParamSlider(
                            title: "亮度降噪",
                            value: model.floatBinding(\.denoise.luma_strength),
                            range: 0...1,
                            step: 0.01,
                            defaultValue: 0.35,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            onModify: enableDenoise
                        )

                        if model.look.denoise.model == "drunet_rgb_512" {
                            DisclosureGroup(isExpanded: $showDenoiseSigma) {
                                VStack(spacing: 6) {
                                    Toggle("Auto ISO 噪点估计", isOn: Binding(
                                        get: { model.look.denoise.sigma == nil },
                                        set: { auto in
                                            model.look.denoise.sigma = auto ? nil : 0.02
                                            enableDenoise()
                                        }
                                    ))
                                    .font(.caption)
                                    .controlSize(.mini)
                                    .hideWhileSliding(isSliding)

                                    if model.look.denoise.sigma != nil {
                                        CompactParamSlider(
                                            title: "Sigma",
                                            value: Binding(
                                                get: { Double(model.look.denoise.sigma ?? 0.02) },
                                                set: { model.look.denoise.sigma = Float($0) }
                                            ),
                                            range: 0.005...0.5,
                                            step: 0.005,
                                            defaultValue: 0.02,
                                            format: { String(format: "%.3f", $0) },
                                            onModify: enableDenoise
                                        )
                                    }
                                }
                                .padding(.top, 4)
                            } label: {
                                HStack {
                                    Text("Sigma / Auto ISO")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(model.look.denoise.sigma.map { String(format: "%.3f", $0) } ?? "Auto")
                                        .font(.caption2)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .hideWhileSliding(isSliding)
                            }
                            .tint(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: AI SuperRes Content (Export-Only, 50MP Cap)

    private var superResInlineContent: some View {
        let installed = model.isSuperResModelAvailable
        let requestedScale: SuperResScale = model.look.superRes.scale == .off ? .x2 : model.look.superRes.scale
        let plan: SuperResPlan? = model.currentPhoto.map { photo in
            let eff = model.estimatedPostCropSize(for: photo)
            return SuperRes.plan(width: eff.width, height: eff.height, requestedScale: requestedScale)
        }
        let bypassed = plan?.bypassedBecauseAlreadyHighRes ?? false

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("AI 超分").font(.subheadline.weight(.semibold))

                Text(installed ? model.activeSuperResModelName : "导出时执行")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.07), in: Capsule())

                Spacer(minLength: 0)

                resetGroupCapsule(disabled: !model.look.hasSuperResChanges) {
                    model.look.resetSuperRes()
                }
            }
            .hideWhileSliding(isSliding)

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
            .hideWhileSliding(isSliding)

            if !installed {
                VStack(alignment: .leading, spacing: 8) {
                    Label("未检测到本地超分模型（优先 PurePhoto_SPAN_x4.mlpackage）", systemImage: "cube.transparent")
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
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .hideWhileSliding(isSliding)
            } else {
                if let plan {
                    Group {
                        if bypassed {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.seal")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text("原图已达 5000 万像素以上，AI 超分已旁路")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("预计输出")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 0)
                                    Text(SuperRes.formattedSummary(width: plan.inputWidth, height: plan.inputHeight, requestedScale: requestedScale))
                                        .font(.caption2.weight(.semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(model.look.superRes.enabled ? Color.accentColor : Color.primary)
                                }
                                Text("16-bit Display P3 亮度细节迁移 · 上限 5000 万像素 · 颗粒原生合成")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                    .hideWhileSliding(isSliding)
                }

                if model.look.superRes.enabled && !bypassed {
                    CompactParamSlider(
                        title: "AI 细节融合",
                        value: model.floatBinding(\.superRes.detail),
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
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.currentPhoto == nil)
                .hideWhileSliding(isSliding)
            }
        }
    }

    // MARK: Film Inline Panel (Film | Grain | Edge)

    private func isFilmTabModified(_ tab: FilmSubTab) -> Bool {
        switch tab {
        case .film: model.look.strength != 100
        case .grain: model.look.hasGrainChanges
        case .edge: model.look.hasEdgeChanges
        }
    }

    private var filmFilterOptions: [String] {
        let base = ["全部", "收藏"]
        switch filmGroupMode {
        case .brand: return base + (model.runtime?.brands ?? [])
        case .category: return base + (model.runtime?.categories ?? [])
        }
    }

    private var filteredFilms: [FilmEntry] {
        guard let runtime = model.runtime else { return [] }
        return runtime.films.filter { film in
            switch filmFilter {
            case "全部": return true
            case "收藏": return model.favorites.contains(film.id)
            default:
                let key = (filmGroupMode == .brand) ? film.brand : film.category
                return key == filmFilter
            }
        }
    }

    private var filmInlinePanel: some View {
        let selectedFilm = model.selectedFilm
        let isFavorite = selectedFilm.map { model.favorites.contains($0.id) } ?? false
        let filmLabel = selectedFilm?.name ?? "选择胶片"
        let hideBrandInCard = (filmGroupMode == .brand && filmFilter != "全部" && filmFilter != "收藏")

        return VStack(spacing: 8) {
            collapseHandle

            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(FilmSubTab.allCases) { tab in
                        let selected = (filmTab == tab)
                        let modified = isFilmTabModified(tab)
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { filmTab = tab }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.black : Color.primary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .overlay(alignment: .topTrailing) {
                                    if modified {
                                        Circle()
                                            .fill(selected ? Color.black.opacity(0.6) : warmGoldDot)
                                            .frame(width: 5, height: 5)
                                            .padding(.top, 6)
                                            .padding(.trailing, 8)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                    }
                }
            }
            .hideWhileSliding(isSliding)

            switch filmTab {
            case .film:
                HStack(spacing: 8) {
                Button { model.sheet = .library } label: {
                    HStack(spacing: 6) {
                        Text(filmLabel)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        if let cat = selectedFilm?.category, !cat.isEmpty {
                            Text(cat)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(Color.white.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Menu {
                    Picker("分组方式", selection: $filmGroupMode) {
                        ForEach(FilmGroupMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(filmGroupMode == .brand ? "品牌" : "类型")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(Color.white.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                }

                if let film = selectedFilm {
                    Button {
                        model.toggleFavorite(film)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: isFavorite ? "star.fill" : "star")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isFavorite ? Color.accentColor : Color.primary)
                            .frame(width: 40, height: 40)
                            .background(Color.white.opacity(0.1), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .onChange(of: filmGroupMode) { _, _ in
                filmFilter = "全部"
            }
            .hideWhileSliding(isSliding)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(filmFilterOptions, id: \.self) { option in
                        let active = filmFilter == option
                        Button { filmFilter = option } label: {
                            Group {
                                if filmGroupMode == .brand || option == "收藏" {
                                    FilmBrandBadge(brand: option, style: .pill, isActive: active)
                                } else {
                                    Text(option)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(active ? Color.black : Color.primary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .frame(minWidth: 54, minHeight: 44)
                            .background(active ? Color.accentColor : Color.white.opacity(0.09), in: Capsule())
                            .overlay(
                                Capsule().stroke(active ? Color.clear : Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
            .hideWhileSliding(isSliding)

            Group {
                if filteredFilms.isEmpty {
                    Text(filmFilter == "收藏" ? "点右上角星标或长按卡片可收藏胶片" : "暂无胶片")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(height: 108)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 8) {
                                ForEach(filteredFilms) { film in
                                    FilmCard(film: film, showBrand: !hideBrandInCard)
                                        .frame(width: 92)
                                        .id(film.id)
                                }
                            }
                            .padding(.horizontal, 2)
                        }
                        .frame(height: hideBrandInCard ? 100 : 112)
                        .onAppear {
                            if let id = model.selectedFilm?.id { proxy.scrollTo(id, anchor: .center) }
                        }
                        .onChange(of: model.selectedFilm) { _, film in
                            if let film { withAnimation { proxy.scrollTo(film.id, anchor: .center) } }
                        }
                    }
                }
            }
            .hideWhileSliding(isSliding)

            CompactParamSlider(
                title: "强度",
                value: model.intBinding(\.strength),
                range: 0...200,
                defaultValue: 100,
                format: { "\(Int($0.rounded()))%" }
            )
            case .grain:
                grainInlineContent
            case .edge:
                edgeInlineContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background {
            Color.clear
                .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .opacity(isSliding ? 0 : 1)
                .animation(.easeOut(duration: 0.16), value: isSliding)
        }
    }

    // MARK: Grain Inline Content

    private var grainInlineContent: some View {
        @Bindable var m = model
        let runtime = model.runtime
        let available = runtime?.grainAvailable ?? false
        let follows = runtime?.grainIdentifiers.contains(model.selectedFilm?.token ?? "") ?? false

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("颗粒").font(.subheadline.weight(.semibold))
                Toggle("", isOn: $m.look.grainOn)
                    .labelsHidden()
                    .controlSize(.mini)
                    .disabled(!available)
                Spacer(minLength: 0)
                resetGroupCapsule(disabled: !model.look.hasGrainChanges) {
                    model.look.resetGrain()
                }
            }
            .hideWhileSliding(isSliding)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 8) {
                    if !available {
                        Text("内置颗粒包未找到")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .hideWhileSliding(isSliding)
                    } else {
                        HStack {
                            Text("颗粒样式").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Spacer()
                            Picker("颗粒样式", selection: Binding(
                                get: { model.look.grainID },
                                set: {
                                    model.look.grainID = $0
                                    if !model.look.grainOn { model.look.grainOn = true }
                                }
                            )) {
                                if follows { Text("跟随胶片").tag("") }
                                ForEach(runtime?.grainIdentifiers ?? [], id: \.self) { Text($0).tag($0) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        .hideWhileSliding(isSliding)

                        Picker("画幅", selection: Binding(
                            get: { model.look.grainFormat },
                            set: {
                                model.look.grainFormat = $0
                                if !model.look.grainOn { model.look.grainOn = true }
                            }
                        )) {
                            ForEach(0..<workbenchGrainFormatTitles.count, id: \.self) {
                                Text(workbenchGrainFormatTitles[$0]).tag($0)
                            }
                        }
                        .pickerStyle(.segmented)
                        .hideWhileSliding(isSliding)

                        CompactParamSlider(
                            title: "强度",
                            value: model.intBinding(\.grainIntensity),
                            range: 0...200,
                            defaultValue: 100,
                            onModify: { if !model.look.grainOn { model.look.grainOn = true } }
                        )

                        if model.look.grainFormat == 3 {
                            CompactParamSlider(
                                title: "颗粒大小",
                                value: model.floatBinding(\.grainSize),
                                range: 0.5...5,
                                step: 0.1,
                                defaultValue: 1,
                                format: { String(format: "%.1f", $0) },
                                onModify: { if !model.look.grainOn { model.look.grainOn = true } }
                            )
                        }

                        HStack {
                            Text("随机种子").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(model.look.grainSeed)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            Button {
                                model.look.grainSeed = Int64.random(in: 0...999_999)
                                if !model.look.grainOn { model.look.grainOn = true }
                            } label: {
                                Image(systemName: "dice").font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .hideWhileSliding(isSliding)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 162)
        }
    }

    // MARK: Edge Inline Content

    private var edgeInlineContent: some View {
        @Bindable var m = model
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("边缘与漏光").font(.subheadline.weight(.semibold))
                Toggle("", isOn: $m.look.edgeOn)
                    .labelsHidden()
                    .controlSize(.mini)
                Spacer(minLength: 0)
                resetGroupCapsule(disabled: !model.look.hasEdgeChanges) {
                    model.look.resetEdge()
                }
            }
            .hideWhileSliding(isSliding)

            ScrollView(.vertical, showsIndicators: false) {
                edgeControlsBody
                    .padding(.vertical, 2)
            }
            .frame(maxHeight: 162)
        }
    }


    // MARK: Dual-Tier Adjust Panel (Tone: Light | Color | Curve + Reset)

    private var adjustDualTierPanel: some View {
        VStack(spacing: 8) {
            if let tab = activeAdjustTab {
                adjustUpperTier(for: tab)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            adjustSubBar
                .hideWhileSliding(isSliding)
        }
    }

    private func adjustUpperTier(for tab: AdjustSubTab) -> some View {
        @Bindable var m = model
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(tab.rawValue)
                    .font(.subheadline.weight(.semibold))
                switch tab {
                case .light:
                    Toggle("", isOn: $m.look.lightOn)
                        .labelsHidden()
                        .controlSize(.mini)
                case .color:
                    Toggle("", isOn: $m.look.colorOn)
                        .labelsHidden()
                        .controlSize(.mini)
                case .curve:
                    EmptyView()
                }
                Spacer(minLength: 0)
                let canReset = (tab == .curve) ? (model.look.curve != 0) : hasChanges(for: tab)
                resetGroupCapsule(disabled: !canReset) {
                    resetGroup(tab)
                }
            }
            .hideWhileSliding(isSliding)

            if tab == .curve {
                curveCapsules
                    .padding(.vertical, 4)
                    .hideWhileSliding(isSliding)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        switch tab {
                        case .light: lightSliders
                        case .color: colorSliders
                        case .curve: EmptyView()
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 166)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxHeight: 210)
        .background {
            Color.clear
                .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .opacity(isSliding ? 0 : 1)
                .animation(.easeOut(duration: 0.16), value: isSliding)
        }
    }

    private var adjustSubBar: some View {
        GlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(AdjustSubTab.allCases) { tab in
                    let selected = activeAdjustTab == tab
                    let modified = hasChanges(for: tab)
                    Button {
                        if activeAdjustTab == tab {
                            activeAdjustTab = nil
                        } else {
                            activeAdjustTab = tab
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.caption2.weight(selected ? .semibold : .regular))
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .overlay(alignment: .topTrailing) {
                            if modified {
                                Circle()
                                    .fill(warmGoldDot)
                                    .frame(width: 5, height: 5)
                                    .padding(.top, 5)
                                    .padding(.trailing, 6)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .glass(
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                        interactive: true,
                        tint: selected ? Color.accentColor : nil
                    )
                }

                // 5th slot: Reset
                Button { confirmResetAll = true } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .semibold))
                        Text("重置")
                            .font(.caption2)
                    }
                    .foregroundStyle(model.look.hasAnyAdjustChanges ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .glass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: true)
            }
        }
    }

    // MARK: Slider Groups

    @ViewBuilder
    private var lightSliders: some View {
        let enableLight = { if !model.look.lightOn { model.look.lightOn = true } }
        CompactParamSlider(
            title: "曝光",
            value: model.floatBinding(\.exposure),
            range: -3...3,
            step: 0.05,
            format: { String(format: "%+.2f EV", $0) },
            onModify: enableLight
        )
        CompactParamSlider(title: "亮度", value: model.intBinding(\.brightness), range: -100...100, onModify: enableLight)
        CompactParamSlider(title: "对比度", value: model.intBinding(\.contrast), range: -100...100, onModify: enableLight)
        CompactParamSlider(title: "高光", value: model.intBinding(\.highlights), range: -100...100, onModify: enableLight)
        CompactParamSlider(title: "阴影", value: model.intBinding(\.shadows), range: -100...100, onModify: enableLight)
        CompactParamSlider(title: "白色", value: model.intBinding(\.whites), range: -100...100, onModify: enableLight)
        CompactParamSlider(title: "黑色", value: model.intBinding(\.blacks), range: -100...100, onModify: enableLight)
    }

    @ViewBuilder
    private var colorSliders: some View {
        let enableColor = { if !model.look.colorOn { model.look.colorOn = true } }
        CompactParamSlider(title: "色温", value: model.intBinding(\.temperature), range: -100...100, onModify: enableColor)
        CompactParamSlider(title: "色调", value: model.intBinding(\.tint), range: -100...100, onModify: enableColor)
        CompactParamSlider(title: "色相", value: model.intBinding(\.hue), range: -180...180, onModify: enableColor)
        CompactParamSlider(title: "饱和度", value: model.intBinding(\.saturation), range: -100...100, onModify: enableColor)
        CompactParamSlider(title: "自然饱和度", value: model.intBinding(\.vibrance), range: -100...100, onModify: enableColor)
    }

    private var curveCapsules: some View {
        let lightOn = model.look.lightOn
        return VStack(spacing: 8) {
            if !lightOn {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("光效总开关已关闭，选择曲线将自动开启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Button("开启") {
                        model.look.lightOn = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack(spacing: 8) {
                ForEach(0..<workbenchCurveTitles.count, id: \.self) { index in
                    let selected = model.look.curve == index
                    let fill = selected
                        ? (lightOn ? Color.accentColor : Color.accentColor.opacity(0.35))
                        : Color.white.opacity(0.1)
                    Button {
                        model.look.curve = index
                        if index != 0 && !model.look.lightOn {
                            model.look.lightOn = true
                        }
                    } label: {
                        Text(workbenchCurveTitles[index])
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.black : Color.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(fill, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .opacity(lightOn ? 1 : 0.55)
        }
    }

    @ViewBuilder
    private var edgeControlsBody: some View {
        let choices = model.runtime?.edgeDefects ?? []
        let current = choices.first { $0.id == model.look.edgeID }
        VStack(spacing: 8) {
            HStack {
                Text("效果").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Picker("效果", selection: Binding(
                    get: { model.look.edgeID },
                    set: {
                        model.look.edgeID = $0
                        if !$0.isEmpty && !model.look.edgeOn { model.look.edgeOn = true }
                    }
                )) {
                    Text("无").tag("")
                    ForEach(choices, id: \.id) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
            .hideWhileSliding(isSliding)

            if current != nil {
                CompactParamSlider(
                    title: "强度",
                    value: model.intBinding(\.edgeIntensity),
                    range: 0...100,
                    defaultValue: 50,
                    onModify: { if !model.look.edgeOn { model.look.edgeOn = true } }
                )

                if current?.isNotEdge == false {
                    Picker("位置", selection: Binding(
                        get: { model.look.edgePosition },
                        set: {
                            model.look.edgePosition = $0
                            if !model.look.edgeOn { model.look.edgeOn = true }
                        }
                    )) {
                        ForEach(0..<workbenchEdgePositionTitles.count, id: \.self) {
                            Text(workbenchEdgePositionTitles[$0]).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                    .hideWhileSliding(isSliding)
                }

                HStack {
                    Text("随机种子").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(model.look.edgeSeed)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Button {
                        model.look.edgeSeed = Int64.random(in: 0...999_999)
                        if !model.look.edgeOn { model.look.edgeOn = true }
                    } label: {
                        Image(systemName: "dice").font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .hideWhileSliding(isSliding)
            }
        }
    }

    // MARK: Helpers

    private func resetGroupCapsule(disabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Text("重置本组")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(disabled ? Color.secondary : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.45 : 1)
        .disabled(disabled)
    }

    private func hasChanges(for tab: AdjustSubTab) -> Bool {
        switch tab {
        case .light: model.look.hasLightChanges
        case .color: model.look.hasColorChanges
        case .curve: model.look.hasCurveChanges
        }
    }

    private func resetGroup(_ tab: AdjustSubTab) {
        switch tab {
        case .light: model.look.resetLightSliders()
        case .color: model.look.resetColorGroup()
        case .curve: model.look.resetCurve()
        }
    }
}
