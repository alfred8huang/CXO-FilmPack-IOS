import SwiftUI

/// Lightroom-for-iPad style: full-bleed neutral-dark canvas, floating Liquid Glass inspector on the right,
/// RGB histogram + render status bar on the canvas, collapsible bottom photo strip, and slim top bar.
struct PadLayout: View {
    enum Tab: String, CaseIterable, Identifiable {
        case films = "胶片", tone = "影调", portraitOptics = "人像与光学", framing = "装裱", photos = "照片"
        var id: String { rawValue }
    }

    enum FilmSubTab: String, CaseIterable, Identifiable {
        case library = "胶片", grain = "颗粒", edge = "边缘"
        var id: String { rawValue }
    }

    enum PortraitOpticsSubTab: String, CaseIterable, Identifiable {
        case portrait = "人像", bokeh = "光学虚化", denoise = "AI 降噪", superRes = "AI 超分"
        var id: String { rawValue }
    }

    @Environment(EditorModel.self) private var model
    @State private var tab: Tab = .films
    @State private var filmSubTab: FilmSubTab = .library
    @State private var portraitOpticsTab: PortraitOpticsSubTab = .portrait
    @State private var showPanel = true
    @State private var showStrip = true

    private var showHistogram: Bool {
        model.alwaysShowHistogram || (showPanel && tab == .tone)
    }

    private var histogramImage: UIImage? {
        model.showOriginal ? model.original : (model.result ?? model.original)
    }

    private var histogramKey: String {
        "\(model.photoToken)-\(model.renderVersion)-\(model.showOriginal)"
    }

    private var suppressMessageToast: Bool {
        if case .error(let errText) = model.renderStatus,
           model.message == errText {
            return true
        }
        return false
    }

    var body: some View {
        GeometryReader { geo in
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: true, breathingRoom: 8)
            let bottomPad = LayoutSafeClearance.bottom(safeAreaBottom: geo.safeAreaInsets.bottom, isPad: true, defaultPadding: 8)

            ZStack {
                PhotoCanvas(
                    originalBadgeAlignment: .topLeading,
                    originalBadgeTopPadding: topPad + (showHistogram ? 116 : 56)
                )
                VStack(spacing: 0) {
                    topBar
                        .padding(.top, topPad)

                    HStack(alignment: .top, spacing: 8) {
                        if showHistogram {
                            HistogramOverlay(image: histogramImage, sampleKey: histogramKey)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 8)

                    if model.importProgress != nil || !suppressMessageToast {
                        MessageToast().padding(.trailing, rightInset).padding(.top, 6)
                    }

                    Spacer(minLength: 0)

                    HStack {
                        RenderStatusBar()
                        Spacer(minLength: 0)
                    }
                    .padding(.trailing, rightInset)
                    .padding(.bottom, 8)

                    if showStrip {
                        PhotoStrip(height: 76, cornerRadius: 16)
                            .padding(12)
                            .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .padding(.trailing, rightInset)
                            .padding(.bottom, bottomPad)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 16)

                HStack(alignment: .center, spacing: 12) {
                    Spacer(minLength: 0)
                    if showPanel { panel.transition(.move(edge: .trailing).combined(with: .opacity)) }
                }
                .padding(.trailing, 16)
                .padding(.top, topPad + 56)
                .padding(.bottom, showStrip ? (bottomPad + 112) : (bottomPad + 8))
            }
        }

        .onChange(of: model.photosPanelRequest) { _, _ in
            tab = .photos
            showPanel = true
        }
        .onChange(of: tab) { _, newTab in
            if newTab != .photos && !model.isPhotoGridMode && model.sheet != .export { model.clearSelection() }
            syncCanvasTapStates()
        }
        .onChange(of: portraitOpticsTab) { _, _ in
            syncCanvasTapStates()
        }
        .onChange(of: showPanel) { _, _ in
            syncCanvasTapStates()
        }
        .onAppear {
            syncCanvasTapStates()
        }
        .onDisappear {
            model.isBokehFocusTapActive = false
            model.isBlemishSpotTapActive = false
        }
        .animation(.smooth(duration: 0.25), value: showPanel)
        .animation(.smooth(duration: 0.25), value: showStrip)
        .animation(.smooth(duration: 0.22), value: showHistogram)
    }

    private func syncCanvasTapStates() {
        model.isBokehFocusTapActive = showPanel && tab == .portraitOptics && portraitOpticsTab == .bokeh
        if !showPanel || tab != .portraitOptics || portraitOpticsTab != .portrait {
            model.isBlemishSpotTapActive = false
        }
    }

    private var rightInset: CGFloat { showPanel ? 352 : 0 }

    private var topBar: some View {
        let indexBadge: String = {
            guard let i = model.currentIndex else { return "" }
            let base = "\(i + 1)/\(model.photos.count)"
            return model.currentPhoto?.source.isRaw == true ? "\(base) · RAW" : base
        }()

        return GlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                OpenMenu()
                GlassIconButton(systemName: "square.grid.2x2") { model.openFullScreenPhotoGrid() }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(model.selectedFilm?.name ?? "CXO FilmPack")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("\(model.look.strength)%")
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                        .monospacedDigit()
                        .fixedSize()
                    if !indexBadge.isEmpty {
                        Text(indexBadge)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize()
                    }
                    if model.renderStatus == .rendering {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 44)
                .glass()
                .layoutPriority(-1)
                Spacer(minLength: 8)
                GlassIconButton(systemName: showStrip ? "rectangle.bottomhalf.inset.filled" : "rectangle") { showStrip.toggle() }
                GlassIconButton(systemName: "crop.rotate", prominent: model.look.hasPerspectiveChanges) { model.enterCompositionMode() }
                CompareButton()
                moreMenu
                GlassIconButton(systemName: "sidebar.right") { showPanel.toggle() }
                GlassIconButton(systemName: "square.and.arrow.up", prominent: true) { model.sheet = .export }
            }
        }
    }

    private var moreMenu: some View {
        @Bindable var m = model
        return Menu {
            if let currentID = model.currentID {
                Menu("复制设置", systemImage: "doc.on.doc") {
                    Button("复制全部设置") { model.copySettings(from: currentID, modules: .all) }
                    Divider()
                    Button("仅复制胶片与强度") { model.copySettings(from: currentID, modules: .film) }
                    Button("仅复制颗粒") { model.copySettings(from: currentID, modules: .grain) }
                    Button("仅复制调色与边缘") { model.copySettings(from: currentID, modules: .adjustAndEdge) }
                    Button("仅复制装裱") { model.copySettings(from: currentID, modules: .watermark) }
                }

                if let clip = model.clipboard {
                    Menu("粘贴：\(clip.modules.label)", systemImage: "doc.on.clipboard") {
                        Button("粘贴到当前照片") { model.pasteSettings(to: currentID) }
                        if !model.selection.isEmpty {
                            Button("粘贴到所选（\(model.selection.count) 张）") {
                                model.pasteToSelected(model.selection)
                            }
                        }
                        if model.photos.count > 1 {
                            Button("粘贴到全部（\(model.photos.count) 张）") {
                                model.pasteToAll()
                            }
                        }
                    }
                }

                if model.photos.count > 1 {
                    Menu("同步当前到全部照片", systemImage: "arrow.triangle.2.circlepath") {
                        Button("同步全部设置") { model.syncAll(from: currentID, modules: .all) }
                        Divider()
                        Button("仅同步胶片与强度") { model.syncAll(from: currentID, modules: .film) }
                        Button("仅同步颗粒") { model.syncAll(from: currentID, modules: .grain) }
                        Button("仅同步调色与边缘") { model.syncAll(from: currentID, modules: .adjustAndEdge) }
                        Button("仅同步装裱") { model.syncAll(from: currentID, modules: .watermark) }
                    }
                }

                if let batch = model.lastBatch {
                    Button("撤销：\(batch.text)", systemImage: "arrow.uturn.backward") {
                        model.undoLastBatch()
                    }
                }
            }

            Divider()

            if model.currentPhoto?.source.isIndigoDNG == true {
                Picker("Indigo 色彩", selection: $m.indigoColorMode) {
                    ForEach(IndigoColorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }

            Toggle(isOn: $m.alwaysShowHistogram) {
                Label("常驻 RGB 直方图", systemImage: "chart.bar.xaxis")
            }

            Divider()

            Button("胶片索引图", systemImage: "rectangle.split.3x1") {
                model.sheet = .contactSheet
            }
            Button("设置", systemImage: "gearshape") {
                model.sheet = .settings
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .glass(in: Circle(), interactive: true)
    }

    private var filmInspectorHeader: some View {
        let film = model.selectedFilm
        let isFavorite = film.map { model.favorites.contains($0.id) } ?? false
        return VStack(spacing: 8) {
            if let film {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(film.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if !film.category.isEmpty {
                            Text(film.category).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        model.toggleFavorite(film)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: isFavorite ? "star.fill" : "star")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isFavorite ? Color.accentColor : Color.primary)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.1), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            CompactParamSlider(
                title: "胶片强度",
                value: model.intBinding(\.strength),
                range: 0...200,
                defaultValue: 100,
                format: { "\(Int($0.rounded()))%" }
            )
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch tab {
            case .films:
                filmInspectorHeader
                GlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(FilmSubTab.allCases) { sub in
                            let selected = (filmSubTab == sub)
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { filmSubTab = sub }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Text(sub.rawValue)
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
                switch filmSubTab {
                case .library:
                    FilmLibraryView(columns: 2)
                case .grain:
                    ScrollView {
                        GrainView().padding(.bottom, 12)
                    }
                    .scrollIndicators(.hidden)
                case .edge:
                    ScrollView {
                        EdgeView().padding(.bottom, 12)
                    }
                    .scrollIndicators(.hidden)
                }
            case .tone:
                ScrollView {
                    VStack(spacing: 12) {
                        LightSection()
                        ColorSection()
                    }
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)
            case .portraitOptics:
                GlassGroup(spacing: 4) {
                    HStack(spacing: 4) {
                        ForEach(PortraitOpticsSubTab.allCases) { sub in
                            let selected = (portraitOpticsTab == sub)
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { portraitOpticsTab = sub }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Text(sub.rawValue)
                                    .font(.caption2.weight(selected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .foregroundStyle(selected ? Color.black : Color.primary)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glass(in: Capsule(), interactive: true, tint: selected ? Color.accentColor : nil)
                        }
                    }
                }
                ScrollView {
                    Group {
                        switch portraitOpticsTab {
                        case .portrait:
                            PortraitSection()
                        case .bokeh:
                            BokehSection()
                        case .denoise:
                            DenoiseSection()
                        case .superRes:
                            SuperResSection()
                        }
                    }
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)
            case .framing:
                CXOWatermarkPanel(isPadSidebar: true)
            case .photos:
                PhotoGridPanel(
                    minTile: 88,
                    onExpand: { model.openFullScreenPhotoGrid(preserveSelection: true) }
                ) {
                    tab = .films
                    model.clearSelection()
                }
            }
        }
        .padding(14)
        .frame(width: 340)
        .frame(maxHeight: .infinity)
        .glass(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
    }
}
