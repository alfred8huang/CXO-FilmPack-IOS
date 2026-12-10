import SwiftUI
import CxoShared

private let workbenchCurveTitles = ["线性", "柔和对比", "强对比", "哑光"]
private let workbenchGrainFormatTitles = ["35mm", "中画幅", "大画幅", "手动"]
private let workbenchEdgePositionTitles = ["全部", "左", "上", "右", "下"]
private let warmGoldDot = Color(red: 0.87, green: 0.74, blue: 0.52)

enum PhoneModule: String, CaseIterable, Identifiable {
    case film = "胶片"
    case grain = "颗粒"
    case adjust = "后处理"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .film: "film.stack"
        case .grain: "circle.dotted"
        case .adjust: "slider.horizontal.3"
        }
    }
}

enum AdjustSubTab: String, CaseIterable, Identifiable {
    case light = "光效"
    case color = "颜色"
    case curve = "曲线"
    case edge = "边缘"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .light: "sun.max"
        case .color: "paintpalette"
        case .curve: "point.topleft.down.to.point.bottomright.curvepath"
        case .edge: "square.dashed"
        }
    }
}

/// Compact status pill between the canvas and the bottom workbench.
struct RenderStatusBar: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            statusPill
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
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在渲染…").font(.caption2.weight(.medium))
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
    @Binding var activeModule: PhoneModule?
    @State private var activeAdjustTab: AdjustSubTab? = .light
    @State private var filmCategory = "全部"
    @State private var confirmResetAll = false

    var body: some View {
        VStack(spacing: 8) {
            if let module = activeModule {
                modulePanel(for: module)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            mainModuleBar
        }
        .animation(.smooth(duration: 0.22), value: activeModule)
        .animation(.smooth(duration: 0.2), value: activeAdjustTab)
        .confirmationDialog("重置调色参数", isPresented: $confirmResetAll, titleVisibility: .visible) {
            Button("重置调色与边缘（光效、颜色、曲线、边缘）", role: .destructive) {
                model.look.resetAdjustments()
                model.message = "已重置调色与边缘"
            }
            Button("重置全部参数（含胶片强度与颗粒）", role: .destructive) {
                model.look = Look()
                model.message = "已重置全部参数"
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Bottom Fixed Module Bar (3 spacious Liquid Glass capsules)

    private var mainModuleBar: some View {
        GlassGroup(spacing: 10) {
            HStack(spacing: 10) {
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
                        HStack(spacing: 6) {
                            Image(systemName: module.icon)
                                .font(.system(size: 14, weight: .semibold))
                            Text(module.rawValue)
                                .font(.subheadline.weight(selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .overlay(alignment: .topTrailing) {
                            if modified {
                                Circle()
                                    .fill(warmGoldDot)
                                    .frame(width: 5, height: 5)
                                    .padding(.top, 8)
                                    .padding(.trailing, 12)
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
        case .film: model.look.strength != 100
        case .grain: model.look.hasGrainChanges
        case .adjust: model.look.hasAnyAdjustChanges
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
    }

    // MARK: - Inline Module Panels

    @ViewBuilder
    private func modulePanel(for module: PhoneModule) -> some View {
        switch module {
        case .film:
            filmInlinePanel
        case .grain:
            grainInlinePanel
        case .adjust:
            adjustDualTierPanel
        }
    }

    // MARK: Film Inline Panel

    private var filmCategories: [String] { ["全部", "收藏"] + (model.runtime?.categories ?? []) }

    private var filteredFilms: [FilmEntry] {
        guard let runtime = model.runtime else { return [] }
        return runtime.films.filter { film in
            switch filmCategory {
            case "全部": return true
            case "收藏": return model.favorites.contains(film.id)
            default: return film.category == filmCategory
            }
        }
    }

    private var filmInlinePanel: some View {
        let selectedFilm = model.selectedFilm
        let isFavorite = selectedFilm.map { model.favorites.contains($0.id) } ?? false
        let filmLabel: String = {
            guard let f = selectedFilm else { return "选择胶片" }
            return f.category.isEmpty ? f.name : "\(f.name) · \(f.category)"
        }()

        return VStack(spacing: 8) {
            collapseHandle

            HStack(spacing: 8) {
                Button { model.sheet = .library } label: {
                    HStack(spacing: 6) {
                        Text(filmLabel)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glass(in: Capsule(), interactive: true)

                Menu {
                    ForEach(filmCategories, id: \.self) { category in
                        Button {
                            filmCategory = category
                        } label: {
                            if filmCategory == category {
                                Label(category, systemImage: "checkmark")
                            } else {
                                Text(category)
                            }
                        }
                    }
                } label: {
                    Image(systemName: filmCategory == "全部" ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(filmCategory == "全部" ? Color.primary : Color.accentColor)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .glass(in: Circle(), interactive: true)

                if let film = selectedFilm {
                    Button {
                        model.toggleFavorite(film)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: isFavorite ? "star.fill" : "star")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isFavorite ? Color.accentColor : Color.primary)
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Circle(), interactive: true)
                }
            }

            if filteredFilms.isEmpty {
                Text(filmCategory == "收藏" ? "点右上角星标或长按卡片可收藏胶片" : "暂无胶片")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: 82)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) {
                            ForEach(filteredFilms) { film in
                                FilmCard(film: film)
                                    .frame(width: 76)
                                    .id(film.id)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .frame(height: 82)
                    .onAppear {
                        if let id = model.selectedFilm?.id { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: model.selectedFilm) { _, film in
                        if let film { withAnimation { proxy.scrollTo(film.id, anchor: .center) } }
                    }
                }
            }

            CompactParamSlider(
                title: "强度",
                value: model.intBinding(\.strength),
                range: 0...200,
                defaultValue: 100,
                format: { "\(Int($0.rounded()))%" }
            )
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    // MARK: Grain Inline Panel

    private var grainInlinePanel: some View {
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

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 8) {
                    if !available {
                        Text("内置颗粒包未找到")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 162)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }


    // MARK: Dual-Tier Adjust Panel (Lightroom-style)

    private var adjustDualTierPanel: some View {
        VStack(spacing: 8) {
            if let tab = activeAdjustTab {
                adjustUpperTier(for: tab)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            adjustSubBar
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
                case .edge:
                    Toggle("", isOn: $m.look.edgeOn)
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

            if tab == .curve {
                curveCapsules
                    .padding(.vertical, 4)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        switch tab {
                        case .light: lightSliders
                        case .color: colorSliders
                        case .edge: edgeControlsBody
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
        .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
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

            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(0..<workbenchCurveTitles.count, id: \.self) { index in
                        let selected = model.look.curve == index
                        Button {
                            model.look.curve = index
                            if index != 0 && !model.look.lightOn {
                                model.look.lightOn = true
                            }
                        } label: {
                            Text(workbenchCurveTitles[index])
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.white : Color.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glass(
                            in: Capsule(),
                            interactive: true,
                            tint: selected ? (lightOn ? Color.accentColor : Color.accentColor.opacity(0.35)) : nil
                        )
                    }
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
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: !disabled)
        .opacity(disabled ? 0.45 : 1)
        .disabled(disabled)
    }

    private func hasChanges(for tab: AdjustSubTab) -> Bool {
        switch tab {
        case .light: model.look.hasLightChanges
        case .color: model.look.hasColorChanges
        case .curve: model.look.hasCurveChanges
        case .edge: model.look.hasEdgeChanges
        }
    }

    private func resetGroup(_ tab: AdjustSubTab) {
        switch tab {
        case .light: model.look.resetLightSliders()
        case .color: model.look.resetColorGroup()
        case .curve: model.look.resetCurve()
        case .edge: model.look.resetEdge()
        }
    }
}
