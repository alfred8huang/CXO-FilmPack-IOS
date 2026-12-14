import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickerItems: [PhotosPickerItem] = []

    var body: some View {
        @Bindable var m = model
        ZStack {
            Color.black.ignoresSafeArea()
            if let error = model.startupError {
                VStack(spacing: 8) {
                    Text("启动失败").font(.title3.weight(.semibold))
                    Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding()
            } else if model.photos.isEmpty {
                EmptyStateView()
            } else if model.isCompositionMode {
                CompositionModeView()
                    .transition(.opacity)
            } else if sizeClass == .regular {
                PadLayout()
            } else {
                PhoneLayout()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.isCompositionMode)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if model.hasUnsavedSessionChanges {
                    model.retryPendingSessionSave()
                }
            } else if phase == .inactive || phase == .background {
                model.saveSessionNow(reason: .lifecycle)
            }
        }
        // Attach each presentation modifier (photos picker, file importer, sheet) to its own
        // view: sharing one host view on newer iPadOS can silently prevent subsequent sheets
        // (such as reopening Export after one cycle) from presenting.
        .background {
            Color.clear
                .photosPicker(isPresented: $m.showPhotoPicker, selection: $pickerItems, matching: .images)
                .onChange(of: pickerItems) { _, items in
                    guard !items.isEmpty else { return }
                    pickerItems = []
                    let start = model.photos.count
                    model.importBatch(count: items.count) { index in
                        let item = items[index]
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            throw AppError.message("无法读取所选照片")
                        }
                        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                        let id = UUID()
                        let url = PhotoLibraryStore.shared.makeStagingURL(id: id, pathExtension: ext)
                        try await Task.detached(priority: .userInitiated) {
                            do {
                                try data.write(to: url, options: .atomic)
                            } catch {
                                PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: url)
                                throw error
                            }
                        }.value
                        return (url, "照片\(start + index + 1)")
                    }
                }
        }
        .background {
            Color.clear
                .fileImporter(isPresented: $m.showFileImporter,
                              allowedContentTypes: [.image, .rawImage, .data],   // .data: RAW formats that don't declare an image type
                              allowsMultipleSelection: true) { result in
                    switch result {
                    case .success(let urls): importFiles(urls)
                    case .failure(let error): model.message = "无法打开文件：\(error.localizedDescription)"
                    }
                }
        }
        .sheet(item: $m.sheet) { [model] kind in
            let fullOnly = kind == .settings || kind == .export || kind == .contactSheet || kind == .photos
            SheetContent(kind: kind, model: model)
                .environment(model)
                .presentationDetents(fullOnly ? [.large] : [.fraction(0.42), .large])
                .presentationBackgroundInteraction(fullOnly ? .disabled : .enabled(upThrough: .fraction(0.42)))
                .presentationDragIndicator(.visible)
                .glassSheetBackground()
        }
    }
}

extension RootView {
    /// Copies the picked files into the persistent app library (off the main thread, coordinated so iCloud files download first),
    /// then imports them. Failures are reported with the actual reason.
    fileprivate func importFiles(_ urls: [URL]) {
        model.importBatch(count: urls.count) { index in
            let url = urls[index]
            let copy = try await Task.detached(priority: .userInitiated) { try copyIntoLibrary(url) }.value
            return (copy, url.deletingPathExtension().lastPathComponent)
        }
    }
}

private func copyIntoLibrary(_ url: URL) throws -> URL {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let dest = PhotoLibraryStore.shared.makeStagingURL(pathExtension: url.pathExtension)
    var coordinationError: NSError?
    var copyError: Error?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readURL in
        do { try FileManager.default.copyItem(at: readURL, to: dest) } catch { copyError = error }
    }
    if let copyError {
        PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: dest)
        throw copyError
    }
    if let coordinationError {
        PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: dest)
        throw coordinationError
    }
    return dest
}

struct SheetContent: View {
    let kind: SheetKind
    let model: EditorModel

    var body: some View {
        switch kind {
        case .settings:
            SettingsView()
        case .export:
            ExportView(model: model, mode: .single)
        case .contactSheet:
            ExportView(model: model, mode: .sheet)
        case .photos:
            PhotoGridView()
        case .library:
            FilmLibraryView(columns: 3).padding([.horizontal, .top]).padding(.top, 8)
        default:
            ScrollView {
                VStack(spacing: 12) {
                    switch kind {
                    case .adjust: AdjustView()
                    case .grain: GrainView()
                    case .edge: EdgeView()
                    default: EmptyView()
                    }
                }
                .padding([.horizontal, .top]).padding(.top, 14).padding(.bottom, 24)
            }
        }
    }
}

struct EmptyStateView: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 22) {
                Image(systemName: "film.stack").font(.system(size: 56, weight: .light))
                VStack(spacing: 6) {
                    Text("CXO FilmPack").font(.largeTitle.weight(.bold))
                    Text("选一张照片，套上胶片的味道").foregroundStyle(.secondary)
                }
                GlassGroup {
                    VStack(spacing: 12) {
                        GlassTextButton(title: "从相册选取", systemName: "photo.on.rectangle", prominent: true) { model.showPhotoPicker = true }
                        GlassTextButton(title: "从文件选取（含 RAW）", systemName: "folder") { model.showFileImporter = true }
                    }
                }
                .disabled(!model.canImportPhotos)
                .opacity(model.canImportPhotos ? 1 : 0.45)
                if model.isRestoringSession {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在恢复图库…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if model.manifestLoadFailed {
                    VStack(spacing: 8) {
                        Text(model.recoverableMediaCount > 0
                             ? "检测到 \(model.recoverableMediaCount) 张本地照片，但图库记录缺失"
                             : "图库记录读取失败，已保护本地照片文件")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                        HStack(spacing: 12) {
                            if model.recoverableMediaCount > 0 {
                                Button(model.isRebuildingLibrary ? "正在重建…" : "重建图库索引") {
                                    model.rebuildLibraryFromDisk()
                                }
                                .disabled(model.isRebuildingLibrary)
                            } else {
                                Button("重试加载") { model.retryManifestLoad() }
                            }
                            Button("图库设置") { model.sheet = .settings }
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glass()
                } else if model.unreadablePhotoCount > 0 {
                    VStack(spacing: 8) {
                        Text("有 \(model.unreadablePhotoCount) 张照片暂时无法读取")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.orange)
                        HStack(spacing: 12) {
                            Button(model.isRetryingUnreadable ? "正在加载…" : "重新加载") {
                                model.retryUnreadablePhotos()
                            }
                            .disabled(model.isRetryingUnreadable)
                            Button("图库设置") { model.sheet = .settings }
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glass()
                } else if let saveError = model.persistenceError {
                    VStack(spacing: 8) {
                        Text(saveError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                        Button("重试保存") { model.retryPendingSessionSave() }
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glass()
                }
                if let progress = model.importProgress {
                    HStack(spacing: 8) { ProgressView(); Text(progress).font(.footnote).foregroundStyle(.secondary) }
                }
                if let message = model.message { Text(message).font(.footnote).foregroundStyle(.orange) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Button { model.sheet = .settings } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glass(in: Circle(), interactive: true)
            .padding(.top, 12)
            .padding(.trailing, 16)
        }
    }
}

/// Shared floating message pill.
struct MessageToast: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        if let progress = model.importProgress {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(progress) }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .glass()
                .transition(.opacity)
        } else if let message = model.message {
            Text(message)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .glass()
                .onTapGesture { model.message = nil }
                .transition(.opacity)
        }
    }
}

struct OpenMenu: View {
    @Environment(EditorModel.self) private var model
    var size: CGFloat = 44
    var body: some View {
        Menu {
            Button("从相册选取", systemImage: "photo.on.rectangle") { model.showPhotoPicker = true }
            Button("从文件选取（含 RAW）", systemImage: "folder") { model.showFileImporter = true }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: size >= 42 ? 17 : 15, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .glass(in: Circle(), interactive: true)
        .disabled(!model.canImportPhotos)
        .opacity(model.canImportPhotos ? 1 : 0.45)
    }
}

/// Labelled so it is obvious what it opens: the contact-sheet (索引图) maker.
struct ContactSheetButton: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        Button { model.sheet = .contactSheet } label: {
            Label("索引图", systemImage: "rectangle.split.3x1")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).frame(height: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: true)
    }
}

struct CompareButton: View {
    @Environment(EditorModel.self) private var model
    var size: CGFloat = 44
    var body: some View {
        Image(systemName: model.showOriginal ? "eye.fill" : "eye")
            .font(.system(size: size >= 42 ? 17 : 15, weight: .semibold))
            .frame(width: size, height: size)
            .contentShape(Circle())
            .glass(in: Circle(), interactive: true, tint: model.showOriginal ? Color.accentColor : nil)
            .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 60, perform: {}, onPressingChanged: { model.showOriginal = $0 })
    }
}

struct PhotoCanvas: View {
    @Environment(EditorModel.self) private var model
    var originalBadgeAlignment: Alignment = .topLeading
    var originalBadgeTopPadding: CGFloat = 70
    var body: some View {
        let display = model.showOriginal ? model.original : (model.result ?? model.original)
        ZoomableImageView(image: display ?? model.currentPhoto?.placeholder,
                          token: model.photoToken,
                          onHold: { model.showOriginal = $0 },
                          onSwipe: model.photos.count > 1 ? { model.selectAdjacentPhoto(delta: $0) } : nil)
            .ignoresSafeArea()
            .overlay {
                if display == nil && model.currentPhoto?.placeholder == nil && model.isRendering {
                    ProgressView()
                }
            }
            .overlay(alignment: originalBadgeAlignment) {
                if model.showOriginal {
                    Text("原图").font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 5)
                        .glass()
                        .padding(.top, originalBadgeTopPadding)
                        .padding(.horizontal, 16)
                }
            }
    }
}
