import SwiftUI

struct PhoneLayout: View {
    @Environment(EditorModel.self) private var model
    @State private var activeModule: PhoneModule? = nil
    @State private var showPhotoStrip = false
    @State private var sliderFocus = PhoneSliderFocusCoordinator()

    private var showHistogram: Bool {
        model.alwaysShowHistogram || activeModule == .adjust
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
        let isSliding = sliderFocus.isActive

        GeometryReader { geo in
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: false, breathingRoom: 6)
            let bottomPad = LayoutSafeClearance.bottom(safeAreaBottom: geo.safeAreaInsets.bottom, isPad: false, defaultPadding: 6)

            ZStack {
                PhotoCanvas(
                    originalBadgeAlignment: .topTrailing,
                    originalBadgeTopPadding: topPad + (showPhotoStrip ? 124 : 52)
                )

                VStack(spacing: 0) {
                    topBar
                        .padding(.top, topPad)
                        .hideWhileSliding(isSliding)

                    if showPhotoStrip {
                        PhotoStrip(height: 52)
                            .padding(8)
                            .glass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .padding(.top, 8)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .hideWhileSliding(isSliding)
                    }

                    HStack(alignment: .top, spacing: 8) {
                        if showHistogram {
                            HistogramOverlay(image: histogramImage, sampleKey: histogramKey)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 8)
                    .hideWhileSliding(isSliding)

                    if model.importProgress != nil || !suppressMessageToast {
                        MessageToast()
                            .padding(.top, 6)
                            .hideWhileSliding(isSliding)
                    }

                    Spacer(minLength: 0)

                    RenderStatusBar()
                        .padding(.bottom, 8)
                        .hideWhileSliding(isSliding)

                    PhoneWorkbench(activeModule: $activeModule)
                        .environment(\.phoneSliderFocus, sliderFocus)
                        .padding(.bottom, bottomPad)
                }
                .padding(.horizontal, 12)
            }
        }
        .animation(.smooth(duration: 0.22), value: showPhotoStrip)
        .animation(.smooth(duration: 0.22), value: showHistogram)
        .onChange(of: activeModule) { _, _ in
            sliderFocus.activeID = nil
        }
        .onDisappear {
            sliderFocus.activeID = nil
        }
    }

    // MARK: - Compact Single-Row Top Bar

    private var topBar: some View {
        GlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                OpenMenu(size: 38)

                titlePill

                GlassIconButton(systemName: "crop.rotate", active: model.look.hasPerspectiveChanges, size: 38) {
                    activeModule = nil
                    model.enterCompositionMode()
                }

                CompareButton(size: 38)

                moreMenu

                GlassIconButton(systemName: "square.and.arrow.up", prominent: true, size: 38) {
                    model.sheet = .export
                }
            }
        }
    }

    private var titlePill: some View {
        let indexText: String = {
            guard let i = model.currentIndex else { return "" }
            let base = "\(i + 1)/\(model.photos.count)"
            if model.currentPhoto?.source.isRaw == true {
                return "\(base) · RAW"
            }
            return base
        }()
        let titleText = model.currentPhoto?.name ?? model.selectedFilm?.name ?? "CXO FilmPack"

        return Button {
            showPhotoStrip.toggle()
        } label: {
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if !indexText.isEmpty {
                        Text(indexText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: showPhotoStrip ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: true, tint: showPhotoStrip ? Color.accentColor.opacity(0.22) : nil)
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

                if !model.photos.isEmpty {
                    Button("照片网格 / 多选删除…", systemImage: "square.grid.2x2") {
                        model.openPhotoGrid()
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
            Button("完整胶片库", systemImage: "film.stack") {
                model.sheet = .library
            }
            Button("设置", systemImage: "gearshape") {
                model.sheet = .settings
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 38, height: 38)
                .contentShape(Circle())
        }
        .glass(in: Circle(), interactive: true)
    }
}
