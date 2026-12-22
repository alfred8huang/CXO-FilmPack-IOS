import SwiftUI
import PhotosUI

// MARK: - 独立「装裱」工作台（样式 · 画布 · 相框 · 文字 + 高级排版 Sheet）

struct CXOWatermarkPanel: View {
    @Environment(EditorModel.self) private var model
    @ObservedObject private var presetStore = WatermarkPresetStore.shared

    var isPadSidebar: Bool = false
    var onCollapse: (() -> Void)? = nil

    private enum SubTab: Int, CaseIterable, Identifiable {
        case style = 0
        case canvas = 1
        case frame = 2
        case text = 3

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .style: return "样式"
            case .canvas: return "画布"
            case .frame: return "相框"
            case .text: return "文字"
            }
        }
        var icon: String {
            switch self {
            case .style: return "sparkles.rectangle.stack"
            case .canvas: return "aspectratio"
            case .frame: return "photo.artframe"
            case .text: return "textformat"
            }
        }
    }

    private enum DialAxis: String, CaseIterable, Identifiable {
        case padding = "留白"
        case offsetX = "水平"
        case offsetY = "垂直"
        var id: String { rawValue }
    }

    private enum OverlayAxis: String, CaseIterable, Identifiable {
        case textScale = "字号"
        case tracking = "字距"
        var id: String { rawValue }
    }

    private enum SeriesFilter: Equatable, Hashable {
        case group(WatermarkGroup)
        case mine
    }

    private enum ModelPreset: String, CaseIterable, Identifiable {
        case exif = "EXIF 原生机型"
        case xiaomi15Ultra = "Xiaomi 15 Ultra"
        case leicaM11 = "Leica M11"
        case leicaQ3 = "Leica Q3"
        case hasselbladX2D = "HASSELBLAD X2D 100C"
        case ricohGRIIIx = "RICOH GR IIIx"
        case fujiGFX100II = "FUJIFILM GFX100 II"
        var id: String { rawValue }
        var overrideValue: String { self == .exif ? "" : rawValue }
    }

    private static let ratioOrder: [FrameRatio] = [
        .original, .r11, .r45, .r1114, .a4, .r34, .r23, .r54, .r43, .r32, .r169, .r916
    ]

    @State private var activeTab: SubTab = .style
    @State private var dialAxis: DialAxis = .padding
    @State private var overlayAxis: OverlayAxis = .textScale
    @State private var activeSeries: SeriesFilter = .group(.leica)
    @State private var confirmingBatchSync = false
    @State private var showFineTuneSheet = false
    @State private var savePresetAlert = false
    @State private var presetName = ""
    @State private var renameTarget: WatermarkPreset?
    @State private var customModelAlert = false
    @State private var customModelDraft = ""
    @State private var logoPick: PhotosPickerItem?
    @State private var userLogos = LogoLibrary.userIDs()

    private var renameAlertPresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    var body: some View {
        let wm = model.look.watermark
        Group {
            if isPadSidebar {
                padBody(wm)
            } else {
                phoneBody(wm)
            }
        }
        .onAppear {
            model.refreshWatermarkStyleThumbs(force: false)
            syncSeriesFromCurrent()
        }
        .onChange(of: model.currentID) { _, _ in
            model.refreshWatermarkStyleThumbs(force: true)
            confirmingBatchSync = false
            syncSeriesFromCurrent()
        }
        .onChange(of: model.selectedFilm?.id) { _, _ in
            model.refreshWatermarkStyleThumbs(force: true)
        }
        .onChange(of: model.look.watermark) { _, newValue in
            if let s = newValue?.style {
                activeSeries = .group(s.group)
            }
            model.refreshWatermarkStyleThumbs(force: false)
        }
        .onChange(of: logoPick) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let id = LogoLibrary.importImage(data) {
                    userLogos = LogoLibrary.userIDs()
                    ensureWatermark(defaultStyle: .phoneBar) { $0.content.logoID = id }
                }
                logoPick = nil
            }
        }
        .sheet(isPresented: $showFineTuneSheet) {
            CXOWatermarkFineTuneSheet()
                .environment(model)
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationDragIndicator(.visible)
                .glassSheetBackground()
        }
        .alert("存为我的边框", isPresented: $savePresetAlert) {
            TextField("边框名称", text: $presetName)
            Button("保存") {
                if let cur = model.look.watermark {
                    presetStore.save(name: presetName, watermark: cur)
                    model.message = "已保存到「我的边框」"
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名边框", isPresented: renameAlertPresented) {
            TextField("新名称", text: $presetName)
            Button("保存") {
                if let t = renameTarget { presetStore.rename(t.id, name: presetName) }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .alert("自定义机型文字", isPresented: $customModelAlert) {
            TextField("例如：Leica M11-P（留空用 EXIF）", text: $customModelDraft)
            Button("确定") {
                let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                ensureWatermark(defaultStyle: .phoneBar) {
                    $0.textModel = trimmed
                    $0.content.camera = true
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - iPhone Workbench Mode

    private func phoneBody(_ wm: Watermark?) -> some View {
        VStack(spacing: 8) {
            if let onCollapse {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: 34, height: 4)
                    .padding(.top, 2)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { onCollapse() }
                    .gesture(
                        DragGesture(minimumDistance: 16)
                            .onEnded { value in
                                if value.translation.height > 24 { onCollapse() }
                            }
                    )
            }

            topActionBar(wm)

            subTabBar

            Group {
                switch activeTab {
                case .style:
                    styleTabContent(wm)
                case .canvas:
                    canvasTabContent(wm)
                case .frame:
                    frameTabContent(wm)
                case .text:
                    textTabContent(wm)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - iPad Sidebar Mode

    private func padBody(_ wm: Watermark?) -> some View {
        VStack(spacing: 10) {
            topActionBar(wm)
            subTabBar

            Group {
                switch activeTab {
                case .style:
                    styleTabContent(wm)
                case .canvas:
                    ScrollView(.vertical, showsIndicators: false) {
                        canvasTabContent(wm)
                            .padding(.bottom, 12)
                    }
                case .frame:
                    ScrollView(.vertical, showsIndicators: false) {
                        frameTabContent(wm)
                            .padding(.bottom, 12)
                    }
                case .text:
                    ScrollView(.vertical, showsIndicators: false) {
                        textTabContent(wm)
                            .padding(.bottom, 12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    // MARK: - Helpers

    private func syncSeriesFromCurrent() {
        if let s = model.look.watermark?.style {
            activeSeries = .group(s.group)
        }
    }

    private func ensureWatermark(defaultStyle: WatermarkStyle = .frame, mutate: (inout Watermark) -> Void) {
        var next = model.look.watermark ?? Watermark(style: defaultStyle)
        mutate(&next)
        model.setWatermark(next)
    }

    private func applyStyle(_ style: WatermarkStyle, current wm: Watermark?) {
        var next = wm ?? Watermark(style: style)
        next.selectStyle(style)
        model.setWatermark(next)
    }

    // MARK: - Sub-Tab Bar (样式 · 画布 · 相框 · 文字)

    private var subTabBar: some View {
        GlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(SubTab.allCases) { tab in
                    let selected = (activeTab == tab)
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { activeTab = tab }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tab.title)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(selected ? Color.black : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                }
            }
        }
    }

    // MARK: - Top Quick Action Bar

    private func topActionBar(_ wm: Watermark?) -> some View {
        let totalCount = model.photos.count
        return Group {
            if confirmingBatchSync {
                HStack(spacing: 8) {
                    Text("同步装裱到全部 \(totalCount) 张")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    GlassActionPill(title: "取消", height: 32) {
                        withAnimation(.snappy(duration: 0.18)) { confirmingBatchSync = false }
                    }
                    GlassActionPill(title: "确认同步", active: true, height: 32) {
                        withAnimation(.snappy(duration: 0.18)) { confirmingBatchSync = false }
                        model.applyWatermarkToAllPhotos()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                }
                .transition(.opacity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassGroup(spacing: 6) {
                        HStack(spacing: 6) {
                            GlassActionPill(title: "无边框", icon: "nosign", active: wm == nil, height: 32) {
                                model.setWatermark(nil)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }

                            if let cur = wm {
                                GlassActionPill(title: "重置装裱", icon: "arrow.counterclockwise", height: 32) {
                                    model.updateWatermark { $0.resetMount() }
                                    model.message = "已重置装裱，保留文案与背盖"
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }

                                GlassActionPill(title: "存为边框", icon: "bookmark", height: 32) {
                                    presetName = cur.style.title
                                    savePresetAlert = true
                                }

                                if totalCount > 1 {
                                    GlassActionPill(title: "全应用…", icon: "square.on.square", accentText: true, height: 32) {
                                        withAnimation(.snappy(duration: 0.18)) { confirmingBatchSync = true }
                                    }
                                }

                                GlassActionPill(title: "高级排版", icon: "slider.horizontal.3", height: 32) {
                                    showFineTuneSheet = true
                                }
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(minHeight: 38)
    }

    // MARK: - SubTab 1: 样式

    private func styleTabContent(_ wm: Watermark?) -> some View {
        VStack(spacing: 8) {
            if isPadSidebar {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6)
                    ],
                    spacing: 6
                ) {
                    ForEach(WatermarkGroup.allCases) { group in
                        seriesPill(group.rawValue, active: activeSeries == .group(group), fillWidth: true) {
                            withAnimation(.snappy(duration: 0.18)) { activeSeries = .group(group) }
                        }
                    }
                    seriesPill("我的 (\(presetStore.presets.count))", active: activeSeries == .mine, fillWidth: true) {
                        withAnimation(.snappy(duration: 0.18)) { activeSeries = .mine }
                    }
                }

                ScrollView(.vertical, showsIndicators: false) {
                    switch activeSeries {
                    case .group(let group):
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8)
                            ],
                            spacing: 10
                        ) {
                            ForEach(group.styles) { style in
                                styleThumbCard(style: style, selected: wm?.style == style, current: wm)
                            }
                        }
                        .padding(.vertical, 4)
                    case .mine:
                        myPresetsGrid(wm)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(WatermarkGroup.allCases) { group in
                            seriesPill(group.rawValue, active: activeSeries == .group(group), fillWidth: false) {
                                withAnimation(.snappy(duration: 0.18)) { activeSeries = .group(group) }
                            }
                        }
                        seriesPill("我的 (\(presetStore.presets.count))", active: activeSeries == .mine, fillWidth: false) {
                            withAnimation(.snappy(duration: 0.18)) { activeSeries = .mine }
                        }
                    }
                }

                switch activeSeries {
                case .group(let group):
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(group.styles) { style in
                                styleThumbCard(style: style, selected: wm?.style == style, current: wm)
                            }
                        }
                    }
                    .frame(height: 106)
                case .mine:
                    myPresetsRow(wm)
                        .frame(height: 106)
                }
            }
        }
    }

    private func seriesPill(_ title: String, active: Bool, fillWidth: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            Text(title)
                .font(.caption.weight(active ? .bold : .semibold))
                .foregroundStyle(active ? Color.black : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, fillWidth ? 6 : 12)
                .frame(maxWidth: fillWidth ? .infinity : nil)
                .frame(height: 32)
                .glassCapsule(active: active)
        }
        .buttonStyle(.plain)
    }

    private func styleThumbCard(style: WatermarkStyle, selected: Bool, current wm: Watermark?) -> some View {
        Button {
            applyStyle(style, current: wm)
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    if let img = model.watermarkStyleThumbs[style] {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 76, maxHeight: 70)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 68, height: 66)
                            .overlay(
                                Image(systemName: style.icon)
                                    .font(.system(size: 18, weight: .light))
                                    .foregroundStyle(.secondary)
                            )
                    }
                }
                .frame(width: 84, height: 74)
                .glassPanel(cornerRadius: 12, opacity: selected ? 0.50 : 0.28)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? Color.accentColor : Color.white.opacity(0.14), lineWidth: selected ? 2 : 0.8)
                )

                Text(style.title)
                    .font(.caption2.weight(selected ? .bold : .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
            }
            .frame(width: 86)
        }
        .buttonStyle(.plain)
    }

    private func myPresetsGrid(_ wm: Watermark?) -> some View {
        Group {
            if presetStore.presets.isEmpty {
                emptyPresetsView(wm)
                    .padding(.top, 28)
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 10
                ) {
                    ForEach(presetStore.presets) { preset in
                        presetCard(preset, selected: wm == preset.watermark)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func myPresetsRow(_ wm: Watermark?) -> some View {
        Group {
            if presetStore.presets.isEmpty {
                emptyPresetsView(wm)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presetStore.presets) { preset in
                            presetCard(preset, selected: wm == preset.watermark)
                        }
                    }
                }
            }
        }
    }

    private func emptyPresetsView(_ wm: Watermark?) -> some View {
        VStack(spacing: 8) {
            Text("还没有保存的自定义边框")
                .font(.caption)
                .foregroundStyle(.secondary)
            if wm != nil {
                GlassActionPill(title: "保存当前边框", icon: "plus", active: true, height: 32) {
                    presetName = wm?.style.title ?? "我的边框"
                    savePresetAlert = true
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func presetCard(_ p: WatermarkPreset, selected: Bool) -> some View {
        Button {
            model.setWatermark(p.watermark)
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    if let img = model.watermarkStyleThumbs[p.watermark.style] {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 76, maxHeight: 70)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: 84, height: 74)
                .glassPanel(cornerRadius: 12, opacity: selected ? 0.50 : 0.28)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? Color.accentColor : Color.white.opacity(0.14), lineWidth: selected ? 2 : 0.8)
                )

                Text(p.name)
                    .font(.caption2.weight(selected ? .bold : .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
            }
            .frame(width: 86)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                presetName = p.name
                renameTarget = p
            } label: { Label("重命名", systemImage: "pencil") }
            Button(role: .destructive) {
                presetStore.delete(p.id)
            } label: { Label("删除", systemImage: "trash") }
        }
    }

    // MARK: - SubTab 2: 画布

    private func canvasTabContent(_ wm: Watermark?) -> some View {
        let currentRatio = wm?.frameRatio ?? .original
        let currentBG = wm?.frameBG ?? .white
        let showBlurRow = wm?.frameBG.isBlur ?? false
        let padPreset = wm.flatMap { FramePaddingPreset.detect(from: $0) }

        return VStack(spacing: 8) {
            // 1. 画布比例 + 留白预设
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.ratioOrder) { ratio in
                        let on = wm != nil && currentRatio == ratio
                        let label = ratio == .original ? "原图" : ratio.rawValue
                        glassPill(label, active: on) {
                            if ratio == .original, wm == nil { return }
                            ensureWatermark(defaultStyle: .frame) { $0.frameRatio = ratio }
                        }
                    }

                    Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 20)

                    ForEach(FramePaddingPreset.allCases) { preset in
                        let on = wm != nil && padPreset == preset
                        glassPill(preset.rawValue, active: on) {
                            ensureWatermark(defaultStyle: .frame) {
                                let v = preset.value
                                $0.padT = v; $0.padB = v; $0.padL = v; $0.padR = v
                            }
                            dialAxis = .padding
                        }
                    }
                }
            }

            // 2. 留白 / 水平 / 垂直 轴切换 + 滑块
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(DialAxis.allCases) { axis in
                        let on = dialAxis == axis
                        Button {
                            withAnimation(.snappy(duration: 0.16)) { dialAxis = axis }
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            Text(axis.rawValue)
                                .font(.caption2.weight(on ? .bold : .semibold))
                                .foregroundStyle(on ? Color.black : Color.primary)
                                .padding(.horizontal, 8)
                                .frame(height: 28)
                                .background(on ? Color.accentColor : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .glassCapsule(active: false, interactive: false)

                Slider(
                    value: framedAxisBinding(wm),
                    in: dialAxis == .padding ? 0...100 : -1...1,
                    onEditingChanged: { editing in
                        model.isWatermarkDragging = editing
                    }
                )
                .controlSize(.small)
                .opacity(wm == nil ? 0.45 : 1)

                Button {
                    resetCurrentAxis(frameless: false)
                } label: {
                    Text(framedAxisDisplay(wm))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(wm != nil ? Color.accentColor : Color.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
                .buttonStyle(.plain)
            }

            // 3. 背景材质 + 模糊/明暗
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(FrameBackground.allCases) { bg in
                        let on = wm != nil && currentBG == bg
                        Button {
                            ensureWatermark(defaultStyle: .frame) {
                                $0.frameBG = bg
                                $0.colorBG = nil
                                if bg == .black || bg == .darkBlur { $0.tone = .black }
                                else if bg == .white || bg == .warmPaper || bg == .blur { $0.tone = .white }
                            }
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            VStack(spacing: 3) {
                                backgroundSwatch(bg)
                                    .frame(width: 34, height: 34)
                                    .clipShape(Circle())
                                    .overlay(
                                        Circle().stroke(on ? Color.accentColor : Color.white.opacity(0.24), lineWidth: on ? 2.2 : 1)
                                    )
                                Text(bg.displayName)
                                    .font(.system(size: 10.5, weight: on ? .bold : .medium))
                                    .foregroundStyle(on ? Color.accentColor : Color.primary)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 24)

                    if showBlurRow {
                        ForEach(FrameBlur.allCases) { blur in
                            glassPill(blur.rawValue, active: (wm?.frameBlur ?? .medium) == blur) {
                                ensureWatermark(defaultStyle: .frame) { $0.frameBlur = blur }
                            }
                        }
                    } else {
                        ForEach(WatermarkTone.allCases) { tone in
                            glassPill(tone.rawValue + "底", active: wm != nil && wm?.tone == tone) {
                                ensureWatermark(defaultStyle: .phoneBar) {
                                    $0.tone = tone
                                    $0.colorBG = nil
                                    if $0.style.isFrame || $0.style.isScan {
                                        $0.frameBG = (tone == .black) ? .black : .white
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func backgroundSwatch(_ bg: FrameBackground) -> some View {
        switch bg {
        case .white:
            Color.white
        case .warmPaper:
            Color(red: 246.0 / 255.0, green: 242.0 / 255.0, blue: 234.0 / 255.0)
        case .black:
            Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 21.0 / 255.0)
        case .color:
            AngularGradient(colors: [.orange, .yellow, .mint, .cyan, .indigo, .pink, .orange], center: .center)
                .overlay(Image(systemName: "eyedropper").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).shadow(radius: 2))
        case .blur:
            LinearGradient(colors: [Color(white: 0.92), Color(white: 0.72)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Image(systemName: "aqi.medium").font(.system(size: 13, weight: .medium)).foregroundStyle(.black.opacity(0.65)))
        case .darkBlur:
            LinearGradient(colors: [Color(white: 0.28), Color(white: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Image(systemName: "aqi.medium").font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.85)))
        }
    }

    // MARK: - SubTab 3: 相框

    private func frameTabContent(_ wm: Watermark?) -> some View {
        let noDeco = wm.map { !$0.frameStroke && !$0.frameInner && !$0.frameShadow && !$0.style.isScan } ?? false
        let hasLine = (wm?.frameStroke ?? false) || (wm?.frameInner ?? false)
        let shadowNeedsMargin = wm.map {
            (!$0.style.isFrame || $0.style == .frameOverlay) && $0.frameRatio == .original &&
                !$0.frameBG.isBlur && $0.padT + $0.padL + $0.padB + $0.padR == 0 &&
                abs($0.offsetX) + abs($0.offsetY) < 0.001 && $0.radius == 0 && !$0.frameStroke
        } ?? false
        let hasShadow = (wm?.frameShadow ?? false) && !shadowNeedsMargin
        let is135 = wm?.style == .scan135
        let is120 = wm?.style == .scan120

        return VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    frameFeatureCard("无装饰", icon: "square", active: noDeco) {
                        ensureWatermark(defaultStyle: .frame) {
                            $0.frameStroke = false
                            $0.frameInner = false
                            $0.frameShadow = false
                            if $0.style.isScan { $0.style = .frame }
                        }
                    }
                    frameFeatureCard("极细边线", icon: "square.inset.filled", active: hasLine) {
                        ensureWatermark(defaultStyle: .frame) {
                            let next = !($0.frameStroke || $0.frameInner)
                            $0.frameStroke = next
                            $0.frameInner = false
                        }
                    }
                    .disabled(is135 || is120 || wm?.style == .frameOverlay)
                    frameFeatureCard(shadowNeedsMargin ? "留白加阴影" : "卡纸阴影", icon: "shadow", active: hasShadow) {
                        ensureWatermark(defaultStyle: .frame) {
                            $0.frameShadow = !hasShadow
                            if shadowNeedsMargin {
                                $0.padT = 18; $0.padB = 18; $0.padL = 18; $0.padR = 18
                            }
                        }
                    }
                    frameFeatureCard("内嵌135", icon: "film", active: is135) {
                        ensureWatermark(defaultStyle: .scan135) {
                            $0.selectStyle(.scan135)
                            if $0.frameRatio == .original {
                                $0.frameRatio = .r34
                                $0.frameBG = .warmPaper
                                $0.frameShadow = true
                            }
                        }
                    }
                    frameFeatureCard("内嵌120", icon: "film.stack", active: is120) {
                        ensureWatermark(defaultStyle: .scan120) {
                            $0.selectStyle(.scan120)
                            if $0.frameRatio == .original {
                                $0.frameRatio = .r34
                                $0.frameBG = .warmPaper
                                $0.frameShadow = true
                            }
                        }
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    let dataBackOn = (wm?.frameStamp ?? false) || (wm?.style == .dateStamp)
                    glassPill("日期背盖", icon: "calendar.badge.clock", active: dataBackOn) {
                        if wm == nil {
                            model.setWatermark(Watermark(style: .dateStamp))
                        } else if wm?.style == .dateStamp {
                            model.setWatermark(nil)
                        } else {
                            model.updateWatermark { $0.frameStamp.toggle() }
                        }
                    }
                    if wm == nil || wm?.style == .frame {
                        glassPill("底部色卡", icon: "paintpalette", active: wm?.framePalette ?? false) {
                            ensureWatermark(defaultStyle: .frame) { $0.framePalette.toggle() }
                        }
                    }
                    if !is135 && !is120 {
                        glassPill("微圆角", icon: "squareshape", active: (wm?.radius ?? 0) > 0.5) {
                            ensureWatermark(defaultStyle: .frame) { $0.radius = $0.radius > 0.5 ? 0 : 18 }
                        }
                    }
                }
            }

            if (wm?.frameStamp ?? false) || (wm?.style == .dateStamp) {
                stampOptions(wm)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func stampOptions(_ wm: Watermark?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(StampFont.allCases) { f in
                    glassPill(f.rawValue, active: (wm?.stampFont ?? .digital) == f) {
                        model.updateWatermark { $0.stampFont = f }
                    }
                }
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 18)
                glassPill(
                    (wm?.stampVertical ?? false) ? "竖排" : "横排",
                    icon: (wm?.stampVertical ?? false) ? "arrow.up.and.down" : "arrow.left.and.right",
                    active: wm?.stampVertical ?? false
                ) {
                    model.updateWatermark { $0.stampVertical.toggle() }
                }
            }
        }
    }

    private func frameFeatureCard(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(active ? Color.black : Color.primary)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(active ? Color.black : Color.primary)
                    .lineLimit(1)
            }
            .frame(width: 82, height: 62)
            .glass(
                in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                interactive: true,
                tint: active ? Color.accentColor.opacity(0.82) : nil
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - SubTab 4: 文字

    @ViewBuilder
    private func textTabContent(_ wm: Watermark?) -> some View {
        if let wm, wm.style == .dateStamp {
            stampOptions(wm)
        } else if let wm, wm.style.isScan {
            VStack(spacing: 8) {
                CompactParamSlider(
                    title: "片边字号",
                    value: Binding(
                        get: { wm.textScale },
                        set: { value in model.updateWatermark { $0.textScale = value } }
                    ),
                    range: (wm.style == .scan135 ? 0.82 : 0.85)...1.22,
                    step: 0.01,
                    defaultValue: 1,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(StripOrientation.allCases) { orientation in
                            glassPill(orientation.rawValue, active: wm.orientation == orientation) {
                                model.updateWatermark { $0.orientation = orientation }
                            }
                        }
                        glassPill("日期背盖", active: wm.frameStamp) {
                            model.updateWatermark { $0.frameStamp.toggle() }
                        }
                    }
                }
            }
        } else {
            informationControls(wm)
        }
    }

    private func informationControls(_ wm: Watermark?) -> some View {
        let normalizedLogo = LogoLibrary.normalizeID(wm?.content.logoID ?? "auto")

        return VStack(spacing: 8) {
            // 1. 字号 / 字距 滑块
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(OverlayAxis.allCases) { axis in
                        let on = overlayAxis == axis
                        Button {
                            withAnimation(.snappy(duration: 0.16)) { overlayAxis = axis }
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            Text(axis.rawValue)
                                .font(.caption2.weight(on ? .bold : .semibold))
                                .foregroundStyle(on ? Color.black : Color.primary)
                                .padding(.horizontal, 9)
                                .frame(height: 28)
                                .background(on ? Color.accentColor : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .glassCapsule(active: false, interactive: false)

                Slider(
                    value: overlayAxisBinding(wm),
                    in: overlayAxis == .textScale ? 0.7...1.4 : -0.05...0.25,
                    onEditingChanged: { editing in
                        model.isWatermarkDragging = editing
                    }
                )
                .controlSize(.small)
                .opacity(wm == nil ? 0.45 : 1)

                Button {
                    resetCurrentAxis(frameless: true)
                } label: {
                    Text(overlayAxisDisplay(wm))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(wm != nil ? Color.accentColor : Color.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
                .buttonStyle(.plain)
            }

            // 2. 徽标 + 机型预设
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    logoChip("无标", id: "none", active: wm != nil && normalizedLogo == "none")
                    logoChip("自动", id: "auto", active: wm != nil && (normalizedLogo == "auto" || normalizedLogo.isEmpty))
                    logoChip("徕卡红标", id: "cam:leica", active: wm != nil && normalizedLogo == "cam:leica", showThumb: true)
                    logoChip("哈苏 H", id: "cam:hasselblad_h", active: wm != nil && normalizedLogo == "cam:hasselblad_h", showThumb: true)
                    logoChip("哈苏字标", id: "cam:hasselblad", active: wm != nil && normalizedLogo == "cam:hasselblad", showThumb: true)
                    ForEach(LogoLibrary.allItems.filter { !["cam:leica", "cam:hasselblad_h", "cam:hasselblad"].contains($0.id) }) { item in
                        logoChip(item.title, id: item.id, active: wm != nil && normalizedLogo == item.id, showThumb: true)
                    }
                    ForEach(userLogos, id: \.self) { uid in
                        logoChip("自定", id: uid, active: wm != nil && normalizedLogo == uid, showThumb: false)
                    }
                    PhotosPicker(selection: $logoPick, matching: .images) {
                        HStack(spacing: 4) {
                            Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                            Text("导入").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .glassCapsule(active: false)
                    }

                    Menu {
                        ForEach(ModelPreset.allCases) { preset in
                            Button {
                                ensureWatermark(defaultStyle: .phoneBar) {
                                    $0.textModel = preset.overrideValue
                                    $0.content.camera = true
                                }
                                UISelectionFeedbackGenerator().selectionChanged()
                            } label: {
                                if (wm?.textModel ?? "") == preset.overrideValue {
                                    Label(preset.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(preset.rawValue)
                                }
                            }
                        }
                        Divider()
                        Button {
                            customModelDraft = wm?.textModel ?? ""
                            customModelAlert = true
                        } label: {
                            Label("自定义机型…", systemImage: "pencil")
                        }
                    } label: {
                        let hasCustom = !(wm?.textModel.isEmpty ?? true)
                        HStack(spacing: 4) {
                            Image(systemName: "camera").font(.system(size: 11, weight: .semibold))
                            Text(hasCustom ? (wm?.textModel ?? "") : "机型预设")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(hasCustom ? Color.black : Color.primary)
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .glassCapsule(active: hasCustom)
                    }
                }
            }

            // 3. 信息密度 + 槽位
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let cur = wm {
                        let density = WatermarkDensity.detect(from: cur.content)
                        ForEach(WatermarkDensity.allCases) { d in
                            glassPill(d.rawValue, active: density == d) {
                                model.updateWatermark { d.apply(to: &$0.content) }
                            }
                        }
                        Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 18)
                    }

                    slotPill("EXIF", on: wm?.content.params ?? false, enabled: wm != nil) {
                        model.updateWatermark { $0.content.params.toggle() }
                    }
                    slotPill("日期", on: wm?.content.date ?? false, enabled: wm != nil) {
                        model.updateWatermark { $0.content.date.toggle() }
                    }
                    slotPill("地点", on: wm?.content.place ?? false, enabled: wm != nil) {
                        model.updateWatermark { $0.content.place.toggle() }
                    }
                    slotPill("配方名", on: wm?.content.film ?? false, enabled: wm != nil) {
                        model.updateWatermark { $0.content.film.toggle() }
                    }

                    if wm?.style == .frameOverlay {
                        glassPill((wm?.overlaySerif ?? false) ? "杂志体" : "机械体", active: wm?.overlaySerif ?? false) {
                            model.updateWatermark { $0.overlaySerif.toggle() }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Axis Bindings & Displays

    private func framedAxisBinding(_ wm: Watermark?) -> Binding<Double> {
        switch dialAxis {
        case .padding:
            return Binding(
                get: {
                    guard let w = wm else { return 0 }
                    return (w.padT + w.padB + w.padL + w.padR) / 4.0
                },
                set: { v in
                    let clamped = max(0, min(100, v))
                    ensureWatermark(defaultStyle: .frame) {
                        $0.padT = clamped; $0.padB = clamped; $0.padL = clamped; $0.padR = clamped
                    }
                }
            )
        case .offsetX:
            return Binding(
                get: { wm?.offsetX ?? 0 },
                set: { v in
                    let clamped = max(-1, min(1, v))
                    ensureWatermark(defaultStyle: .frame) { $0.offsetX = clamped }
                }
            )
        case .offsetY:
            return Binding(
                get: { wm?.offsetY ?? 0 },
                set: { v in
                    let clamped = max(-1, min(1, v))
                    ensureWatermark(defaultStyle: .frame) { $0.offsetY = clamped }
                }
            )
        }
    }

    private func overlayAxisBinding(_ wm: Watermark?) -> Binding<Double> {
        switch overlayAxis {
        case .textScale:
            return Binding(
                get: { wm?.textScale ?? 1.0 },
                set: { v in
                    let clamped = max(0.7, min(1.4, v))
                    ensureWatermark(defaultStyle: .phoneBar) { $0.textScale = clamped }
                }
            )
        case .tracking:
            return Binding(
                get: { wm?.tracking ?? 0.0 },
                set: { v in
                    let clamped = max(-0.05, min(0.25, v))
                    ensureWatermark(defaultStyle: .phoneBar) { $0.tracking = clamped }
                }
            )
        }
    }

    private func framedAxisDisplay(_ wm: Watermark?) -> String {
        switch dialAxis {
        case .padding:
            let v = wm.map { ($0.padT + $0.padB + $0.padL + $0.padR) / 4.0 } ?? 0
            return "\(Int(v.rounded()))"
        case .offsetX:
            let v = Int(((wm?.offsetX ?? 0) * 100).rounded())
            return v == 0 ? "0" : String(format: "%+d", v)
        case .offsetY:
            let v = Int(((wm?.offsetY ?? 0) * 100).rounded())
            return v == 0 ? "0" : String(format: "%+d", v)
        }
    }

    private func overlayAxisDisplay(_ wm: Watermark?) -> String {
        switch overlayAxis {
        case .textScale:
            return "\(Int(((wm?.textScale ?? 1.0) * 100).rounded()))%"
        case .tracking:
            return String(format: "%+.2f", wm?.tracking ?? 0)
        }
    }

    private func resetCurrentAxis(frameless: Bool) {
        guard model.look.watermark != nil else { return }
        if frameless {
            if overlayAxis == .textScale {
                model.updateWatermark { $0.textScale = 1.0 }
            } else {
                model.updateWatermark { $0.tracking = 0.0 }
            }
        } else {
            switch dialAxis {
            case .padding:
                model.updateWatermark { $0.padT = 0; $0.padB = 0; $0.padL = 0; $0.padR = 0 }
            case .offsetX:
                model.updateWatermark { $0.offsetX = 0 }
            case .offsetY:
                model.updateWatermark { $0.offsetY = 0 }
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: - Pills

    private func glassPill(_ title: String, icon: String? = nil, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.caption.weight(active ? .bold : .semibold))
            }
            .foregroundStyle(active ? Color.black : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .glassCapsule(active: active)
        }
        .buttonStyle(.plain)
    }

    private func logoChip(_ title: String, id: String, active: Bool, showThumb: Bool = false) -> some View {
        Button {
            ensureWatermark(defaultStyle: .phoneBar) {
                $0.content.logoID = id
                if id != "none" && ($0.style == .frame || $0.style == .frameHassel || $0.style == .frameOverlay) {
                    $0.frameLogo = true
                }
            }
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            HStack(spacing: 4) {
                if showThumb, let thumb = LogoLibrary.thumbnail(for: id, onDark: !active) {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 20, maxHeight: 14)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? Color.black : Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .glassCapsule(active: active)
        }
        .buttonStyle(.plain)
    }

    private func slotPill(_ title: String, on: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(!enabled ? Color.secondary : (on ? Color.black : Color.primary))
                .padding(.horizontal, 11)
                .frame(height: 32)
                .glassCapsule(active: enabled && on)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .disabled(!enabled)
    }
}

// MARK: - 高级排版微调抽屉（边框 · 装饰 · 叠字 · 配色 · 字体 · 文案）

struct CXOWatermarkFineTuneSheet: View {
    @Environment(EditorModel.self) private var model
    @ObservedObject private var presetStore = WatermarkPresetStore.shared
    @Environment(\.dismiss) private var dismiss

    enum FineSection: String, CaseIterable, Identifiable {
        case layout = "边框"
        case style = "装饰"
        case extra = "叠字"
        case color = "配色"
        case type = "字体"
        case text = "文案"
        var id: String { rawValue }
    }

    @State private var section: FineSection = .layout
    @State private var savePresetAlert = false
    @State private var presetName = ""
    @State private var confirmAll = false

    var body: some View {
        if let wm = model.look.watermark {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("高级排版 · \(wm.style.title)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    GlassActionPill(title: "存为边框", icon: "bookmark", active: true, height: 34) {
                        presetName = wm.style.title
                        savePresetAlert = true
                    }

                    if model.photos.count > 1 {
                        GlassIconButton(systemName: "square.on.square", active: true, size: 34) {
                            confirmAll = true
                        }
                    }

                    GlassIconButton(systemName: "xmark", size: 36) {
                        dismiss()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(FineSection.allCases) { sec in
                            let on = section == sec
                            Button {
                                withAnimation(.snappy(duration: 0.16)) { section = sec }
                                UISelectionFeedbackGenerator().selectionChanged()
                            } label: {
                                Text(sec.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(on ? Color.black : Color.primary)
                                    .padding(.horizontal, 14)
                                    .frame(height: 34)
                                    .glassCapsule(active: on)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.bottom, 10)
                .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5) }

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        switch section {
                        case .layout: layoutSection(wm)
                        case .style: decorationSection(wm)
                        case .extra: extraOverlaySection(wm)
                        case .color: colorSection(wm)
                        case .type: typographySection(wm)
                        case .text:
                            if wm.style == .dateStamp {
                                decorationSection(wm)
                            } else if wm.style.isScan {
                                overrideField("片边文字", text: Binding(
                                    get: { wm.content.customText },
                                    set: { value in model.updateWatermark {
                                        $0.content.customText = value
                                        $0.content.custom = !value.isEmpty
                                    } }
                                ), placeholder: "英文字母或数字，留空用胶片名")
                                .padding(.horizontal, 14)
                            } else {
                                contentTextSection(wm)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.bottom, 16)
                }
            }
            .preferredColorScheme(.dark)
            .alert("存为我的边框", isPresented: $savePresetAlert) {
                TextField("边框名称", text: $presetName)
                Button("保存") {
                    if let cur = model.look.watermark {
                        presetStore.save(name: presetName, watermark: cur)
                        model.message = "已保存到「我的边框」"
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("把当前装裱同步到全部 \(model.photos.count) 张照片？", isPresented: $confirmAll, titleVisibility: .visible) {
                Button("同步到全部照片") { model.applyWatermarkToAllPhotos() }
                Button("取消", role: .cancel) {}
            }
        } else {
            VStack(spacing: 12) {
                Text("当前未启用装裱水印")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                GlassActionPill(title: "关闭", active: true, height: 38) { dismiss() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 1. 边框与留白

    private func layoutSection(_ wm: Watermark) -> some View {
        let currentPad = FramePaddingPreset.detect(from: wm)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel(wm.style.isScan ? "内嵌片基背景" : "画布底色")
                chipRow {
                    ForEach(FrameBackground.allCases) { bg in
                        pill(bg.displayName, on: wm.frameBG == bg) {
                            model.updateWatermark {
                                $0.frameBG = bg
                                $0.colorBG = nil
                                if bg == .black || bg == .darkBlur { $0.tone = .black }
                                else if bg == .white || bg == .warmPaper || bg == .blur { $0.tone = .white }
                            }
                        }
                    }
                }
            }

            if wm.frameBG.isBlur {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("毛玻璃模糊强度")
                    chipRow {
                        ForEach(FrameBlur.allCases) { b in
                            pill(b.rawValue, on: wm.frameBlur == b) {
                                model.updateWatermark { $0.frameBlur = b }
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("画幅比例")
                chipRow {
                    ForEach(FrameRatio.allCases) { r in
                        pill(r.rawValue, on: wm.frameRatio == r) {
                            model.updateWatermark { $0.frameRatio = r }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("快捷留白档位")
                chipRow {
                    ForEach(FramePaddingPreset.allCases) { p in
                        pill(p.rawValue, on: currentPad == p) {
                            model.updateWatermark {
                                $0.padT = p.value; $0.padL = p.value; $0.padR = p.value; $0.padB = p.value
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                sectionLabel("四边独立留白")
                VStack(spacing: 4) {
                    CompactParamSlider(title: "上留白", value: Binding(get: { wm.padT }, set: { v in model.updateWatermark { $0.padT = v } }), range: 0...100, defaultValue: 0)
                    CompactParamSlider(title: "下留白", value: Binding(get: { wm.padB }, set: { v in model.updateWatermark { $0.padB = v } }), range: 0...100, defaultValue: 0)
                    CompactParamSlider(title: "左留白", value: Binding(get: { wm.padL }, set: { v in model.updateWatermark { $0.padL = v } }), range: 0...100, defaultValue: 0)
                    CompactParamSlider(title: "右留白", value: Binding(get: { wm.padR }, set: { v in model.updateWatermark { $0.padR = v } }), range: 0...100, defaultValue: 0)
                }
                .padding(.horizontal, 14)
            }

            if wm.style == .phoneBar || wm.style == .phoneCenter || wm.style == .phoneHassel {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("底色色调")
                    chipRow {
                        ForEach(WatermarkTone.allCases) { t in
                            pill(t.rawValue + "底", on: wm.tone == t) {
                                model.updateWatermark { $0.tone = t; $0.colorBG = nil }
                            }
                        }
                    }
                }
            }

            if wm.style.isScan {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("胶片方向")
                    chipRow {
                        ForEach(StripOrientation.allCases) { o in
                            pill(o.rawValue, on: wm.orientation == o) {
                                model.updateWatermark { $0.orientation = o }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("片基底色")
                    chipRow {
                        ForEach(FilmBase.allCases) { b in
                            pill(b.rawValue, on: wm.base == b) {
                                model.updateWatermark { $0.base = b }
                            }
                        }
                    }
                }
            }

            if wm.style == .phoneCorner {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("角标位置")
                    chipRow {
                        ForEach(WatermarkCorner.allCases) { c in
                            pill(c.rawValue, on: wm.corner == c) {
                                model.updateWatermark { $0.corner = c }
                            }
                        }
                    }
                }
            }

            if wm.style == .phoneLeitz {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("中线垂直位置")
                    chipRow {
                        ForEach(OverlayV.allCases) { v in
                            pill(v.rawValue, on: wm.leitzV == v) {
                                model.updateWatermark { $0.leitzV = v }
                            }
                        }
                    }
                }
            }

            if wm.style == .frameOverlay {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("叠字对齐与方向")
                    chipRow {
                        ForEach(OverlayAlign.allCases) { a in
                            pill(a.rawValue, on: wm.overlayAlign == a) {
                                model.updateWatermark { $0.overlayAlign = a }
                            }
                        }
                        ForEach(OverlayV.allCases) { v in
                            pill("垂·\(v.rawValue)", on: wm.overlayV == v) {
                                model.updateWatermark { $0.overlayV = v }
                            }
                        }
                        pill("竖排", on: wm.overlayVertical) {
                            model.updateWatermark { $0.overlayVertical.toggle() }
                        }
                        pill("衬线标题", on: wm.overlaySerif) {
                            model.updateWatermark { $0.overlaySerif.toggle() }
                        }
                    }
                }
            }
        }
    }

    // MARK: 2. 装饰细节

    private func decorationSection(_ wm: Watermark) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("相框装饰开关")
                chipRow {
                    pill("阴影", on: wm.frameShadow) { model.updateWatermark { $0.frameShadow.toggle() } }
                    if wm.style.isFrame {
                        pill("仅底部阴影", on: wm.shadowBottom) { model.updateWatermark { $0.shadowBottom.toggle() } }
                    }
                    if !wm.style.isScan && wm.style != .frameOverlay {
                        pill("细描边", on: wm.frameStroke) { model.updateWatermark { $0.frameStroke.toggle() } }
                    }
                    if wm.style.isFrame {
                        pill("细白内框", on: wm.frameInner) { model.updateWatermark { $0.frameInner.toggle() } }
                    }
                    if [.frame, .frameHassel, .frameOverlay].contains(wm.style) {
                        pill("品牌标志", on: wm.frameLogo) { model.updateWatermark { $0.frameLogo.toggle() } }
                    }
                    if wm.style == .frame {
                        pill("色卡条", on: wm.framePalette) { model.updateWatermark { $0.framePalette.toggle() } }
                    }
                }
            }

            if !wm.style.isScan {
                CompactParamSlider(
                    title: "照片圆角",
                    value: Binding(get: { wm.radius }, set: { v in model.updateWatermark { $0.radius = v } }),
                    range: 0...100, defaultValue: 0
                )
                .padding(.horizontal, 14)
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("复古日期戳叠加")
                chipRow {
                    if wm.style != .dateStamp {
                        pill("日期背盖", on: wm.frameStamp) { model.updateWatermark { $0.frameStamp.toggle() } }
                    }
                    if wm.frameStamp || wm.style == .dateStamp {
                        ForEach(StampFont.allCases) { f in
                            pill(f.rawValue, on: wm.stampFont == f) {
                                model.updateWatermark { $0.stampFont = f }
                            }
                        }
                        pill("竖排", on: wm.stampVertical) {
                            model.updateWatermark { $0.stampVertical.toggle() }
                        }
                    }
                }
            }
        }
    }

    // MARK: 3. 双层叠字

    private func extraOverlaySection(_ wm: Watermark) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("双层叠字（画面上额外叠一组字）")
                        .font(.footnote.weight(.semibold))
                    Text("在边框之外，于照片角上叠加日期/地名/参数")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { wm.extraOn },
                    set: { on in model.updateWatermark { $0.extraOn = on } }
                ))
                .labelsHidden()
            }
            .padding(.horizontal, 14)

            if wm.extraOn {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("叠字位置与排布")
                    chipRow {
                        ForEach(OverlayAlign.allCases) { a in
                            pill(a.rawValue, on: wm.extraAlign == a) {
                                model.updateWatermark { $0.extraAlign = a }
                            }
                        }
                        ForEach(OverlayV.allCases) { v in
                            pill("垂·\(v.rawValue)", on: wm.extraV == v) {
                                model.updateWatermark { $0.extraV = v }
                            }
                        }
                        pill("竖排", on: wm.extraVertical) {
                            model.updateWatermark { $0.extraVertical.toggle() }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("叠字显示字段")
                    chipRow {
                        pill("机型", on: wm.extraContent.camera) { model.updateWatermark { $0.extraContent.camera.toggle() } }
                        pill("参数", on: wm.extraContent.params) { model.updateWatermark { $0.extraContent.params.toggle() } }
                        pill("镜头", on: wm.extraContent.lens) { model.updateWatermark { $0.extraContent.lens.toggle() } }
                        pill("日期", on: wm.extraContent.date) { model.updateWatermark { $0.extraContent.date.toggle() } }
                        pill("地名", on: wm.extraContent.place) { model.updateWatermark { $0.extraContent.place.toggle() } }
                        pill("胶片名", on: wm.extraContent.film) { model.updateWatermark { $0.extraContent.film.toggle() } }
                        pill("GPS", on: wm.extraContent.gps) { model.updateWatermark { $0.extraContent.gps.toggle() } }
                        pill("海拔", on: wm.extraContent.alt) { model.updateWatermark { $0.extraContent.alt.toggle() } }
                    }
                }
            }
        }
    }

    // MARK: 4. 独立配色

    private static let colorSwatches: [RGBColor] = [
        RGBColor(1, 1, 1),
        RGBColor(0.95, 0.93, 0.88),
        RGBColor(0.08, 0.08, 0.08),
        RGBColor(0.22, 0.22, 0.24),
        RGBColor(0.96, 0.77, 0.09),
        RGBColor(0.85, 0.22, 0.18),
        RGBColor(0.18, 0.38, 0.28),
        RGBColor(0.16, 0.28, 0.48),
    ]

    private func colorSection(_ wm: Watermark) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            colorPickerRow("画布底色", current: wm.colorBG) { c in model.updateWatermark { $0.colorBG = c } }
            colorPickerRow("主文字色", current: wm.colorPri) { c in model.updateWatermark { $0.colorPri = c } }
            colorPickerRow("次文字色", current: wm.colorSec) { c in model.updateWatermark { $0.colorSec = c } }
            colorPickerRow("描边/边框色", current: wm.colorBorder) { c in model.updateWatermark { $0.colorBorder = c } }
            colorPickerRow("Logo 独立色", current: wm.colorLogo) { c in model.updateWatermark { $0.colorLogo = c } }
        }
    }

    private func colorPickerRow(_ title: String, current: RGBColor?, onChange: @escaping (RGBColor?) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(width: 72, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pill("自动", on: current == nil) { onChange(nil) }
                    ForEach(Array(Self.colorSwatches.enumerated()), id: \.offset) { _, sw in
                        let on = current == sw
                        Button {
                            onChange(sw)
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            Circle()
                                .fill(Color(red: sw.r, green: sw.g, blue: sw.b))
                                .frame(width: 22, height: 22)
                                .overlay(Circle().stroke(on ? Color.accentColor : Color.white.opacity(0.25), lineWidth: on ? 2.2 : 0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ColorPicker("", selection: Binding(
                get: {
                    if let c = current { return Color(red: c.r, green: c.g, blue: c.b) }
                    return .white
                },
                set: { newColor in
                    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    if UIColor(newColor).getRed(&r, green: &g, blue: &b, alpha: &a) {
                        onChange(RGBColor(Double(r), Double(g), Double(b)))
                    }
                }
            ), supportsOpacity: false)
            .labelsHidden()
            .frame(width: 28, height: 28)
        }
        .padding(.horizontal, 14)
    }

    // MARK: 5. 字体与局部字重

    private func typographySection(_ wm: Watermark) -> some View {
        let currentScheme = WatermarkFontScheme.from(fontID: wm.fontID)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("摄影流派字体")
                chipRow {
                    ForEach(WatermarkFontScheme.allCases) { scheme in
                        pill(scheme.title, on: currentScheme == scheme) {
                            model.updateWatermark {
                                $0.fontID = scheme.fontID
                                $0.fontModel = ""; $0.fontParams = ""; $0.fontRest = ""
                            }
                        }
                    }
                }
            }

            VStack(spacing: 4) {
                CompactParamSlider(
                    title: "整体字号",
                    value: Binding(get: { wm.textScale }, set: { v in model.updateWatermark { $0.textScale = (v * 20).rounded() / 20 } }),
                    range: 0.7...1.4, step: 0.05, defaultValue: 1.0,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                CompactParamSlider(
                    title: "字距",
                    value: Binding(get: { wm.tracking }, set: { v in model.updateWatermark { $0.tracking = v } }),
                    range: -0.05...0.25, step: 0.01, defaultValue: 0.0,
                    format: { String(format: "%+.2f", $0) }
                )
            }
            .padding(.horizontal, 14)

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("局部字重（机型 / 参数 / 其他）")
                weightRow("机型字重", current: wm.weightModel) { w in model.updateWatermark { $0.weightModel = w } }
                weightRow("参数字重", current: wm.weightParams) { w in model.updateWatermark { $0.weightParams = w } }
                weightRow("其他字重", current: wm.weightRest) { w in model.updateWatermark { $0.weightRest = w } }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("局部字体覆盖（空 = 跟随整体）")
                localFontRow("机型字体", current: wm.fontModel) { id in model.updateWatermark { $0.fontModel = id } }
                localFontRow("参数字体", current: wm.fontParams) { id in model.updateWatermark { $0.fontParams = id } }
                localFontRow("其他字体", current: wm.fontRest) { id in model.updateWatermark { $0.fontRest = id } }
            }
        }
    }

    private func weightRow(_ title: String, current: TextWeight, onSelect: @escaping (TextWeight) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption2).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(TextWeight.allCases) { w in
                        pill(w.rawValue, on: current == w) { onSelect(w) }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private func localFontRow(_ title: String, current: String, onSelect: @escaping (String) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption2).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pill("跟随整体", on: current.isEmpty) { onSelect("") }
                    ForEach(FontChoice.all, id: \.id) { item in
                        pill(item.title, on: current == item.id) { onSelect(item.id) }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
    }

    // MARK: 6. 显示字段与文案覆写

    private func contentTextSection(_ wm: Watermark) -> some View {
        let density = WatermarkDensity.detect(from: wm.content)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("信息密度快捷档")
                chipRow {
                    ForEach(WatermarkDensity.allCases) { d in
                        pill(d.rawValue, on: density == d) {
                            model.updateWatermark { d.apply(to: &$0.content) }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("显示字段")
                chipRow {
                    pill("机型", on: wm.content.camera) { model.updateWatermark { $0.content.camera.toggle() } }
                    pill("参数", on: wm.content.params) { model.updateWatermark { $0.content.params.toggle() } }
                    pill("镜头", on: wm.content.lens) { model.updateWatermark { $0.content.lens.toggle() } }
                    pill("日期", on: wm.content.date) { model.updateWatermark { $0.content.date.toggle() } }
                    pill("地名", on: wm.content.place) { model.updateWatermark { $0.content.place.toggle() } }
                    pill("胶片名", on: wm.content.film) { model.updateWatermark { $0.content.film.toggle() } }
                    pill("自定义", on: wm.content.custom) { model.updateWatermark { $0.content.custom.toggle() } }
                    pill("GPS", on: wm.content.gps) { model.updateWatermark { $0.content.gps.toggle() } }
                    pill("海拔", on: wm.content.alt) { model.updateWatermark { $0.content.alt.toggle() } }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("品牌 Logo 色彩")
                chipRow {
                    ForEach(LogoTone.allCases) { t in
                        pill(t == .auto ? "自动色" : t.rawValue, on: wm.logoTone == t) {
                            model.updateWatermark { $0.logoTone = t }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("自定义文案与 EXIF 覆写（留空则自动读取 EXIF）")
                overrideField("自定义署名", text: Binding(
                    get: { wm.content.customText },
                    set: { v in model.updateWatermark { $0.content.customText = v; if !v.isEmpty { $0.content.custom = true } } }
                ))
                overrideField("机型覆写", text: Binding(
                    get: { wm.textModel },
                    set: { v in model.updateWatermark { $0.textModel = v; if !v.isEmpty { $0.content.camera = true } } }
                ))
                overrideField("参数覆写", text: Binding(
                    get: { wm.textParams },
                    set: { v in model.updateWatermark { $0.textParams = v; if !v.isEmpty { $0.content.params = true } } }
                ))
                overrideField("镜头覆写", text: Binding(
                    get: { wm.textLens },
                    set: { v in model.updateWatermark { $0.textLens = v; if !v.isEmpty { $0.content.lens = true } } }
                ))
            }
            .padding(.horizontal, 14)
        }
    }

    private func overrideField(_ label: String, text: Binding<String>, placeholder: String = "留空使用原图 EXIF") -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.caption)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .glassPanel(cornerRadius: 10, opacity: 0.35)
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Helpers

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
    }

    private func chipRow<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) { content() }
                .padding(.horizontal, 14)
        }
    }

    private func pill(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(on ? Color.black : Color.primary)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .glassCapsule(active: on)
        }
        .buttonStyle(.plain)
    }
}
