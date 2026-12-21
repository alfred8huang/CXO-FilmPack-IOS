import SwiftUI
import UIKit
import PhotosUI
import Photos
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var directory: ImportDirectory?
    @State private var documentPicker = DocumentPickerPresenter()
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
            } else if model.isPhotoGridMode {
                PhotoGridView()
                    .transition(.opacity)
            } else if sizeClass == .regular {
                PadLayout()
            } else {
                PhoneLayout()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.isCompositionMode)
        .animation(.easeInOut(duration: 0.2), value: model.isPhotoGridMode)
        .overlay {
            PickerAnchor(presenter: documentPicker).frame(width: 0, height: 0)
        }
        .environment(\.openDocumentPicker, OpenDocumentPicker { [model, documentPicker, folderBinding = $directory] mode in
            // An interactive inspector would otherwise cover the import card.
            let closingSheet = model.sheet != nil
            if closingSheet { model.sheet = nil }
            if mode == .appFolder {
                let docs = Self.ensureAppDocumentsFolder()
                folderBinding.wrappedValue = ImportDirectory(docs, isAppFolder: true)
                return
            }
            documentPicker.open(mode, waitForSheet: closingSheet) { urls in
                switch mode {
                case .files: Self.importFiles(urls, into: model)
                case .folder:
                    if let url = urls.first { folderBinding.wrappedValue = ImportDirectory(url) }
                case .appFolder:
                    break
                }
            } onFailure: {
                model.message = "无法打开文件选择器，请关闭当前弹窗后重试"
            }
        })
        .environment(\.onSliderEditingChanged) { editing in
            model.setSliderDragging(editing)
        }
        .task { _ = Self.ensureAppDocumentsFolder() }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            Self.importFiles([url], into: model)
        }
        .overlay {
            if let directory {
                DirectoryBrowser(directory: directory, close: { self.directory = nil }) { files in
                    self.directory = nil
                    Self.importFiles(files.map(\.url), into: model, directory: directory,
                                     placeholders: Set(files.filter(\.placeholder).map(\.url)))
                }
                .id(directory.url)
            } else {
                ImportActivity()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if model.hasUnsavedSessionChanges {
                    model.retryPendingSessionSave()
                }
                model.recoverStuckRenderIfNeeded()
            } else if phase == .inactive || phase == .background {
                model.saveSessionNow(reason: .lifecycle)
            }
        }
        // Keep PhotosPicker on a separate host from the editor sheets.
        .background {
            Color.clear
                .photosPicker(isPresented: $m.showPhotoPicker,
                              selection: $pickerItems,
                              matching: .images,
                              preferredItemEncoding: .current,
                              photoLibrary: .shared())
                .onChange(of: pickerItems) { _, items in
                    guard !items.isEmpty else { return }
                    pickerItems = []
                    let start = model.photos.count
                    model.importBatch(count: items.count) { index, report in
                        let url = try await PickedPhotoFile.stage(items[index], report: report)
                        return (url, "照片\(start + index + 1)")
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
    @discardableResult
    private static func ensureAppDocumentsFolder() -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let drop = docs.appendingPathComponent("放入RAW", isDirectory: true)
        if !fm.fileExists(atPath: drop.path) {
            try? fm.createDirectory(at: drop, withIntermediateDirectories: true)
        }
        return docs
    }

    private static func importFiles(_ urls: [URL], into model: EditorModel,
                                    directory: ImportDirectory? = nil, placeholders: Set<URL> = []) {
        model.importBatch(count: urls.count) { index, report in
            let url = urls[index]
            let copy = try await copyIntoLibrary(url, directory: directory, placeholder: placeholders.contains(url), report: report)
            return (copy, url.deletingPathExtension().lastPathComponent)
        }
    }
}

private extension EnvironmentValues {
    @Entry var openDocumentPicker = OpenDocumentPicker { _ in }
}

private enum PickerMode { case files, folder, appFolder }

private struct OpenDocumentPicker {
    let action: @MainActor (PickerMode) -> Void
    @MainActor func callAsFunction(_ mode: PickerMode) { action(mode) }
}

// Resolve the window of the initiating editor, including in multi-window iPad sessions.
private struct PickerAnchor: UIViewRepresentable {
    let presenter: DocumentPickerPresenter

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        presenter.anchor = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        presenter.anchor = view
    }
}

@MainActor
private final class DocumentPickerPresenter {
    weak var anchor: UIView?
    // UIDocumentPickerViewController.delegate is weak. Keep one delegate per request.
    private var activeDelegate: PickerDelegate?

    func open(_ mode: PickerMode, waitForSheet: Bool, onPick: @escaping ([URL]) -> Void, onFailure: @escaping () -> Void) {
        guard activeDelegate == nil else { return }
        let delegate = PickerDelegate { [weak self] urls in
            defer { self?.activeDelegate = nil }
            if !urls.isEmpty { onPick(urls) }
        }
        activeDelegate = delegate
        Task { @MainActor in
            // Give SwiftUI Menu / sheet dismissal time to finish before presenting.
            for attempt in 0..<6 {
                let delayMs = attempt == 0 ? (waitForSheet ? 300 : 200) : 300
                do { try await Task.sleep(for: .milliseconds(delayMs)) }
                catch { break }
                guard let host = presentationHost(waitForSheet: waitForSheet) else { continue }
                let controller = UIDocumentPickerViewController(
                    forOpeningContentTypes: mode == .folder ? [.folder] : [.image, .rawImage, .data],
                    asCopy: mode == .files)
                controller.allowsMultipleSelection = mode == .files
                controller.delegate = delegate
                controller.presentationController?.delegate = delegate
                host.present(controller, animated: true)
                // UIDocumentPickerViewController may attach asynchronously; wait once before checking.
                do { try await Task.sleep(for: .milliseconds(350)) }
                catch { break }
                guard activeDelegate === delegate else { return }
                if controller.presentingViewController != nil || host.presentedViewController === controller {
                    return
                }
                controller.delegate = nil
                controller.presentationController?.delegate = nil
            }
            activeDelegate = nil
            onFailure()
        }
    }

    private func activeKeyWindow() -> UIWindow? {
        if let window = anchor?.window, window.windowScene?.activationState == .foregroundActive, window.isKeyWindow {
            return window
        }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.isKeyWindow })
    }

    private func presentationHost(waitForSheet: Bool) -> UIViewController? {
        guard let window = activeKeyWindow(), var host = window.rootViewController else { return nil }
        while !host.isBeingDismissed && !host.isBeingPresented && host.transitionCoordinator == nil {
            if let presented = host.presentedViewController {
                if presented is UIDocumentPickerViewController { return nil }
                guard !waitForSheet, !(presented is UIAlertController) else { return nil }
                host = presented
            } else if let child = (host as? UINavigationController)?.visibleViewController
                        ?? (host as? UITabBarController)?.selectedViewController {
                host = child
            } else {
                return host.viewIfLoaded?.window === window ? host : nil
            }
        }
        return nil
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private var completion: (([URL]) -> Void)?

        init(completion: @escaping ([URL]) -> Void) {
            self.completion = completion
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish([])
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            finish([])
        }

        private func finish(_ urls: [URL]) {
            let callback = completion
            completion = nil
            callback?(urls)
        }
    }
}

/// Streams the picked Photos item directly to staging on disk via `FileRepresentation`,
/// preferring original RAW representations before generic image/data and avoiding loading
/// 200+ MB RAW files into memory.
private struct PickedPhotoFile: Transferable, Sendable {
    let url: URL

    static func stage(_ item: PhotosPickerItem, report: @escaping ImportReport) async throws -> URL {
        report("正在检查相册原件…", nil)
        // .current avoids transcoding when possible. It does not select a RAW+JPEG asset's alternate.
        if let identifier = item.itemIdentifier {
            var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if access == .notDetermined {
                access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            try Task.checkCancellation()
            if access == .authorized || access == .limited,
               let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                let resources = PHAssetResource.assetResources(for: asset)
                let originals = resources.filter { $0.type == .photo } + resources.filter { $0.type == .alternatePhoto }
                if let raw = originals.first(where: { resource in
                    SourceImage.isRawType(resource.uniformTypeIdentifier,
                                          ext: (resource.originalFilename as NSString).pathExtension)
                }) {
                    let ext = (raw.originalFilename as NSString).pathExtension
                    let dest = PhotoLibraryStore.shared.makeStagingURL(
                        pathExtension: ext.isEmpty ? UTType(raw.uniformTypeIdentifier)?.preferredFilenameExtension ?? "raw" : ext)
                    do {
                        try await AlbumRead().write(raw, to: dest, report: report)
                        try Task.checkCancellation()
                        try verifyRepresentation(dest, requiresRaw: true)
                        return dest
                    } catch {
                        PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: dest)
                        if error is CancellationError { throw error }
                        // Never replace a known RAW with a JPEG on an iCloud or I/O failure.
                        throw AppError.message("无法读取 RAW 原件，请重试或从文件导入：\(error.localizedDescription)")
                    }
                }
            }
        }
        try Task.checkCancellation()
        report("正在从相册读取照片…", nil)
        guard let picked = try await item.loadTransferable(type: PickedPhotoFile.self) else {
            throw AppError.message("无法读取所选照片，请从文件导入原件")
        }
        do {
            try Task.checkCancellation()
            let advertisedRaw = item.supportedContentTypes.contains {
                SourceImage.isRawType($0.identifier, ext: $0.preferredFilenameExtension ?? "")
            }
            try verifyRepresentation(picked.url, requiresRaw: advertisedRaw)
            return picked.url
        } catch {
            PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: picked.url)
            throw error
        }
    }

    private static func verifyRepresentation(_ url: URL, requiresRaw: Bool) throws {
        guard requiresRaw else { return }
        guard SourceImage.hasRawPayload(url) else {
            throw AppError.message("相册未提供 RAW 原件。请允许访问该照片或从文件导入原件")
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .rawImage) { received in
            try copyReceived(received)
        }
        FileRepresentation(importedContentType: .image) { received in
            try copyReceived(received)
        }
        FileRepresentation(importedContentType: .data) { received in
            try copyReceived(received)
        }
    }

    private static func copyReceived(_ received: ReceivedTransferredFile) throws -> PickedPhotoFile {
        // Use the delivered bytes, never the first advertised type, to name an extensionless file.
        let ext = SourceImage.deliveredExtension(received.file)
        let dest = PhotoLibraryStore.shared.makeStagingURL(pathExtension: ext)
        do {
            try FileManager.default.copyItem(at: received.file, to: dest)
        } catch {
            PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: dest)
            throw error
        }
        return PickedPhotoFile(url: dest)
    }
}

// PhotoKit delivers data and completion serially. Cancellation can race request registration
// and iCloud progress arrives on a different queue. Never hold the state lock during disk I/O.
private final class AlbumRead: @unchecked Sendable {
    private let lock = NSLock()
    private var request: PHAssetResourceDataRequestID?
    private var stopped = false
    private var received = 0
    private var failure: Error?

    private func cancel() {
        let id = lock.withLock { () -> PHAssetResourceDataRequestID? in
            stopped = true
            return request
        }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func write(_ resource: PHAssetResource, to url: URL, report: @escaping ImportReport) async throws {
        try Task.checkCancellation()
        report("正在读取 RAW 原件…", nil)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw AppError.message("无法创建临时文件")
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { [weak self] fraction in
            guard let self, self.lock.withLock({ !self.stopped && self.received == 0 }) else { return }
            report("正在从 iCloud 下载 RAW 原件", fraction)
        }
        let total: Int? = {
            #if compiler(>=6.4)
            if #available(iOS 27, *) { return resource.dataSize }
            #endif
            return nil
        }()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { [self] chunk in
                    guard !lock.withLock({ stopped }) else { return }
                    do {
                        try output.write(contentsOf: chunk)
                        let bytes = lock.withLock { received += chunk.count; return received }
                        if let total, total > 0 {
                            report("正在读取 RAW 原件", Double(bytes) / Double(total))
                        } else if bytes == chunk.count || bytes / 1_000_000 != (bytes - chunk.count) / 1_000_000 {
                            report(String(format: "正在读取 RAW 原件 · %.1f MB", Double(bytes) / 1_000_000), nil)
                        }
                    } catch {
                        failure = error
                        cancel()
                    }
                } completionHandler: { [self] error in
                    let cancelled = lock.withLock { request = nil; return stopped }
                    if let failure { continuation.resume(throwing: failure) }
                    else if cancelled { continuation.resume(throwing: CancellationError()) }
                    else if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
                let stop = lock.withLock { request = id; return stopped }
                if stop { PHAssetResourceManager.default().cancelDataRequest(id) }
            }
        } onCancel: { self.cancel() }
        try Task.checkCancellation()
        try output.close()
        guard received > 0, total == nil || total == received else {
            throw AppError.message("相册原件读取不完整")
        }
    }
}

private struct DirectoryFile: Sendable {
    let url: URL
    let placeholder: Bool
}

private final class ImportDirectory: Sendable {
    let url: URL
    let isAppFolder: Bool
    private let scoped: Bool

    init(_ url: URL, isAppFolder: Bool = false) {
        self.url = url
        self.isAppFolder = isAppFolder
        scoped = isAppFolder ? false : url.startAccessingSecurityScopedResource()
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }

    func files() throws -> [DirectoryFile] {
        var folders = [url]
        if isAppFolder {
            for sub in ["放入RAW", "Inbox"] {
                let candidate = url.appendingPathComponent(sub, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) { folders.append(candidate) }
            }
        }
        var files = [URL: DirectoryFile]()
        for folder in folders {
            let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for entry in entries {
                try Task.checkCancellation()
                var name = entry.lastPathComponent
                let placeholder = name.hasPrefix(".") && name.lowercased().hasSuffix(".icloud") && name.count > 8
                if placeholder { name = String(name.dropFirst().dropLast(7)) }
                guard !name.hasPrefix("."), (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
                let file = folder.appendingPathComponent(name, isDirectory: false)
                let ext = file.pathExtension
                guard SourceImage.isRawType(nil, ext: ext) || UTType(filenameExtension: ext)?.conforms(to: .image) == true else { continue }
                if !placeholder || files[file] == nil {
                    files[file] = DirectoryFile(url: file, placeholder: placeholder)
                }
            }
        }
        return files.values.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }
}

private struct DirectoryBrowser: View {
    @Environment(\.openDocumentPicker) private var openDocumentPicker
    @Environment(\.horizontalSizeClass) private var sizeClass
    let directory: ImportDirectory
    let close: () -> Void
    let start: ([DirectoryFile]) -> Void
    @State private var files = [DirectoryFile]()
    @State private var selected = Set<URL>()
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        GeometryReader { geo in
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: sizeClass == .regular, breathingRoom: 8)
            VStack(spacing: 12) {
                HStack {
                    Button("取消", action: close)
                    Spacer()
                    Text(directory.isAppFolder ? "CXO 文件夹" : directory.url.lastPathComponent).font(.headline).lineLimit(1)
                    Spacer()
                    Button("其他文件夹") { openDocumentPicker(.folder) }
                }
                HStack {
                    let all = selected.count == files.count && !files.isEmpty
                    Button(all ? "取消全选" : "全选") {
                        selected = all ? [] : Set(files.map(\.url))
                    }
                    Spacer()
                    Button(selected.isEmpty ? "导入全部" : "导入 (\(selected.count))") {
                        start(selected.isEmpty ? files : files.filter { selected.contains($0.url) })
                    }.buttonStyle(.borderedProminent)
                }.disabled(files.isEmpty)
                List(files, id: \.url) { file in
                    Button {
                        if !selected.insert(file.url).inserted { selected.remove(file.url) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(file.url) ? "checkmark.circle.fill" : "circle")
                            Text(file.url.lastPathComponent).foregroundStyle(.primary)
                            Spacer()
                            if file.placeholder { Image(systemName: "icloud.and.arrow.down") }
                        }.contentShape(Rectangle())
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if loading {
                        ProgressView("正在读取文件夹…")
                    } else if files.isEmpty {
                        Text(failure ?? (directory.isAppFolder
                                         ? "把 RAW 或照片放进「文件 → 我的 iPhone → CXO FilmPack」，或点右上角选其他文件夹"
                                         : "此文件夹中没有 RAW 或照片"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
            .padding(.top, topPad)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
        }
        .task {
            let worker = Task.detached(priority: .userInitiated) { [directory] in try directory.files() }
            defer { loading = false }
            do {
                files = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            } catch { failure = error.localizedDescription }
        }
    }
}

private func copyIntoLibrary(_ url: URL, directory: ImportDirectory?, placeholder: Bool, report: @escaping ImportReport) async throws -> URL {
    let coordinator = NSFileCoordinator(filePresenter: nil)
    let worker = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        // A cancelled coordinator may still be draining its accessor.
        defer { withExtendedLifetime(directory) {} }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dest = PhotoLibraryStore.shared.makeStagingURL(pathExtension: url.pathExtension)
        do {
            let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            let cloud = placeholder || values?.ubiquitousItemDownloadingStatus == .notDownloaded
            if cloud {
                report("正在从 iCloud 下载原件…", nil)
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
            } else {
                report("正在等待文件就绪…", nil)
            }
            try Task.checkCancellation()
            let monitor = cloud ? downloadProgress(url, report: report) : nil
            defer { monitor?.cancel() }
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { source in
                monitor?.cancel()
                result = Result { try copyOriginal(source, to: dest, report: report) }
            }
            try Task.checkCancellation()
            if let coordinationError { throw coordinationError }
            guard let result else { throw AppError.message("未能读取文件") }
            try result.get()
            return dest
        } catch {
            PhotoLibraryStore.shared.enqueueDiscardStagedFile(at: dest)
            throw error
        }
    }
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: {
        worker.cancel()
        coordinator.cancel()
    }
}

// External providers may expose no metadata. Keep the animated bar in that case.
private func downloadProgress(_ url: URL, report: @escaping ImportReport) -> Task<Void, Never> {
    Task { @MainActor in
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope, NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, url.lastPathComponent)
        guard query.start() else { return }
        defer { query.stop() }
        while !Task.isCancelled {
            for case let item as NSMetadataItem in query.results {
                guard let match = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                      match.standardizedFileURL == url.standardizedFileURL,
                      let percent = item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber,
                      !Task.isCancelled else { continue }
                report("正在从 iCloud 下载原件…", percent.doubleValue / 100)
                break
            }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        }
    }
}

private func copyOriginal(_ source: URL, to dest: URL, report: ImportReport) throws {
    try Task.checkCancellation()
    report("正在拷贝原件…", nil)
    // Unlike copyItem, clonefile never silently switches to a long, uncancellable byte copy.
    if clonefile(source.path, dest.path, 0) == 0 { return }
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let total = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
    guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
        throw AppError.message("无法创建临时文件")
    }
    let output = try FileHandle(forWritingTo: dest)
    defer { try? output.close() }
    var bytes = 0
    while true {
        try Task.checkCancellation()
        guard let chunk = try input.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { break }
        try Task.checkCancellation()
        try output.write(contentsOf: chunk)
        bytes += chunk.count
        report("正在拷贝原件", total.flatMap { $0 > 0 ? Double(bytes) / Double($0) : nil })
    }
    try output.close()
    guard bytes > 0, total == nil || bytes == total else { throw AppError.message("原件拷贝不完整") }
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
    @Environment(\.openDocumentPicker) private var openDocumentPicker
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(EditorModel.self) private var model

    var body: some View {
        GeometryReader { geo in
            let topPad = LayoutSafeClearance.top(safeAreaTop: geo.safeAreaInsets.top, isPad: sizeClass == .regular, breathingRoom: 10)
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
                        GlassTextButton(title: "从文件选取", systemName: "doc") { openDocumentPicker(.files) }
                        GlassTextButton(title: "从 CXO 文件夹导入", systemName: "folder") { openDocumentPicker(.appFolder) }
                    }
                }
                .disabled(!model.canImportPhotos || model.importProgress != nil)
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
            .padding(.top, topPad)
            .padding(.trailing, 16)
            }
        }
    }
}

// Show the blocking progress card only while files are downloading/copying into the library.
// Once files are in, enter the workbench immediately with embedded previews and decode on demand.
private struct ImportActivity: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        if let stage = model.importProgress {
            ImportCard(stage: stage, fraction: model.importProgressFraction, cancel: model.cancelImportAndPreview)
        }
    }
}

private struct ImportCard: View {
    let stage: String
    var detail: String? = nil
    var fraction: Double? = nil
    let cancel: () -> Void
    @State private var started = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(stage).font(.headline)
                Spacer()
                if let fraction { Text("\(Int(fraction * 100))%").monospacedDigit() }
            }
            GeometryReader { bounds in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.2))
                    if let fraction {
                        Capsule().fill(.cyan).frame(width: bounds.size.width * fraction)
                    } else {
                        TimelineView(.animation) { context in
                            let phase = (1 - cos(context.date.timeIntervalSinceReferenceDate * 4)) / 2
                            Capsule().fill(.cyan).frame(width: bounds.size.width * 0.32)
                                .offset(x: bounds.size.width * 0.68 * phase)
                        }
                    }
                }
            }.frame(height: 8)
            if let detail { Text(detail).lineLimit(1).truncationMode(.middle).font(.footnote) }
            HStack {
                Text(started, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("取消", action: cancel).buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .padding(20).frame(maxWidth: 380)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.25)) }
        .shadow(radius: 18).padding(.horizontal, 20)
    }
}

/// Shared floating message pill.
struct MessageToast: View {
    @Environment(EditorModel.self) private var model
    var body: some View {
        if model.importProgress == nil, let message = model.message {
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
    @Environment(\.openDocumentPicker) private var openDocumentPicker
    @Environment(EditorModel.self) private var model
    var size: CGFloat = 44
    var body: some View {
        Menu {
            Button("从相册选取", systemImage: "photo.on.rectangle") { model.showPhotoPicker = true }
            Button("从文件选取", systemImage: "doc") { openDocumentPicker(.files) }
            Button("从 CXO 文件夹导入", systemImage: "folder") { openDocumentPicker(.appFolder) }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: size >= 42 ? 17 : 15, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .glass(in: Circle(), interactive: true)
        .disabled(!model.canImportPhotos || model.importProgress != nil)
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
        let shownImage = display ?? model.currentPhoto?.placeholder
        ZoomableImageView(
            image: shownImage,
            token: model.photoToken,
            onHold: { model.showOriginal = $0 },
            onSwipe: model.photos.count > 1 ? { model.selectAdjacentPhoto(delta: $0) } : nil,
            onSingleTapNormalized: model.isBlemishSpotTapActive ? { pt in
                model.addBlemishSpot(normalizedPoint: pt)
            } : (model.isBokehFocusTapActive ? { pt in
                model.setBokehFocus(normalizedPoint: pt)
            } : nil)
        )
        .ignoresSafeArea()
        .overlay {
            if let tapPt = model.blemishTapIndicatorPoint, let imgSize = shownImage?.size {
                GeometryReader { geo in
                    let fitted = ZoomScrollView.aspectFitRect(imageSize: imgSize, in: CGRect(origin: .zero, size: geo.size))
                    if fitted.width > 0 && fitted.height > 0 {
                        let px = fitted.minX + tapPt.x * fitted.width
                        let py = fitted.minY + tapPt.y * fitted.height
                        let d = max(24, CGFloat(model.blemishSpotSize.normalizedRadius) * fitted.width * 2.0)
                        Circle()
                            .stroke(Color.accentColor, lineWidth: 2)
                            .fill(Color.accentColor.opacity(0.18))
                            .frame(width: d, height: d)
                            .position(x: px, y: py)
                            .allowsHitTesting(false)
                            .transition(.scale(scale: 1.35).combined(with: .opacity))
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.2), value: model.blemishTapIndicatorPoint)
            }
        }
        .overlay {
            if let focus = model.focusIndicatorPoint, let imgSize = shownImage?.size {
                GeometryReader { geo in
                    let fitted = ZoomScrollView.aspectFitRect(imageSize: imgSize, in: CGRect(origin: .zero, size: geo.size))
                    if fitted.width > 0 && fitted.height > 0 {
                        let px = fitted.minX + focus.x * fitted.width
                        let py = fitted.minY + focus.y * fitted.height
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color(red: 0.95, green: 0.80, blue: 0.42), lineWidth: 1.8)
                                .frame(width: 58, height: 58)
                                .shadow(color: .black.opacity(0.45), radius: 4)
                            Circle()
                                .fill(Color(red: 0.95, green: 0.80, blue: 0.42))
                                .frame(width: 5, height: 5)
                        }
                        .position(x: px, y: py)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 1.25).combined(with: .opacity))
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.2), value: model.focusIndicatorPoint)
            }
        }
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
