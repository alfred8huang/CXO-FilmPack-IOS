import SwiftUI

struct FilmCard: View {
    @Environment(EditorModel.self) private var model
    let film: FilmEntry
    var showBrand: Bool = true
    @State private var thumb: UIImage?
    @State private var loadedPhotoToken = -1
    var showDetail: (FilmEntry) -> Void = { _ in }

    private var selected: Bool { model.selectedFilm?.id == film.id }
    private var indigoTaskKey: String {
        model.currentPhoto?.source.isIndigoDNG == true
            ? "\(model.indigoModeVersion)-\(model.indigoColorMode.rawValue)"
            : "std"
    }

    var body: some View {
        Button { model.select(film) } label: {
            VStack(spacing: 4) {
                Color.white.opacity(0.06)
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        if let thumb {
                            Image(uiImage: thumb).resizable().scaledToFill()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2.5)
                    )
                    .overlay(alignment: .topTrailing) {
                        if model.favorites.contains(film.id) {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).padding(5)
                        }
                    }

                VStack(spacing: 1) {
                    if showBrand {
                        Text(film.brand)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(film.shortName)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.accentColor : Color.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .top)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(model.favorites.contains(film.id) ? "取消收藏" : "收藏",
                   systemImage: model.favorites.contains(film.id) ? "star.slash" : "star") { model.toggleFavorite(film) }
            Button("胶片详情", systemImage: "info.circle") { showDetail(film) }
        }
        .task(id: "\(model.photoToken)-\(model.backgroundWorkResumeToken)-\(indigoTaskKey)") {
            let currentToken = model.photoToken
            if let cached = model.cachedThumbnail(for: film) {
                thumb = cached
                loadedPhotoToken = currentToken
                return
            }
            if loadedPhotoToken != currentToken {
                thumb = nil
            }
            let image = await model.thumbnail(for: film)
            if !Task.isCancelled, let image {
                thumb = image
                loadedPhotoToken = currentToken
            }
        }
    }
}

struct FilmDetailView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let film: FilmEntry

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(film.name).font(.title2.weight(.bold))
                    if let d = model.description(for: film) {
                        let rows: [(String, String?)] = [("厂商", d.manufacturer), ("类型", d.type), ("发布", d.introduced), ("停产", d.discontinued)]
                        ForEach(rows.filter { ($0.1 ?? "").isEmpty == false }, id: \.0) { row in
                            HStack { Text(row.0).foregroundStyle(.secondary); Spacer(); Text(row.1 ?? "") }.font(.subheadline)
                        }
                        if let text = d.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                            Text(text).font(.body).padding(.top, 6)
                        }
                    } else {
                        Text("暂无介绍").foregroundStyle(.secondary)
                    }
                    if film.experimental { Text("实验性胶片").font(.footnote).foregroundStyle(.orange) }
                }
                .padding()
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

enum FilmGroupMode: String, CaseIterable, Identifiable {
    case brand = "按品牌"
    case category = "按类型"
    var id: String { rawValue }
}

/// Renders brand logos from Assets.xcassets (with automatic dark/active variants and graceful text fallback).
/// Adding `BrandLogo_<Brand>.imageset` (and optional `BrandLogo_<Brand>_Dark.imageset`) in Assets.xcassets
/// automatically enables logos for additional film brands without code changes.
struct FilmBrandBadge: View {
    enum Style { case pill, sectionHeader }

    let brand: String
    var style: Style = .pill
    var isActive: Bool = false

    private var logoHeight: CGFloat {
        style == .sectionHeader ? 24 : 22
    }

    var body: some View {
        switch brand {
        case "Fujifilm":
            let asset = isActive ? "BrandLogo_Fujifilm" : "BrandLogo_Fujifilm_Dark"
            if UIImage(named: asset) != nil {
                Image(asset)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: logoHeight)
            } else {
                fallbackLabel
            }
        case "Kodak":
            HStack(spacing: style == .sectionHeader ? 7 : 6) {
                if UIImage(named: "BrandLogo_KodakIcon") != nil {
                    Image("BrandLogo_KodakIcon")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(height: logoHeight + 4)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                if !isActive, UIImage(named: "BrandLogo_KodakWord") != nil {
                    Image("BrandLogo_KodakWord")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(height: logoHeight - 2)
                } else {
                    fallbackLabel
                }
            }
        case "电影风格":
            HStack(spacing: 5) {
                Image(systemName: "film")
                    .font(.system(size: style == .sectionHeader ? 14 : 13, weight: .semibold))
                fallbackLabel
            }
        case "收藏":
            HStack(spacing: 4) {
                Image(systemName: "star.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isActive ? Color.black : Color.yellow)
                fallbackLabel
            }
        default:
            let preferredAsset = isActive ? "BrandLogo_\(brand)" : "BrandLogo_\(brand)_Dark"
            let resolvedAsset = UIImage(named: preferredAsset) != nil ? preferredAsset : "BrandLogo_\(brand)"
            if UIImage(named: resolvedAsset) != nil {
                Image(resolvedAsset)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: logoHeight)
            } else {
                fallbackLabel
            }
        }
    }

    private var fallbackLabel: some View {
        Text(brand)
            .font(style == .sectionHeader ? .subheadline.weight(.bold) : .system(size: 14, weight: .semibold))
            .foregroundStyle(isActive ? Color.black : (style == .sectionHeader ? Color.secondary : Color.primary))
    }
}

/// Searchable, brand-first (or type-grouped) film library grid.
struct FilmLibraryView: View {
    @Environment(EditorModel.self) private var model
    @State private var query = ""
    @State private var groupMode: FilmGroupMode = .brand
    @State private var selectedFilter = "全部"
    @State private var detail: FilmEntry?
    var columns: Int = 2

    private var filterOptions: [String] {
        let base = ["全部", "收藏"]
        switch groupMode {
        case .brand: return base + (model.runtime?.brands ?? [])
        case .category: return base + (model.runtime?.categories ?? [])
        }
    }

    private var filtered: [FilmEntry] {
        guard let runtime = model.runtime else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return runtime.films.filter { film in
            switch selectedFilter {
            case "全部": break
            case "收藏": if !model.favorites.contains(film.id) { return false }
            default:
                let key = (groupMode == .brand) ? film.brand : film.category
                if key != selectedFilter { return false }
            }
            return q.isEmpty
                || film.name.lowercased().contains(q)
                || film.brand.lowercased().contains(q)
                || film.category.lowercased().contains(q)
                || film.token.lowercased().contains(q)
        }
    }

    private var groupedSections: [(title: String, films: [FilmEntry])] {
        let items = filtered
        let order = (groupMode == .brand) ? (model.runtime?.brands ?? []) : (model.runtime?.categories ?? [])
        var buckets: [String: [FilmEntry]] = [:]
        for film in items {
            let key = (groupMode == .brand) ? film.brand : film.category
            buckets[key, default: []].append(film)
        }
        return order.compactMap { key in
            guard let list = buckets[key], !list.isEmpty else { return nil }
            return (title: key, films: list)
        }
    }

    private var showGrouped: Bool {
        selectedFilter == "全部" && query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索胶片或品牌", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(Color.white.opacity(0.09), in: Capsule())

                Menu {
                    Picker("分组方式", selection: $groupMode) {
                        ForEach(FilmGroupMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(groupMode == .brand ? "品牌" : "类型")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(Color.white.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                }
            }
            .onChange(of: groupMode) { _, _ in
                selectedFilter = "全部"
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(filterOptions, id: \.self) { option in
                        let active = selectedFilter == option
                        Button { selectedFilter = option } label: {
                            Group {
                                if groupMode == .brand || option == "收藏" {
                                    FilmBrandBadge(brand: option, style: .pill, isActive: active)
                                } else {
                                    Text(option)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(active ? Color.black : Color.primary)
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(minWidth: 56, minHeight: 44)
                            .background(active ? Color.accentColor : Color.white.opacity(0.09), in: Capsule())
                            .overlay(
                                Capsule().stroke(active ? Color.clear : Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            ScrollView {
                if filtered.isEmpty {
                    Text(selectedFilter == "收藏" ? "长按胶片可以收藏" : "没有匹配的胶片")
                        .foregroundStyle(.secondary).padding(.top, 40)
                } else if showGrouped {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(groupedSections, id: \.title) { section in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    if groupMode == .brand {
                                        FilmBrandBadge(brand: section.title, style: .sectionHeader, isActive: false)
                                    } else {
                                        Text(section.title)
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("\(section.films.count)")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary.opacity(0.75))
                                }
                                .padding(.horizontal, 2)
                                .padding(.vertical, 2)

                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 12) {
                                    ForEach(section.films) { film in
                                        FilmCard(film: film, showBrand: groupMode != .brand, showDetail: { detail = $0 })
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 8)
                } else {
                    let hideBrand = (groupMode == .brand && selectedFilter != "全部" && selectedFilter != "收藏")
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 12) {
                        ForEach(filtered) { film in
                            FilmCard(film: film, showBrand: !hideBrand, showDetail: { detail = $0 })
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .sheet(item: $detail) { [model] film in
            FilmDetailView(film: film).environment(model)
        }
    }
}

/// Horizontal quick-switch strip.
struct FilmStrip: View {
    @Environment(EditorModel.self) private var model
    var cardWidth: CGFloat = 94

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(model.runtime?.films ?? []) { film in
                        FilmCard(film: film).frame(width: cardWidth).id(film.id)
                    }
                }
                .padding(.horizontal, 4)
            }
            // A horizontal ScrollView is greedy vertically; pin it to one row of cards.
            .frame(height: cardWidth * 0.75 + 46)
            .onChange(of: model.selectedFilm) { _, film in
                if let film { withAnimation { proxy.scrollTo(film.id, anchor: .center) } }
            }
        }
    }
}

/// Lightroom-style strip of every open photograph (shows each photo with its own look).
struct PhotoStrip: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    var height: CGFloat = 72
    var cornerRadius: CGFloat = 12

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    if !model.photos.isEmpty {
                        Button { model.openPhotoGrid(inPanel: sizeClass == .regular) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: "square.grid.2x2").font(.title3.weight(.semibold))
                                Text("网格").font(.caption2)
                            }
                            .frame(width: height, height: height)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(model.photos) { photo in
                        PhotoThumb(photo: photo, height: height, cornerRadius: cornerRadius).id(photo.id)
                    }
                    Button { model.showPhotoPicker = true } label: {
                        Image(systemName: "plus").font(.title3.weight(.semibold))
                            .frame(width: height, height: height)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }
            .frame(height: height)
            .onChange(of: model.currentID) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }
}

struct PhotoThumb: View {
    @Environment(EditorModel.self) private var model
    let photo: Photo
    let height: CGFloat
    var cornerRadius: CGFloat = 12
    @State private var confirmRemove = false

    var body: some View {
        let selected = model.currentID == photo.id
        Button { model.selectPhoto(photo.id) } label: {
            Color.white.opacity(0.06)
                .frame(width: height * 4 / 3, height: height)
                .overlay {
                    if let image = photo.stripImage ?? photo.originalThumb ?? photo.placeholder {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else if case .failed = photo.phase {
                        Image(systemName: "exclamationmark.triangle")
                    } else {
                        ProgressView()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2.5)
                )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("复制设置", systemImage: "doc.on.doc") { model.copySettings(from: photo.id) }
            Button("粘贴设置", systemImage: "doc.on.clipboard") { model.pasteSettings(to: photo.id) }
                .disabled(model.clipboard == nil)
            if model.photos.count > 1 {
                Button("同步到所有照片", systemImage: "arrow.triangle.2.circlepath") { model.syncAll(from: photo.id) }
            }
            Button("移除", systemImage: "trash", role: .destructive) { confirmRemove = true }
        }
        .confirmationDialog("移除这张照片？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("移除", role: .destructive) { model.removePhoto(photo.id) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这张照片的胶片和调整会丢失，原文件不会被删除。")
        }
    }
}


/// Full-screen Apple Photos-style large photo grid (iPad & iPhone) with 3-step tile zoom,
/// pinch-to-zoom, browse-to-open, one-by-one selection, swipe-select, and floating Liquid Glass bars.
struct PhotoGridView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss

    private enum Kind: String, CaseIterable, Identifiable {
        case all = "全部", raw = "RAW", adjusted = "已调整"
        var id: String { rawValue }
    }
    private enum DragMode { case idle, ignored, select, deselect }
    private enum GridZoom: Int, CaseIterable {
        case compact = 0
        case standard = 1
        case large = 2

        var label: String {
            switch self {
            case .compact: "紧凑"
            case .standard: "标准"
            case .large: "大图"
            }
        }
    }

    @State private var kind: Kind = .all
    @State private var filmFilter: String?
    @State private var zoom: GridZoom = .standard
    @State private var isSelecting = false
    @State private var isSwipeSelecting = false
    @State private var tileFrames: [UUID: CGRect] = [:]
    @State private var dragMode: DragMode = .idle
    @State private var confirmDeleteSelected = false
    @State private var didStepPinch = false

    private var isPad: Bool { sizeClass == .regular }

    private var gridColumns: [GridItem] {
        if isPad {
            switch zoom {
            case .compact:  return [GridItem(.adaptive(minimum: 116, maximum: 150), spacing: 3)]
            case .standard: return [GridItem(.adaptive(minimum: 172, maximum: 224), spacing: 4)]
            case .large:    return [GridItem(.adaptive(minimum: 256, maximum: 340), spacing: 6)]
            }
        } else {
            switch zoom {
            case .compact:  return Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)
            case .standard: return Array(repeating: GridItem(.flexible(), spacing: 2.5), count: 3)
            case .large:    return Array(repeating: GridItem(.flexible(), spacing: 4), count: 2)
            }
        }
    }

    private var gridSpacing: CGFloat {
        if isPad {
            return zoom == .large ? 6 : (zoom == .standard ? 4 : 3)
        }
        return zoom == .large ? 4 : (zoom == .standard ? 2.5 : 2)
    }

    private var tileCornerRadius: CGFloat {
        if isPad { return zoom == .large ? 12 : 8 }
        return zoom == .large ? 8 : 3
    }

    private var visible: [Photo] {
        model.photos.filter { photo in
            switch kind {
            case .all: break
            case .raw: if !photo.source.isRaw { return false }
            case .adjusted: if photo.look == Look() { return false }
            }
            if let filmFilter, photo.filmID != filmFilter { return false }
            return true
        }
    }

    private var filmNamesByID: [String: String] {
        guard let films = model.runtime?.films else { return [:] }
        var map: [String: String] = [:]
        map.reserveCapacity(films.count)
        for film in films { map[film.id] = film.name }
        return map
    }

    private var filmOptions: [(id: String, name: String)] {
        let names = filmNamesByID
        var seen = Set<String>(), out: [(id: String, name: String)] = []
        for photo in model.photos where seen.insert(photo.filmID).inserted {
            if let name = names[photo.filmID] { out.append((photo.filmID, name)) }
        }
        return out
    }

    private var swipeSelect: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("fullPhotoGrid"))
            .onChanged { value in
                if dragMode == .idle {
                    guard let start = tile(at: value.startLocation) ?? tile(at: value.location) else {
                        dragMode = .ignored
                        return
                    }
                    dragMode = model.selection.contains(start) ? .deselect : .select
                    apply(start)
                }
                if let id = tile(at: value.location) { apply(id) }
            }
            .onEnded { _ in dragMode = .idle }
    }

    private var pinchZoom: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard !didStepPinch else { return }
                if value.magnification > 1.22, let next = GridZoom(rawValue: zoom.rawValue + 1) {
                    didStepPinch = true
                    withAnimation(.snappy(duration: 0.22)) { zoom = next }
                    UISelectionFeedbackGenerator().selectionChanged()
                } else if value.magnification < 0.8, let prev = GridZoom(rawValue: zoom.rawValue - 1) {
                    didStepPinch = true
                    withAnimation(.snappy(duration: 0.22)) { zoom = prev }
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            }
            .onEnded { _ in didStepPinch = false }
    }

    private func tile(at point: CGPoint) -> UUID? {
        tileFrames.first { $0.value.contains(point) }?.key
    }

    private func apply(_ id: UUID) {
        switch dragMode {
        case .select:
            if model.selection.insert(id).inserted { UISelectionFeedbackGenerator().selectionChanged() }
        case .deselect:
            if model.selection.remove(id) != nil { UISelectionFeedbackGenerator().selectionChanged() }
        default: break
        }
    }

    private func setSwipeSelecting(_ enabled: Bool) {
        isSwipeSelecting = enabled
        if !enabled {
            tileFrames.removeAll()
            dragMode = .idle
        }
    }

    private func closeGrid() {
        setSwipeSelecting(false)
        if model.isPhotoGridMode {
            model.closePhotoGrid()
        } else {
            dismiss()
        }
    }

    var body: some View {
        let items = visible
        let names = filmNamesByID
        let selection = model.selection
        let currentID = model.currentID

        GeometryReader { geo in
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: isPad, breathingRoom: 8)
            let bottomPad = LayoutSafeClearance.bottom(safeAreaBottom: geo.safeAreaInsets.bottom, isPad: isPad, defaultPadding: 10)

            ZStack {
                Color.black.ignoresSafeArea()

                ScrollView {
                    if items.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("没有符合条件的照片")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, topPad + 110)
                    } else {
                        gridContent(items: items, filmNames: names, selection: selection, currentID: currentID)
                            .padding(.horizontal, isPad ? 12 : (zoom == .large ? 4 : 0))
                            .padding(.top, topPad + 62)
                            .padding(.bottom, bottomPad + (isSelecting ? 96 : 24))
                    }
                }
                .scrollDisabled(isSwipeSelecting)
                .simultaneousGesture(isSwipeSelecting ? nil : pinchZoom)

                VStack(spacing: 0) {
                    topBar(visible: items)
                        .padding(.top, topPad)
                        .padding(.horizontal, isPad ? 16 : 12)

                    feedback
                        .padding(.top, 8)

                    Spacer(minLength: 0)

                    if isSelecting {
                        bottomActionBar
                            .padding(.horizontal, isPad ? 20 : 12)
                            .padding(.bottom, bottomPad)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        }
        .onAppear {
            if !model.selection.isEmpty { isSelecting = true }
        }
        .onChange(of: items.isEmpty) { _, empty in
            if empty && isSwipeSelecting { setSwipeSelecting(false) }
        }
        .onDisappear {
            setSwipeSelecting(false)
        }
        .animation(.smooth(duration: 0.22), value: isSelecting)
        .confirmationDialog(
            "移除所选 \(model.selection.count) 张照片？",
            isPresented: $confirmDeleteSelected,
            titleVisibility: .visible
        ) {
            Button("移除 \(model.selection.count) 张照片", role: .destructive) {
                let toRemove = model.selection
                model.removePhotos(toRemove)
                if model.photos.isEmpty {
                    closeGrid()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所选照片的胶片和调色记录会从图库移除，相册原文件不会被删除。")
        }
    }

    @ViewBuilder
    private func gridContent(items: [Photo], filmNames: [String: String], selection: Set<UUID>, currentID: UUID?) -> some View {
        let showFilmLabel = isPad ? (zoom != .compact) : (zoom == .large)
        let baseGrid = LazyVGrid(columns: gridColumns, spacing: gridSpacing) {
            ForEach(items) { photo in
                PhotoGridTile(
                    photo: photo,
                    picked: selection.contains(photo.id),
                    isCurrent: currentID == photo.id,
                    filmName: showFilmLabel ? filmNames[photo.filmID] : nil,
                    trackFrame: isSwipeSelecting,
                    cornerRadius: tileCornerRadius,
                    isSelecting: isSelecting,
                    onTapPhoto: {
                        if isSelecting {
                            model.toggleSelection(photo.id)
                            UISelectionFeedbackGenerator().selectionChanged()
                        } else {
                            model.selectPhoto(photo.id)
                            closeGrid()
                        }
                    },
                    onTapCheckmark: {
                        if !isSelecting { isSelecting = true }
                        model.toggleSelection(photo.id)
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                )
            }
        }

        if isSwipeSelecting {
            baseGrid
                .coordinateSpace(name: "fullPhotoGrid")
                .onPreferenceChange(TileFrameKey.self) { tileFrames = $0 }
                .highPriorityGesture(swipeSelect)
        } else {
            baseGrid
        }
    }

    private func topBar(visible: [Photo]) -> some View {
        let ids = Set(visible.map(\.id))
        let allVisible = !ids.isEmpty && ids.isSubset(of: model.selection)
        let hasActiveFilter = kind != .all || filmFilter != nil
        let btnSize: CGFloat = isPad ? 42 : 38

        return GlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button { closeGrid() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: isPad ? 15 : 14, weight: .semibold))
                        Text(isPad ? "返回编辑" : "返回")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, isPad ? 14 : 11)
                    .frame(height: btnSize)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glass(in: Capsule(), interactive: true)

                HStack(spacing: 6) {
                    Text(isSelecting ? "已选 \(model.selection.count)" : "图库 · \(visible.count)")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                    if hasActiveFilter {
                        Text(filmFilter.flatMap { id in filmOptions.first { $0.id == id }?.name } ?? kind.rawValue)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 13)
                .frame(height: btnSize)
                .glass()

                Spacer(minLength: 4)

                // Zoom out / zoom in tile size
                HStack(spacing: 2) {
                    Button {
                        if let prev = GridZoom(rawValue: zoom.rawValue - 1) {
                            withAnimation(.snappy(duration: 0.22)) { zoom = prev }
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: btnSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(zoom == .compact)
                    .opacity(zoom == .compact ? 0.35 : 1)

                    Button {
                        if let next = GridZoom(rawValue: zoom.rawValue + 1) {
                            withAnimation(.snappy(duration: 0.22)) { zoom = next }
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: btnSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(zoom == .large)
                    .opacity(zoom == .large ? 0.35 : 1)
                }
                .padding(.horizontal, 4)
                .glass(in: Capsule(), interactive: true)

                // Filter menu
                Menu {
                    Picker("筛选类型", selection: $kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if filmOptions.count > 1 {
                        Divider()
                        Menu("按胶片筛选") {
                            Button {
                                filmFilter = nil
                            } label: {
                                Label("全部胶片", systemImage: filmFilter == nil ? "checkmark" : "")
                            }
                            ForEach(filmOptions, id: \.id) { option in
                                Button {
                                    filmFilter = option.id
                                } label: {
                                    Label(option.name, systemImage: filmFilter == option.id ? "checkmark" : "")
                                }
                            }
                        }
                    }
                    if hasActiveFilter {
                        Divider()
                        Button("清除筛选", systemImage: "xmark.circle") {
                            kind = .all
                            filmFilter = nil
                        }
                    }
                } label: {
                    Image(systemName: hasActiveFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(hasActiveFilter ? Color.accentColor : Color.primary)
                        .frame(width: btnSize, height: btnSize)
                        .contentShape(Circle())
                }
                .glass(in: Circle(), interactive: true)

                if isSelecting {
                    Button {
                        setSwipeSelecting(!isSwipeSelecting)
                    } label: {
                        Text(isSwipeSelecting ? "退出划选" : "划选")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(isSwipeSelecting ? Color.black : Color.primary)
                            .padding(.horizontal, 11)
                            .frame(height: btnSize)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Capsule(), interactive: true, tint: isSwipeSelecting ? Color.accentColor : nil)
                    .disabled(ids.isEmpty)

                    Button {
                        if allVisible { model.selection.subtract(ids) } else { model.selection.formUnion(ids) }
                    } label: {
                        Text(allVisible ? "全不选" : "全选")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 11)
                            .frame(height: btnSize)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Capsule(), interactive: true)
                    .disabled(ids.isEmpty)

                    Button {
                        setSwipeSelecting(false)
                        model.clearSelection()
                        isSelecting = false
                    } label: {
                        Text("取消")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(height: btnSize)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Capsule(), interactive: true)
                } else {
                    Button {
                        isSelecting = true
                    } label: {
                        Text("选择")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(height: btnSize)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glass(in: Capsule(), interactive: true)
                    .disabled(ids.isEmpty)

                    OpenMenu(size: btnSize)
                }
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        if let batch = model.lastBatch {
            HStack(spacing: 12) {
                Text(batch.text).font(.footnote.weight(.medium))
                Button("撤销") { model.undoLastBatch() }.font(.footnote.weight(.bold))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .glass()
        } else {
            MessageToast()
        }
    }

    private func barButton(title: String, systemName: String, tint: Color? = nil, destructive: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let fg: Color = destructive ? .red : (tint != nil ? .black : .primary)
        let bg: Color = destructive
            ? Color.red.opacity(enabled ? 0.2 : 0.08)
            : (tint ?? Color.white.opacity(0.1))
        return Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(fg)
            .padding(.horizontal, isPad ? 14 : 11)
            .frame(height: 38)
            .background(bg, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.38)
    }

    private var bottomActionBar: some View {
        let targets = model.selection.filter { $0 != model.currentID }.count
        let selectedCount = model.selection.count
        let canSync = targets > 0
        let canPaste = model.clipboard != nil && selectedCount > 0
        let canExport = selectedCount > 0
        let canDelete = selectedCount > 0

        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    barButton(
                        title: canSync ? "应用当前（\(targets)）" : "应用当前",
                        systemName: "arrow.triangle.2.circlepath",
                        tint: canSync ? Color.accentColor : nil,
                        enabled: canSync
                    ) {
                        model.applyCurrent(toSelected: model.selection)
                    }

                    if model.clipboard != nil {
                        barButton(title: "粘贴", systemName: "doc.on.clipboard", enabled: canPaste) {
                            model.pasteToSelected(model.selection)
                        }
                    }

                    barButton(title: "导出", systemName: "square.and.arrow.up", enabled: canExport) {
                        model.sheet = .export
                    }

                    if model.photos.count > 1 {
                        barButton(title: "索引图", systemName: "rectangle.split.3x1") {
                            model.sheet = .contactSheet
                        }
                    }
                }
            }

            barButton(
                title: selectedCount > 0 ? "删除（\(selectedCount)）" : "删除",
                systemName: "trash",
                destructive: true,
                enabled: canDelete
            ) {
                confirmDeleteSelected = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .glass(in: Capsule())
        .frame(maxWidth: isPad ? 760 : .infinity)
    }
}

/// Compact side-panel photo grid (iPad inspector tab), with an expand button to open the full-screen large grid.
struct PhotoGridPanel: View {
    @Environment(EditorModel.self) private var model
    var minTile: CGFloat = 88
    var onExpand: (() -> Void)? = nil
    let onClose: () -> Void

    private enum Kind: String, CaseIterable, Identifiable {
        case all = "全部", raw = "RAW", adjusted = "已调整"
        var id: String { rawValue }
    }
    private enum DragMode { case idle, ignored, select, deselect }

    @State private var kind: Kind = .all
    @State private var filmFilter: String?
    @State private var isSwipeSelecting = false
    @State private var tileFrames: [UUID: CGRect] = [:]
    @State private var dragMode: DragMode = .idle
    @State private var confirmDeleteSelected = false

    private var visible: [Photo] {
        model.photos.filter { photo in
            switch kind {
            case .all: break
            case .raw: if !photo.source.isRaw { return false }
            case .adjusted: if photo.look == Look() { return false }
            }
            if let filmFilter, photo.filmID != filmFilter { return false }
            return true
        }
    }

    private var filmNamesByID: [String: String] {
        guard let films = model.runtime?.films else { return [:] }
        var map: [String: String] = [:]
        map.reserveCapacity(films.count)
        for film in films { map[film.id] = film.name }
        return map
    }

    private var filmOptions: [(id: String, name: String)] {
        let names = filmNamesByID
        var seen = Set<String>(), out: [(id: String, name: String)] = []
        for photo in model.photos where seen.insert(photo.filmID).inserted {
            if let name = names[photo.filmID] { out.append((photo.filmID, name)) }
        }
        return out
    }

    /// Active only in explicit swipe-select mode (scrolling is locked while active), so dragging
    /// across tiles in any direction selects or deselects without competing with ScrollView pan gestures.
    private var swipeSelect: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("photoGrid"))
            .onChanged { value in
                if dragMode == .idle {
                    guard let start = tile(at: value.startLocation) ?? tile(at: value.location) else {
                        dragMode = .ignored
                        return
                    }
                    dragMode = model.selection.contains(start) ? .deselect : .select
                    apply(start)
                }
                if let id = tile(at: value.location) { apply(id) }
            }
            .onEnded { _ in dragMode = .idle }
    }

    private func tile(at point: CGPoint) -> UUID? {
        tileFrames.first { $0.value.contains(point) }?.key
    }

    private func apply(_ id: UUID) {
        switch dragMode {
        case .select:
            if model.selection.insert(id).inserted { UISelectionFeedbackGenerator().selectionChanged() }
        case .deselect:
            if model.selection.remove(id) != nil { UISelectionFeedbackGenerator().selectionChanged() }
        default: break
        }
    }

    private func setSwipeSelecting(_ enabled: Bool) {
        isSwipeSelecting = enabled
        if !enabled {
            tileFrames.removeAll()
            dragMode = .idle
        }
    }

    var body: some View {
        let items = visible
        let names = filmNamesByID
        let selection = model.selection
        let currentID = model.currentID
        return VStack(spacing: 10) {
            header(visible: items)
            filters
            ScrollView {
                if items.isEmpty {
                    Text("没有符合的照片").font(.footnote).foregroundStyle(.secondary).padding(.top, 40)
                } else {
                    grid(items: items, filmNames: names, selection: selection, currentID: currentID)
                }
            }
            .scrollDisabled(isSwipeSelecting)
            .overlay(alignment: .top) { feedback.padding(.top, 4) }
            actionBar
        }
        .onChange(of: items.isEmpty) { _, empty in
            if empty && isSwipeSelecting { setSwipeSelecting(false) }
        }
        .onDisappear {
            setSwipeSelecting(false)
        }
        .confirmationDialog(
            "移除所选 \(model.selection.count) 张照片？",
            isPresented: $confirmDeleteSelected,
            titleVisibility: .visible
        ) {
            Button("移除 \(model.selection.count) 张照片", role: .destructive) {
                let toRemove = model.selection
                model.removePhotos(toRemove)
                if model.photos.isEmpty {
                    setSwipeSelecting(false)
                    onClose()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所选照片的胶片和调色记录会从图库移除，相册原文件不会被删除。")
        }
    }

    @ViewBuilder
    private func grid(items: [Photo], filmNames: [String: String], selection: Set<UUID>, currentID: UUID?) -> some View {
        let baseGrid = LazyVGrid(columns: [GridItem(.adaptive(minimum: minTile, maximum: 180), spacing: 8)], spacing: 8) {
            ForEach(items) { photo in
                PhotoGridTile(
                    photo: photo,
                    picked: selection.contains(photo.id),
                    isCurrent: currentID == photo.id,
                    filmName: filmNames[photo.filmID],
                    trackFrame: isSwipeSelecting
                )
            }
        }
        .padding(.vertical, 2)

        if isSwipeSelecting {
            baseGrid
                .coordinateSpace(name: "photoGrid")
                .onPreferenceChange(TileFrameKey.self) { tileFrames = $0 }
                .highPriorityGesture(swipeSelect)
        } else {
            baseGrid
        }
    }

    private func header(visible: [Photo]) -> some View {
        let ids = Set(visible.map(\.id))
        let allVisible = !ids.isEmpty && ids.isSubset(of: model.selection)
        return HStack(spacing: 8) {
            Text("已选 \(model.selection.count) / \(model.photos.count)")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            if let onExpand {
                Button {
                    setSwipeSelecting(false)
                    onExpand()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 26)
                        .background(Color.white.opacity(0.1), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("放大全屏网格")
            }
            Button {
                setSwipeSelecting(!isSwipeSelecting)
            } label: {
                Text(isSwipeSelecting ? "退出" : "划选")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(isSwipeSelecting ? Color.accentColor : Color.white.opacity(0.1), in: Capsule())
                    .foregroundStyle(isSwipeSelecting ? Color.black : Color.primary)
            }
            .buttonStyle(.plain)
            .disabled(ids.isEmpty)
            Button(allVisible ? "全不选" : "全选") {
                if allVisible { model.selection.subtract(ids) } else { model.selection.formUnion(ids) }
            }
            .font(.caption.weight(.semibold))
            .disabled(ids.isEmpty)
            Button("完成") {
                setSwipeSelecting(false)
                onClose()
            }
            .font(.caption.weight(.semibold))
        }
    }

    private var filters: some View {
        HStack(spacing: 8) {
            Picker("", selection: $kind) {
                ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            if filmOptions.count > 1 {
                Menu {
                    Button("全部胶片") { filmFilter = nil }
                    ForEach(filmOptions, id: \.id) { option in
                        Button(option.name) { filmFilter = option.id }
                    }
                } label: {
                    Label(filmOptions.first { $0.id == filmFilter }?.name ?? "胶片", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.footnote.weight(.medium)).lineLimit(1)
                }
            }
        }
    }

    /// Result of a batch action (with undo) or a short message; shown here because the grid covers the main toast.
    @ViewBuilder private var feedback: some View {
        if let batch = model.lastBatch {
            HStack(spacing: 12) {
                Text(batch.text).font(.footnote.weight(.medium))
                Button("撤销") { model.undoLastBatch() }.font(.footnote.weight(.bold))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
        } else {
            MessageToast()
        }
    }

    private func gridActionButton(title: String, systemName: String, prominent: Bool = false, destructive: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let fill: Color = destructive
            ? Color.red.opacity(enabled ? 0.18 : 0.08)
            : (prominent ? Color.accentColor : Color.white.opacity(0.1))
        let fg: Color = destructive
            ? Color.red
            : (prominent ? Color.black : Color.primary)
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemName)
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private var actionBar: some View {
        let targets = model.selection.filter { $0 != model.currentID }.count
        let selectedCount = model.selection.count
        let canSync = targets > 0
        let canPaste = model.clipboard != nil && selectedCount > 0
        let canExport = selectedCount > 0
        let canDelete = selectedCount > 0
        let film = model.selectedFilm?.name ?? "当前胶片"
        let syncTitle = canSync ? "把 \(film) · \(model.look.strength)% 应用到 \(targets) 张" : "先选中要应用的照片"
        return VStack(spacing: 8) {
            Text(isSwipeSelecting
                 ? "划选模式：在缩略图上拖动连续选中或取消；退出划选后恢复滚动。"
                 : "点选照片，或开启「划选」连续多选；点右上角可放大全屏大网格。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 8) {
                gridActionButton(title: syncTitle, systemName: "arrow.triangle.2.circlepath", prominent: canSync, enabled: canSync) {
                    model.applyCurrent(toSelected: model.selection)
                }
                HStack(spacing: 8) {
                    gridActionButton(title: model.clipboard.map { "粘贴\($0.modules.label)" } ?? "粘贴设置", systemName: "doc.on.clipboard", enabled: canPaste) {
                        model.pasteToSelected(model.selection)
                    }
                    gridActionButton(title: "导出", systemName: "square.and.arrow.up", enabled: canExport) {
                        model.sheet = .export
                    }
                }
                HStack(spacing: 8) {
                    if model.photos.count > 1 {
                        gridActionButton(title: selectedCount == 0 ? "索引图（\(model.photos.count) 张）" : "索引图（\(selectedCount) 张）", systemName: "rectangle.split.3x1") {
                            model.sheet = .contactSheet
                        }
                    }
                    gridActionButton(title: selectedCount > 0 ? "删除（\(selectedCount)）" : "删除", systemName: "trash", destructive: true, enabled: canDelete) {
                        confirmDeleteSelected = true
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct TileFrameKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct PhotoGridTile: View {
    @Environment(EditorModel.self) private var model
    let photo: Photo
    let picked: Bool
    let isCurrent: Bool
    let filmName: String?
    let trackFrame: Bool
    var cornerRadius: CGFloat = 12
    var isSelecting: Bool = true
    var onTapPhoto: (() -> Void)? = nil
    var onTapCheckmark: (() -> Void)? = nil

    var body: some View {
        Button {
            if let onTapPhoto { onTapPhoto() }
            else { model.toggleSelection(photo.id) }
        } label: {
            Color.white.opacity(0.06)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = photo.stripImage ?? photo.originalThumb ?? photo.placeholder {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else if case .failed = photo.phase {
                        Image(systemName: "exclamationmark.triangle")
                    } else {
                        ProgressView()
                    }
                }
                .overlay {
                    if picked {
                        Color.black.opacity(0.18)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        if photo.source.isRaw { badge("RAW", fill: Color.black.opacity(0.58)) }
                        if isCurrent { badge("当前", fill: Color.accentColor) }
                    }
                    .padding(6)
                }
                .overlay(alignment: .bottomTrailing) {
                    if photo.look != Look() {
                        Image(systemName: "slider.horizontal.3").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .padding(5).background(Color.accentColor, in: Circle()).padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let filmName {
                        Text(filmName).font(.caption2).lineLimit(1).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    Button {
                        if let onTapCheckmark { onTapCheckmark() }
                        else { model.toggleSelection(photo.id) }
                    } label: {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22))
                            .foregroundStyle(picked ? Color.accentColor : Color.white.opacity(isSelecting ? 0.92 : 0.72))
                            .background(Circle().fill(Color.black.opacity(picked ? 0.55 : 0.3)))
                            .padding(6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(picked ? Color.accentColor : Color.clear, lineWidth: 3)
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .background {
            if trackFrame {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: TileFrameKey.self,
                        value: [photo.id: geo.frame(in: .named(onTapPhoto != nil ? "fullPhotoGrid" : "photoGrid"))]
                    )
                }
            }
        }
        .contextMenu {
            Button("设为当前照片", systemImage: "star.circle") { model.selectPhoto(photo.id) }
            Button("复制设置", systemImage: "doc.on.doc") { model.copySettings(from: photo.id) }
        }
    }

    private func badge(_ text: String, fill: Color) -> some View {
        Text(text).font(.caption2.weight(.bold)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(fill, in: Capsule())
    }
}
