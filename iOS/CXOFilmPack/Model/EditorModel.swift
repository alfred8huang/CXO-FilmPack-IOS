import os
import SwiftUI
import UIKit
import CxoShared

enum SheetKind: String, Identifiable {
    case library, adjust, grain, edge, export, contactSheet, settings, photos
    var id: String { rawValue }
}

/// What a batch apply/paste overwrote, so it can be undone.
struct BatchUndo {
    var text: String
    var items: [(id: UUID, look: Look, filmID: String)]
}

enum ExportScope: Hashable { case current, selected, all }

struct ExportStatus: Equatable {
    var text: String
    var ok: Bool
}

enum RenderStatus: Equatable {
    case idle
    case rendering
    case ready(duration: TimeInterval)
    case error(String)
}

enum RawRoute: Equatable {
    case cameraRaw   // standard camera RAW (LibRaw): denoise + perspective supported
    case raw9Linear  // ProRAW / Indigo (Apple linear RAW): denoise bypassed, perspective supported
    case multiFrameRaw
    case standard    // JPEG/HEIC/PNG

    init(_ buffer: PixelBuffer) {
        if buffer.linearRaw != nil { self = .raw9Linear }
        else if buffer.supportsAIDenoise { self = .cameraRaw }
        else if buffer.cameraRaw != nil { self = .multiFrameRaw }
        else { self = .standard }
    }
}

/// One open photograph with its own film and look.
private let rawLog = OSLog(subsystem: "CXOFilmPack", category: "RAW")

typealias ImportReport = @Sendable (String, Double?) -> Void

enum ImportPhase {
    case placeholder, decoding, ready, rendered, failed(String), cancelled
}

struct Photo: Identifiable {
    var phase = ImportPhase.placeholder
    var placeholder: UIImage?
    var traceID: OSSignpostID?
    var ready: Bool { thumb != nil }
    var id = UUID()
    let source: SourceImage
    let persistedFilename: String?
    let name: String
    var thumb: PixelBuffer?           // small display original (RAW Original tone when calibrated)
    var originalThumb: UIImage?
    var look = Look()
    var filmID: String
    var stripImage: UIImage?         // small render with this photo's look
    var analyzedPose: Pose?          // latest perspective pose estimated by backend
    var depthMap: DepthMapData?      // cached 3-path depth map for optical lens bokeh
    var portraitAnalysis: PortraitFaceAnalysis? // cached Vision face landmarks for portrait retouch
    var sheetVertical = false        // contact sheet: stay upright (centre-cropped) instead of turning into the window
    var sheetCrop = SheetCrop()      // contact sheet: the user's framing
    var added: Date = Date()         // fallback date for watermarks when EXIF capture date is absent

    var rawRoute: RawRoute = .standard
}

/// Bounded LRU cache for small rendered film-preview thumbnails (`UIImage`), preventing unbounded
/// cross-photo accumulation on 8 GB iPads. Accessed exclusively on `MainActor`.
struct ThumbLRUCache {
    let maxCount: Int
    private var storage: [String: UIImage] = [:]
    private var order: [String] = [] // oldest at index 0, newest at end

    init(maxCount: Int = 120) {
        self.maxCount = max(1, maxCount)
    }

    var count: Int { storage.count }

    var estimatedBytes: Int {
        storage.values.reduce(0) { acc, img in
            guard let cg = img.cgImage else { return acc }
            return acc + cg.bytesPerRow * cg.height
        }
    }

    mutating func get(_ key: String) -> UIImage? {
        guard let image = storage[key] else { return nil }
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
            order.append(key)
        }
        return image
    }

    func peek(_ key: String) -> UIImage? {
        storage[key]
    }

    mutating func set(_ key: String, image: UIImage) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        storage[key] = image
        order.append(key)
        while storage.count > maxCount, let oldest = order.first {
            order.removeFirst()
            storage.removeValue(forKey: oldest)
        }
    }

    mutating func removeValues(withPrefix prefix: String) {
        storage = storage.filter { !$0.key.hasPrefix(prefix) }
        order.removeAll { $0.hasPrefix(prefix) }
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }
}

/// Complete snapshot of editor + pool + Metal + OS physical memory holdings for diagnostics & regression tests.
struct EditorMemoryDiagnostics: Sendable {
    let processFootprint: ProcessMemoryFootprint
    let sourcePool: SourceImageBufferPool.Stats
    let previewBufferBytes: Int
    let photoThumbBytes: Int
    let filmThumbCacheCount: Int
    let filmThumbCacheBytes: Int
    let metalCacheBytes: Int
    let metalPeakBytes: Int
    let stageCacheBytes: Int
    let stageCacheInFlightBytes: Int
    let stageCachePeakBytes: Int
    let stageCacheHitCount: Int
    let stageCacheMissCount: Int
    let stageCacheEvictionCount: Int
}

/// Monotonic request identity preventing stale Settled/ROI/Draft completions from overwriting newer edits.
struct PreviewRequestIdentity: Equatable, Sendable {
    let photoID: UUID
    let sourceRevision: UInt64
    let indigoModeVersion: UInt64
    let editRevision: UInt64
    let viewportRevision: UInt64
    let quality: PreviewQuality
}

@MainActor @Observable
final class EditorModel {
    var runtime: FilmRuntime?
    var startupError: String?

    // Open photographs (Lightroom-style strip). `look` / `selectedFilm` mirror the current photo.
    var photos: [Photo] = []
    var currentID: UUID?
    var original: UIImage?
    var result: UIImage?
    var photoToken = 0
    var watermarkStyleThumbs: [WatermarkStyle: UIImage] = [:]
    var isWatermarkDragging = false
    @ObservationIgnored private var preWatermarkResult: UIImage?
    @ObservationIgnored private var watermarkTask: Task<Void, Never>?
    @ObservationIgnored private var watermarkThumbsTask: Task<Void, Never>?
    @ObservationIgnored private var watermarkThumbsPhotoToken = -1

    var selectedFilm: FilmEntry? {
        didSet { if !isSwitching, selectedFilm != oldValue {
            editRevision &+= 1
            lastEditTimestamp = CFAbsoluteTimeGetCurrent()
            commit()
            scheduleRender(interactive: false)
        } }
    }
    var look = Look() {
        didSet { if !isSwitching, look != oldValue {
            editRevision &+= 1
            lastEditTimestamp = CFAbsoluteTimeGetCurrent()
            commit()
            var a = look, b = oldValue
            a.watermark = nil; b.watermark = nil
            if a == b, preWatermarkResult != nil, !isCompositionMode {
                applyWatermarkToCurrentPreview()
            } else {
                scheduleRender(interactive: true)
            }
        } }
    }

    var isRendering = false {
        didSet {
            if !isRendering && oldValue {
                resetRenderProgress()
                decodeNext()
            }
        }
    }
    var renderStatus: RenderStatus = .idle {
        didSet {
            if renderStatus != .rendering {
                resetRenderProgress()
            }
        }
    }
    var renderStageLabel = ""
    var renderStageFraction: Double? = nil
    var renderVersion = 0
    var message: String? = nil { didSet { scheduleMessageDismiss() } }
    var importProgress: String?
    var importProgressFraction: Double?
    @ObservationIgnored private var importReadToken: UUID?
    @ObservationIgnored private var activeDecodeProgress: Progress?
    var showOriginal = false
    var alwaysShowHistogram = UserDefaults.standard.bool(forKey: "alwaysShowHistogram") {
        didSet {
            guard alwaysShowHistogram != oldValue else { return }
            UserDefaults.standard.set(alwaysShowHistogram, forKey: "alwaysShowHistogram")
        }
    }
    var sheet: SheetKind? {
        didSet { if !isPhotoGridMode && sheet != .photos && sheet != .export && sheet != .contactSheet { clearSelection() } }   // selection only lives with the grid / export sheets
    }
    var showPhotoPicker = false

    var favorites: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "favorites") ?? [])
    var exportOptions = ExportOptions() {
        didSet {
            if !isApplyingRestoredState, exportOptions != oldValue {
                exportOptionsEditedByUser = true
                scheduleSessionSave()
            }
        }
    }
    let cameraRawPipeline = RawPipeline.original.rawValue
    private(set) var indigoModeVersion: UInt64 = 0
    var indigoColorMode: IndigoColorMode = {
        if let raw = UserDefaults.standard.string(forKey: "indigoColorMode"),
           let mode = IndigoColorMode(rawValue: raw) {
            return mode
        }
        return .linear
    }() {
        didSet {
            guard indigoColorMode != oldValue else { return }
            UserDefaults.standard.set(indigoColorMode.rawValue, forKey: "indigoColorMode")
            handleIndigoColorModeChange()
        }
    }

    var isExporting = false
    var isSavingToPhotos = false
    var backgroundWorkResumeToken = 0
    var exportProgress = ""
    var exportStageLabel = ""
    var exportStageFraction: Double? = nil
    var exportedURLs: [URL] = []
    var exportStatus: ExportStatus?
    var exportSignature: String? = nil
    var clipboard: SettingsClipboard?

    // AI model inventory (external Documents/Models > Bundle/Assets), perspective, bokeh & portrait caches
    let modelsDirectory = ModelSpec.bundledModelsDirectory
    let externalModelsDirectory = ModelSpec.externalModelsDirectory
    var modelSpecs: [ModelSpec] = []
    var modelInventory: [String: Bool] = [:]
    var modelStatuses: [String: ModelSource] = [:]
    var modelSizes: [String: Int64] = [:]
    var modelInventoryError: String? = nil
    var isImportingModel = false
    var downloadingModelID: String? = nil
    var modelDownloadProgress: Double = 0
    var modelDownloadDetail: String = ""
    @ObservationIgnored private let modelDownloader = ModelDownloader()
    var currentPose: Pose? = nil
    var currentDepthSource: DepthSourceKind? = nil
    var currentPortraitFaceCount: Int? = nil
    var currentPortraitBodyCount: Int? = nil
    var isBokehFocusTapActive = false
    var focusIndicatorPoint: CGPoint? = nil
    var isBlemishSpotTapActive = false
    var blemishSpotSize: BlemishSpotBrushSize = .medium
    var blemishTapIndicatorPoint: CGPoint? = nil
    @ObservationIgnored private var blemishIndicatorTask: Task<Void, Never>? = nil

    // Full-screen composition mode (crop + auto perspective)
    var isCompositionMode = false
    @ObservationIgnored private var compositionSnapshot: PerspectiveConfig? = nil

    // Full-screen Apple Photos-style large photo grid
    var isPhotoGridMode = false

    // Multi-select (batch apply settings / batch export)
    var selection: Set<UUID> = []
    var lastBatch: BatchUndo?
    var photosPanelRequest = 0       // iPad: asks the side panel to switch to the compact photo grid

    // Session persistence health & recovery state
    var sessionReady = false
    var isRestoringSession = false
    var unreadablePhotoCount = 0
    var recoverableMediaCount = 0
    var manifestLoadFailed = false
    var manifestLoadError: String? = nil
    var persistenceError: String? = nil
    var hasUnsavedSessionChanges = false
    var isRetryingUnreadable = false
    var isRebuildingLibrary = false

    var canImportPhotos: Bool {
        runtime != nil && startupError == nil && sessionReady && !manifestLoadFailed
    }

    enum SaveReason {
        case userEdit
        case lifecycle
    }

    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var focusIndicatorTask: Task<Void, Never>?
    @ObservationIgnored private var settledRenderTask: Task<Void, Never>?
    @ObservationIgnored private var renderStatusTask: Task<Void, Never>?
    @ObservationIgnored private var renderIndicatorTask: Task<Void, Never>?
    @ObservationIgnored private var saveSessionTask: Task<Void, Never>?
    @ObservationIgnored private var restoreSessionTask: Task<Void, Never>?
    @ObservationIgnored private var retryUnreadableTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildLibraryTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var importTaskToken: UUID?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var isSwitching = false
    @ObservationIgnored private var isApplyingRestoredState = false
    @ObservationIgnored private var exportOptionsEditedByUser = false
    @ObservationIgnored private var sessionState = SessionLifecycleState()
    @ObservationIgnored private var previewBuffer: PixelBuffer?
    @ObservationIgnored private var previewLoadTask: Task<Void, Never>?
    @ObservationIgnored private var activePreviewLoadProgress: Progress?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var renderGeneration = 0
    @ObservationIgnored private var sourceRevision: UInt64 = 0
    @ObservationIgnored private var modelRevision: UInt64 = 0
    @ObservationIgnored private var editRevision: UInt64 = 0
    @ObservationIgnored private var viewportRevision: UInt64 = 0
    @ObservationIgnored private var isSliderDragging = false
    @ObservationIgnored private var lastEditTimestamp: CFAbsoluteTime = 0
    @ObservationIgnored private var lastPublishedQuality: PreviewQuality? = nil
    @ObservationIgnored private var lastPublishedEditRevision: UInt64 = 0
    @ObservationIgnored private let previewTier = PreviewTierConfig.current(
        isLiveContainer: RuntimeEnvironment.isLiveContainer,
        physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
    )
    @ObservationIgnored private let queue = RenderQueue()      // preview & strip rendering queue
    @ObservationIgnored private let importQueue = RenderQueue(label: "cxo.import", qos: .userInitiated, handlesMemoryReclaim: false)
    @ObservationIgnored private let thumbQueue = RenderQueue(label: "cxo.thumb", qos: .utility, handlesMemoryReclaim: false)
    @ObservationIgnored private var thumbs = ThumbLRUCache(maxCount: 120)
    @ObservationIgnored private var heavyCacheLRU: [UUID] = []
    @ObservationIgnored private var isBackgroundWorkPaused = false
    @ObservationIgnored private var deferredStripIDs: Set<UUID> = []
    @ObservationIgnored private var pendingStripRefreshAfterDecode: Set<UUID> = []
    @ObservationIgnored private var activeDecodeToken: UUID?
    @ObservationIgnored private var activeDecodePhotoID: UUID?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?

    init() {
        PipelineStageCache.shared.configureBudget(
            bytes: PipelineStageCache.defaultBudgetBytes(isLiveContainer: RuntimeEnvironment.isLiveContainer)
        )
        reloadModelInventory()
        look.denoise.model = preferredDenoiseModelID
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
        PhotoLibraryStore.shared.setSaveEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch event {
                case .saved:
                    self.persistenceError = nil
                    self.hasUnsavedSessionChanges = false
                case .savedBackupFailed(_, let reason):
                    self.persistenceError = "图库已保存，但备份清单更新失败：\(reason)"
                    self.hasUnsavedSessionChanges = true
                case .failed(_, let reason):
                    self.persistenceError = "保存图库状态失败：\(reason)"
                    self.hasUnsavedSessionChanges = true
                    self.message = "图库保存失败，稍后可在设置中重试"
                }
            }
        }
        do {
            let rt = try FilmRuntime()
            runtime = rt
            selectedFilm = rt.films.first
            restorePersistedSession()
            // Phase 5: Lightweight background Metal prewarm when app is idle and not decoding RAW.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !self.copying, !self.decoding, !self.isRendering, !self.isExporting else { return }
                MetalOutput.prewarmBackground()
            }
        } catch {
            startupError = error.localizedDescription
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Unified invalidation entry point for preview tasks (Settled/Draft/ROI) and stage caches.
    func invalidatePreviewPipeline(bumpSourceRevision: Bool) {
        settledRenderTask?.cancel()
        settledRenderTask = nil
        if bumpSourceRevision {
            sourceRevision &+= 1
            lastPublishedQuality = nil
            lastPublishedEditRevision = 0
            PipelineStageCache.shared.invalidateAll()
        }
    }

    /// Called by `ParamSlider` and `CompactParamSlider` via `EnvironmentValues.onSliderEditingChanged`.
    func setSliderDragging(_ dragging: Bool) {
        guard isSliderDragging != dragging else { return }
        isSliderDragging = dragging
        if dragging {
            settledRenderTask?.cancel()
            settledRenderTask = nil
        } else if RenderPerfConfig.enableDraftSettle,
                  let photoID = currentID,
                  lastPublishedQuality == .draft || renderTask != nil {
            lastEditTimestamp = CFAbsoluteTimeGetCurrent()
            scheduleSettledUpgrade(for: photoID, expectedEditRevision: editRevision)
        }
    }

    private func scheduleSettledUpgrade(for photoID: UUID, expectedEditRevision: UInt64) {
        guard RenderPerfConfig.enableDraftSettle else { return }
        let debounceSec = Double(max(0, RenderPerfConfig.settledDebounceMs)) / 1000.0
        let remainingSec = max(0, (lastEditTimestamp + debounceSec) - CFAbsoluteTimeGetCurrent())
        let waitNs = UInt64((remainingSec * 1_000_000_000.0).rounded())
        let expectedSourceRev = sourceRevision
        let expectedIndigoVer = indigoModeVersion
        settledRenderTask?.cancel()
        settledRenderTask = Task { [weak self] in
            if waitNs > 0 {
                try? await Task.sleep(nanoseconds: waitNs)
            }
            guard !Task.isCancelled, let self else { return }
            guard !self.isSliderDragging,
                  self.currentID == photoID,
                  self.sourceRevision == expectedSourceRev,
                  self.indigoModeVersion == expectedIndigoVer,
                  self.editRevision == expectedEditRevision else {
                RenderTelemetry.shared.recordStaleDrop()
                return
            }
            self.scheduleRender(interactive: false, qualityOverride: .settled)
        }
    }

    private func isCurrentPreviewRequest(_ identity: PreviewRequestIdentity) -> Bool {
        guard currentID == identity.photoID,
              sourceRevision == identity.sourceRevision,
              indigoModeVersion == identity.indigoModeVersion,
              editRevision == identity.editRevision,
              viewportRevision == identity.viewportRevision else {
            return false
        }
        return true
    }

    func handleMemoryWarning() {
        invalidatePreviewPipeline(bumpSourceRevision: false)
        PipelineStageCache.shared.handleMemoryWarning()
        thumbs.removeAll()
        DepthModelCache.shared.invalidate()
        PortraitRetouch.invalidateExternalModels()
        SuperRes.invalidateModelCache()
        MetalTexturePool.shared.purgeAll(pauseSeconds: 15.0)
        for i in photos.indices where photos[i].id != currentID {
            photos[i].depthMap = nil
            photos[i].portraitAnalysis = nil
        }
        heavyCacheLRU = currentID.map { [$0] } ?? []
        queue.requestMemoryReclaim()
        MetalBufferCache.shared.handleMemoryWarning()
    }

    private func touchAndEvictHeavyPhotoCaches(keeping id: UUID) {
        let maxCached = RuntimeEnvironment.isLiveContainer ? 1 : 2
        heavyCacheLRU.removeAll { $0 == id }
        heavyCacheLRU.append(id)
        let keepSet = Set(heavyCacheLRU.suffix(maxCached))
        heavyCacheLRU = heavyCacheLRU.filter { keepSet.contains($0) }
        for i in photos.indices where !keepSet.contains(photos[i].id) {
            photos[i].depthMap = nil
            photos[i].portraitAnalysis = nil
        }
    }

    func memoryDiagnostics() -> EditorMemoryDiagnostics {
        let photoThumbBytes = photos.reduce(0) { acc, photo in
            var total = acc + (photo.thumb?.data.count ?? 0)
            if let cg = photo.originalThumb?.cgImage { total += cg.bytesPerRow * cg.height }
            if let cg = photo.stripImage?.cgImage { total += cg.bytesPerRow * cg.height }
            if let cg = photo.placeholder?.cgImage { total += cg.bytesPerRow * cg.height }
            return total
        }
        let metalSnap = RenderTelemetry.shared.snapshot()
        return EditorMemoryDiagnostics(
            processFootprint: ProcessMemoryFootprint.current(),
            sourcePool: SourceImageBufferPool.shared.stats(),
            previewBufferBytes: previewBuffer?.data.count ?? 0,
            photoThumbBytes: photoThumbBytes,
            filmThumbCacheCount: thumbs.count,
            filmThumbCacheBytes: thumbs.estimatedBytes,
            metalCacheBytes: metalSnap.memory.totalBytes,
            metalPeakBytes: metalSnap.peakTotalBytes,
            stageCacheBytes: metalSnap.stageCache.bytes,
            stageCacheInFlightBytes: metalSnap.stageCache.inFlightBytes,
            stageCachePeakBytes: metalSnap.stageCache.peakBytes,
            stageCacheHitCount: metalSnap.stageCache.hitCount,
            stageCacheMissCount: metalSnap.stageCache.missCount,
            stageCacheEvictionCount: metalSnap.stageCache.evictionCount
        )
    }

    private func beginExportBackgroundPause() {
        isBackgroundWorkPaused = true
        thumbQueue.cancel(keyPrefix: "thumb-")
        queue.cancel(keyPrefix: "strip-")
        let activeImportKey = currentID.map { "import-\($0)" }
        importQueue.cancel { key in
            key.hasPrefix("import-") && key != activeImportKey
        }
    }

    private func endExportBackgroundPause() {
        guard isBackgroundWorkPaused else { return }
        isBackgroundWorkPaused = false
        backgroundWorkResumeToken += 1
        let pendingStrips = deferredStripIDs
        deferredStripIDs.removeAll()
        decodeNext()
        for id in pendingStrips {
            refreshStrip(id)
        }
    }

    // MARK: Session persistence

    private func syncSessionUIState() {
        sessionReady = sessionState.isReady
        isRestoringSession = sessionState.isRestoring
        unreadablePhotoCount = sessionState.retainedUnreadablePhotos.count
        recoverableMediaCount = sessionState.recoverableMediaFilenames.count
        manifestLoadFailed = sessionState.isManifestLoadFailed
        manifestLoadError = sessionState.manifestLoadError
    }

    private func restorePersistedSession() {
        guard let runtime else { return }
        let store = PhotoLibraryStore.shared

        // Enter restore protection synchronously BEFORE awaiting async manifest I/O so an
        // immediate background transition cannot overwrite `session.json` with an empty session.
        sessionState.beginAsyncRestore()
        syncSessionUIState()

        let fallbackFilmID = runtime.films.first?.id ?? ""
        let validFilmIDs = Set(runtime.films.map(\.id))
        let restoreEpoch = sessionState.libraryEpoch

        restoreSessionTask?.cancel()
        restoreSessionTask = Task { [weak self] in
            enum RestoreEntryResult {
                case loaded(PersistedPhoto, SourceImage, UIImage?)
                case unreadable(PersistedPhoto)
                case missing
            }

            let loadResult = await store.loadSession()
            // Schedule temp/stale staging cleanup AFTER manifest load so startup never waits on it.
            store.enqueueCleanupStaleTempFiles()

            guard let self, !Task.isCancelled, self.sessionState.libraryEpoch == restoreEpoch else { return }

            let session: PersistedSession
            let recoveredFromBackup: Bool
            let unindexedMediaFilenames: [String]
            switch loadResult {
            case .missingEmpty:
                self.restoreSessionTask = nil
                let shouldSave = self.sessionState.finishFreshEmptyStartup()
                self.syncSessionUIState()
                if shouldSave { self.saveSessionNow() }
                return
            case .missingWithExistingMedia(let filenames):
                self.restoreSessionTask = nil
                self.cancelImport()
                self.sessionState.recordMissingManifestWithMedia(filenames)
                self.syncSessionUIState()
                self.message = "检测到 \(filenames.count) 个本地照片文件但图库记录缺失，请在设置中重建索引"
                return
            case .failed(let reason):
                self.restoreSessionTask = nil
                self.cancelImport()
                self.sessionState.recordManifestLoadFailure(reason)
                self.syncSessionUIState()
                self.message = "无法读取已保存的图库记录，已保护本地照片文件"
                return
            case .loadedPrimary(let loadedSession, let pendingMedia):
                session = loadedSession
                recoveredFromBackup = false
                unindexedMediaFilenames = pendingMedia
            case .loadedFromBackup(let backupSession, let extraFiles):
                session = backupSession
                recoveredFromBackup = true
                unindexedMediaFilenames = extraFiles
            }

            var persisted = session.photos
            if !unindexedMediaFilenames.isEmpty {
                let existingFilenames = Set(persisted.map(\.filename))
                for filename in unindexedMediaFilenames where !existingFilenames.contains(filename) {
                    let baseName = (filename as NSString).deletingPathExtension
                    var defaultLook = Look()
                    defaultLook.denoise.model = self.preferredDenoiseModelID
                    persisted.append(PersistedPhoto(
                        id: UUID(),
                        filename: filename,
                        name: baseName.isEmpty ? filename : baseName,
                        filmID: fallbackFilmID,
                        look: defaultLook,
                        sheetVertical: false,
                        sheetCrop: SheetCrop()
                    ))
                }
            }

            self.sessionState.setRestoringManifestPhotos(persisted)
            self.syncSessionUIState()
            if !self.exportOptionsEditedByUser {
                self.isApplyingRestoredState = true
                self.exportOptions = session.exportOptions
                self.isApplyingRestoredState = false
            }

            let savedCurrentID = session.currentID
            let allowOrphanPrune = !recoveredFromBackup && unindexedMediaFilenames.isEmpty

            guard !persisted.isEmpty else {
                self.restoreSessionTask = nil
                let outcome = self.sessionState.finishRestore(
                    retainedUnreadable: [],
                    hadMissingEntries: recoveredFromBackup,
                    allowOrphanPrune: allowOrphanPrune
                )
                self.syncSessionUIState()
                if outcome.shouldPruneOrphans {
                    let keepFiles = outcome.keepManifestFilenames.union(self.photos.compactMap(\.persistedFilename))
                    store.enqueuePruneOrphans(keeping: keepFiles)
                }
                if outcome.shouldSave { self.saveSessionNow() }
                if recoveredFromBackup { self.message = "已从备份恢复图库记录" }
                return
            }

            let worker = Task.detached(priority: .userInitiated) { () -> [RestoreEntryResult] in
                var items: [RestoreEntryResult] = []
                items.reserveCapacity(persisted.count)
                for entry in persisted {
                    if Task.isCancelled { return [] }
                    switch store.inspectMediaFile(filename: entry.filename) {
                    case .available(let url):
                        if let source = try? SourceImage(url: url, ownsCopy: false) {
                            if Task.isCancelled { return [] }
                            items.append(.loaded(entry, source, source.embeddedPreview()))
                        } else {
                            items.append(.unreadable(entry))
                        }
                    case .temporarilyUnreadable:
                        items.append(.unreadable(entry))
                    case .missing:
                        items.append(.missing)
                    }
                }
                return items
            }
            let results: [RestoreEntryResult] = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, self.sessionState.libraryEpoch == restoreEpoch else { return }
            self.restoreSessionTask = nil

            let existingIDs = Set(self.photos.map(\.id))
            var restored: [Photo] = []
            var retainedUnreadable: [PersistedPhoto] = []
            var hadMissingEntries = false

            for item in results {
                switch item {
                case .loaded(let entry, let source, let preview):
                    guard !existingIDs.contains(entry.id) else { continue }
                    var restoredLook = entry.look
                    if !self.isDenoiseModelAvailable(restoredLook.denoise.model) {
                        restoredLook.denoise.model = self.preferredDenoiseModelID
                    }
                    let filmID = validFilmIDs.contains(entry.filmID) ? entry.filmID : fallbackFilmID
                    let photo = Photo(
                        phase: .placeholder,
                        placeholder: preview,
                        traceID: nil,
                        id: entry.id,
                        source: source,
                        persistedFilename: entry.filename,
                        name: entry.name,
                        look: restoredLook,
                        filmID: filmID,
                        sheetVertical: entry.sheetVertical,
                        sheetCrop: entry.sheetCrop
                    )
                    restored.append(photo)
                case .unreadable(let entry):
                    retainedUnreadable.append(entry)
                case .missing:
                    hadMissingEntries = true
                }
            }

            if !restored.isEmpty {
                self.photos.insert(contentsOf: restored, at: 0)
                if self.currentID == nil {
                    let targetID = savedCurrentID.flatMap { id in self.photos.contains(where: { $0.id == id }) ? id : nil }
                        ?? self.photos.first?.id
                    if let targetID {
                        self.isApplyingRestoredState = true
                        self.selectPhoto(targetID)
                        self.isApplyingRestoredState = false
                    }
                }
                self.decodeNext()
            }

            let outcome = self.sessionState.finishRestore(
                retainedUnreadable: retainedUnreadable,
                hadMissingEntries: hadMissingEntries || recoveredFromBackup || !unindexedMediaFilenames.isEmpty,
                allowOrphanPrune: allowOrphanPrune
            )
            self.syncSessionUIState()
            if outcome.shouldPruneOrphans {
                let keepFiles = outcome.keepManifestFilenames.union(self.photos.compactMap(\.persistedFilename))
                store.enqueuePruneOrphans(keeping: keepFiles)
            }
            if outcome.shouldSave {
                self.saveSessionNow()
            }
            if recoveredFromBackup {
                if !unindexedMediaFilenames.isEmpty {
                    self.message = "已从备份恢复图库，并找回 \(unindexedMediaFilenames.count) 张未记录的本地照片"
                } else {
                    self.message = "已从备份恢复图库记录"
                }
            } else if !unindexedMediaFilenames.isEmpty {
                self.message = "已恢复 \(unindexedMediaFilenames.count) 张上次未完成保存的照片"
            }
        }
    }

    func retryManifestLoad() {
        guard manifestLoadFailed, restoreSessionTask == nil, rebuildLibraryTask == nil else { return }
        restorePersistedSession()
    }

    /// Rebuilds the persisted manifest index from existing files in `Media/` when both primary and
    /// backup manifests were lost, without deleting any existing media files.
    func rebuildLibraryFromDisk() {
        guard manifestLoadFailed, recoverableMediaCount > 0, !isRebuildingLibrary,
              restoreSessionTask == nil, let runtime else { return }

        isRebuildingLibrary = true
        let store = PhotoLibraryStore.shared
        let fallbackFilmID = runtime.films.first?.id ?? ""
        let rebuildEpoch = sessionState.libraryEpoch

        rebuildLibraryTask?.cancel()
        rebuildLibraryTask = Task { [weak self] in
            enum RebuildEntryResult {
                case loaded(PersistedPhoto, SourceImage, UIImage?)
                case unreadable(PersistedPhoto)
                case missing
            }

            let scanResult = await store.listMediaFilenamesAsync()
            guard let self, !Task.isCancelled, self.sessionState.libraryEpoch == rebuildEpoch else { return }

            let filenames: [String]
            switch scanResult {
            case .success(let names):
                filenames = names
            case .failure(let error):
                self.rebuildLibraryTask = nil
                self.isRebuildingLibrary = false
                self.message = "无法读取本地媒体目录：\(error.localizedDescription)"
                return
            }

            let entries: [PersistedPhoto] = filenames.map { filename in
                let baseName = (filename as NSString).deletingPathExtension
                var defaultLook = Look()
                defaultLook.denoise.model = self.preferredDenoiseModelID
                return PersistedPhoto(
                    id: UUID(),
                    filename: filename,
                    name: baseName.isEmpty ? filename : baseName,
                    filmID: fallbackFilmID,
                    look: defaultLook,
                    sheetVertical: false,
                    sheetCrop: SheetCrop()
                )
            }

            self.sessionState.beginRestore(persistedPhotos: entries)
            self.syncSessionUIState()

            let worker = Task.detached(priority: .userInitiated) { () -> [RebuildEntryResult] in
                var items: [RebuildEntryResult] = []
                items.reserveCapacity(entries.count)
                for entry in entries {
                    if Task.isCancelled { return [] }
                    switch store.inspectMediaFile(filename: entry.filename) {
                    case .available(let url):
                        if let source = try? SourceImage(url: url, ownsCopy: false) {
                            if Task.isCancelled { return [] }
                            items.append(.loaded(entry, source, source.embeddedPreview()))
                        } else {
                            items.append(.unreadable(entry))
                        }
                    case .temporarilyUnreadable:
                        items.append(.unreadable(entry))
                    case .missing:
                        items.append(.missing)
                    }
                }
                return items
            }
            let results: [RebuildEntryResult] = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, self.sessionState.libraryEpoch == rebuildEpoch else { return }
            self.rebuildLibraryTask = nil
            self.isRebuildingLibrary = false

            let existingFilenames = Set(self.photos.compactMap(\.persistedFilename))
            var rebuilt: [Photo] = []
            var retainedUnreadable: [PersistedPhoto] = []

            for item in results {
                switch item {
                case .loaded(let entry, let source, let preview):
                    guard !existingFilenames.contains(entry.filename) else { continue }
                    rebuilt.append(Photo(
                        phase: .placeholder,
                        placeholder: preview,
                        traceID: nil,
                        id: entry.id,
                        source: source,
                        persistedFilename: entry.filename,
                        name: entry.name,
                        look: entry.look,
                        filmID: entry.filmID,
                        sheetVertical: entry.sheetVertical,
                        sheetCrop: entry.sheetCrop
                    ))
                case .unreadable(let entry):
                    retainedUnreadable.append(entry)
                case .missing:
                    break
                }
            }

            if !rebuilt.isEmpty {
                self.photos.append(contentsOf: rebuilt)
                if self.currentID == nil, let firstID = self.photos.first?.id {
                    self.isApplyingRestoredState = true
                    self.selectPhoto(firstID)
                    self.isApplyingRestoredState = false
                }
                self.decodeNext()
            }

            _ = self.sessionState.finishRestore(
                retainedUnreadable: retainedUnreadable,
                hadMissingEntries: true,
                allowOrphanPrune: false
            )
            self.syncSessionUIState()
            self.saveSessionNow()
            self.message = "已重建图库索引，恢复 \(rebuilt.count) 张照片"
        }
    }

    func retryUnreadablePhotos() {
        guard !isRetryingUnreadable, !sessionState.isRestoring, !sessionState.isManifestLoadFailed,
              let runtime else { return }
        let candidates = sessionState.retainedUnreadablePhotos
        guard !candidates.isEmpty else { return }

        isRetryingUnreadable = true
        let store = PhotoLibraryStore.shared
        let fallbackFilmID = runtime.films.first?.id ?? ""
        let validFilmIDs = Set(runtime.films.map(\.id))
        let retryEpoch = sessionState.libraryEpoch

        retryUnreadableTask?.cancel()
        retryUnreadableTask = Task { [weak self] in
            enum RetryEntryResult {
                case loaded(PersistedPhoto, SourceImage, UIImage?)
                case unreadable(PersistedPhoto)
                case missing
            }

            let worker = Task.detached(priority: .userInitiated) { () -> [RetryEntryResult] in
                var items: [RetryEntryResult] = []
                items.reserveCapacity(candidates.count)
                for entry in candidates {
                    if Task.isCancelled { return [] }
                    switch store.inspectMediaFile(filename: entry.filename) {
                    case .available(let url):
                        if let source = try? SourceImage(url: url, ownsCopy: false) {
                            if Task.isCancelled { return [] }
                            items.append(.loaded(entry, source, source.embeddedPreview()))
                        } else {
                            items.append(.unreadable(entry))
                        }
                    case .temporarilyUnreadable:
                        items.append(.unreadable(entry))
                    case .missing:
                        items.append(.missing)
                    }
                }
                return items
            }
            let results: [RetryEntryResult] = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !Task.isCancelled, self.sessionState.libraryEpoch == retryEpoch else { return }
            self.retryUnreadableTask = nil
            self.isRetryingUnreadable = false

            let existingIDs = Set(self.photos.map(\.id))
            var recovered: [Photo] = []
            var stillUnreadable: [PersistedPhoto] = []
            var hadMissingEntries = false

            for item in results {
                switch item {
                case .loaded(let entry, let source, let preview):
                    guard !existingIDs.contains(entry.id) else { continue }
                    var restoredLook = entry.look
                    if !self.isDenoiseModelAvailable(restoredLook.denoise.model) {
                        restoredLook.denoise.model = self.preferredDenoiseModelID
                    }
                    let filmID = validFilmIDs.contains(entry.filmID) ? entry.filmID : fallbackFilmID
                    recovered.append(Photo(
                        phase: .placeholder,
                        placeholder: preview,
                        traceID: nil,
                        id: entry.id,
                        source: source,
                        persistedFilename: entry.filename,
                        name: entry.name,
                        look: restoredLook,
                        filmID: filmID,
                        sheetVertical: entry.sheetVertical,
                        sheetCrop: entry.sheetCrop
                    ))
                case .unreadable(let entry):
                    stillUnreadable.append(entry)
                case .missing:
                    hadMissingEntries = true
                }
            }

            if !recovered.isEmpty {
                self.photos.append(contentsOf: recovered)
                if self.currentID == nil, let firstID = self.photos.first?.id {
                    self.isApplyingRestoredState = true
                    self.selectPhoto(firstID)
                    self.isApplyingRestoredState = false
                }
                self.decodeNext()
            }

            let outcome = self.sessionState.finishRetryUnreadable(
                stillUnreadable: stillUnreadable,
                recoveredCount: recovered.count,
                hadMissingEntries: hadMissingEntries
            )
            self.syncSessionUIState()
            if outcome.shouldSave {
                self.saveSessionNow()
            }

            if !recovered.isEmpty && stillUnreadable.isEmpty {
                self.message = "已重新加载 \(recovered.count) 张照片"
            } else if !recovered.isEmpty {
                self.message = "已恢复 \(recovered.count) 张，仍有 \(stillUnreadable.count) 张无法读取"
            } else if !stillUnreadable.isEmpty {
                self.message = "仍有 \(stillUnreadable.count) 张照片暂时无法读取"
            }
        }
    }

    func retryPendingSessionSave() {
        let store = PhotoLibraryStore.shared
        if !store.enqueueRetryFailedSave(), hasUnsavedSessionChanges {
            saveSessionNow()
        }
    }

    private func makePersistedSession() -> PersistedSession {
        let active: [PersistedPhoto] = photos.compactMap { photo in
            guard let filename = photo.persistedFilename else { return nil }
            return PersistedPhoto(
                id: photo.id,
                filename: filename,
                name: photo.name,
                filmID: photo.filmID,
                look: photo.look,
                sheetVertical: photo.sheetVertical,
                sheetCrop: photo.sheetCrop
            )
        }
        return PersistedSession(
            version: 1,
            currentID: currentID,
            exportOptions: exportOptions,
            photos: sessionState.mergedPersistedPhotos(active: active)
        )
    }

    func scheduleSessionSave() {
        guard !isApplyingRestoredState, runtime != nil, startupError == nil else { return }
        if sessionState.isRestoring {
            _ = sessionState.consumeSavePermission(isUserMutation: true)
            return
        }
        guard sessionState.isReady else { return }
        saveSessionTask?.cancel()
        saveSessionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveSessionNow(reason: .userEdit)
        }
    }

    func saveSessionNow(reason: SaveReason = .userEdit) {
        guard runtime != nil, startupError == nil else { return }
        saveSessionTask?.cancel()
        saveSessionTask = nil
        guard sessionState.consumeSavePermission(isUserMutation: reason == .userEdit) else { return }
        let store = PhotoLibraryStore.shared
        let revision = store.allocateRevision()
        let snapshot = makePersistedSession()
        store.enqueueSave(snapshot, revision: revision)
    }

    func clearAllPhotos() {
        cancelExport()
        clearExportResult()
        restoreSessionTask?.cancel()
        restoreSessionTask = nil
        retryUnreadableTask?.cancel()
        retryUnreadableTask = nil
        isRetryingUnreadable = false
        rebuildLibraryTask?.cancel()
        rebuildLibraryTask = nil
        isRebuildingLibrary = false
        exportOptionsEditedByUser = false
        cancelImport()
        activeDecodeProgress?.cancel()
        activeDecodeProgress = nil
        saveSessionTask?.cancel()
        saveSessionTask = nil
        activePreviewLoadProgress?.cancel()
        activePreviewLoadProgress = nil
        previewLoadTask?.cancel()
        previewLoadTask = nil
        invalidatePreviewPipeline(bumpSourceRevision: true)
        renderTask?.cancel()
        renderTask = nil
        renderGeneration += 1
        adjustmentGeneration = nil
        adjustmentPending = false
        renderStatusTask?.cancel()
        renderIndicatorTask?.cancel()
        importQueue.cancel(keyPrefix: "import-")
        thumbQueue.cancel(keyPrefix: "thumb-")
        queue.cancel(keyPrefix: "strip-")
        queue.cancel(keyPrefix: "preview-original")
        queue.cancel(keyPrefix: "preview")
        queue.cancel(keyPrefix: "photo-preview")

        let currentFilenames = photos.compactMap(\.persistedFilename)
        let clear = sessionState.beginClearAll(currentPhotoFilenames: currentFilenames)
        syncSessionUIState()

        photos = []
        selection = []
        heavyCacheLRU.removeAll()
        isPhotoGridMode = false
        lastBatch = nil
        thumbs.removeAll()
        deferredStripIDs.removeAll()
        pendingStripRefreshAfterDecode.removeAll()
        activeDecodeToken = nil
        activeDecodePhotoID = nil
        decoding = false
        currentID = nil
        previewBuffer = nil
        preWatermarkResult = nil
        watermarkTask?.cancel(); watermarkTask = nil
        watermarkThumbsTask?.cancel(); watermarkThumbsTask = nil
        watermarkStyleThumbs = [:]
        original = nil
        result = nil
        currentPose = nil
        currentDepthSource = nil
        currentPortraitFaceCount = nil
        currentPortraitBodyCount = nil
        isBlemishSpotTapActive = false
        blemishTapIndicatorPoint = nil
        isRendering = false
        renderStatus = .idle
        photoToken += 1

        let store = PhotoLibraryStore.shared
        let revision = store.allocateRevision()
        let emptySession = makePersistedSession()
        store.enqueueClearLibrary(
            removing: clear.filenamesToDelete,
            saving: emptySession,
            revision: revision,
            sweepUnindexedMedia: clear.sweepUnindexedMedia
        )
    }

    func libraryStorageBytesAsync() async -> Int64 {
        await PhotoLibraryStore.shared.storageBytesAsync()
    }

    func reloadModelInventory() {
        ModelSpec.ensureExternalDirectoryExists()
        do {
            let specs = try ModelSpec.manifest()
            let statuses = try ModelSpec.inventoryStatuses(
                externalRoot: externalModelsDirectory,
                bundledRoot: modelsDirectory
            )
            var sizes: [String: Int64] = [:]
            for spec in specs where statuses[spec.id] == .external {
                if let bytes = ModelStore.externalModelSizeBytes(for: spec) {
                    sizes[spec.id] = bytes
                }
            }
            modelSpecs = specs
            modelStatuses = statuses
            modelInventory = statuses.mapValues(\.isInstalled)
            modelSizes = sizes
            modelInventoryError = nil
        } catch {
            modelSpecs = []
            modelStatuses = [:]
            modelInventory = [:]
            modelSizes = [:]
            modelInventoryError = describeError(error)
        }
    }

    var denoiseModelSpecs: [ModelSpec] {
        modelSpecs.filter(\.isDenoiseModel)
    }

    var depthModelSpec: ModelSpec? {
        modelSpecs.first(where: \.isDepthModel)
    }

    var skinRetouchModelSpec: ModelSpec? {
        modelSpecs.first(where: \.isSkinRetouchModel)
    }

    var superResModelSpec: ModelSpec? {
        modelSpecs.first(where: \.isSuperResModel)
    }

    var downloadableSuperResSpec: ModelSpec? {
        modelSpecs.first(where: { $0.isSuperResModel && $0.downloadURL != nil })
    }

    var activeSuperResModelName: String {
        SuperRes.activeModelDisplayName
    }

    var preferredDenoiseModelID: String {
        if modelInventory["drunet_rgb_512"] == true { return "drunet_rgb_512" }
        if let first = denoiseModelSpecs.first(where: { modelInventory[$0.id] == true }) { return first.id }
        return denoiseModelSpecs.first?.id ?? "drunet_rgb_512"
    }

    var hasAnyDenoiseModel: Bool {
        denoiseModelSpecs.contains { modelInventory[$0.id] == true }
    }

    var isDepthModelAvailable: Bool {
        depthModelSpec.map { modelInventory[$0.id] == true } ?? false
    }

    var isSkinRetouchModelAvailable: Bool {
        skinRetouchModelSpec.map { modelInventory[$0.id] == true } ?? false
    }

    var isSuperResModelAvailable: Bool {
        SuperRes.isModelAvailable
    }

    func estimatedPostCropSize(for photo: Photo, maxEdge: Int = 0) -> (width: Int, height: Int) {
        var base = photo.source.estimatedSize(maxEdge: maxEdge)
        let p = photo.look.perspective
        if p.quarter_turns % 2 != 0 {
            base = (base.height, base.width)
        }
        var w = Double(max(2, base.width))
        var h = Double(max(2, base.height))
        if let aspect = p.aspect, aspect > 0.05 {
            let curAspect = w / h
            if curAspect > aspect {
                w = h * aspect
            } else {
                h = w / aspect
            }
        }
        let z = max(1.0, p.zoom)
        w /= z
        h /= z
        return (max(2, Int(w.rounded())), max(2, Int(h.rounded())))
    }

    func isDenoiseModelAvailable(_ id: String) -> Bool {
        modelInventory[id] == true
    }

    func modelSource(_ id: String) -> ModelSource {
        modelStatuses[id] ?? .missing
    }

    func modelDisplayName(_ id: String) -> String {
        switch id {
        case "drunet_rgb_512": "DRUNet RGB 512"
        case "nafnet_rgb_512": "NAFNet RGB 512"
        case "depth_anything_v2_small": "Depth Anything V2 Small"
        case "face_parsing_512": "BiSeNet 人脸分割 512"
        case "skin_retouch_512": "AI 祛痘精修 512"
        case "purephoto_span_x4": "PurePhoto-SPAN 4×（16-bit P3）"
        default: id
        }
    }

    func denoiseModelDisplayName(_ id: String) -> String {
        modelDisplayName(id)
    }

    func downloadModel(_ spec: ModelSpec) {
        guard downloadingModelID == nil, !isImportingModel, let url = spec.downloadURL else { return }
        downloadingModelID = spec.id
        modelDownloadProgress = 0
        modelDownloadDetail = "正在连接…"
        modelDownloader.start(
            url: url,
            expectedSHA256: spec.sha256,
            onProgress: { [weak self] fraction, written, expected in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingModelID == spec.id else { return }
                    self.modelDownloadProgress = fraction
                    if expected > 0 {
                        let wText = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                        let eText = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
                        self.modelDownloadDetail = "\(wText) / \(eText)"
                    } else {
                        self.modelDownloadDetail = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                    }
                }
            },
            onCompletion: { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.downloadingModelID = nil
                    self.modelDownloadProgress = 0
                    self.modelDownloadDetail = ""
                    switch result {
                    case .success:
                        self.handleModelInventoryChanged(affectedSpec: spec)
                        self.message = "已下载并安装：\(self.modelDisplayName(spec.id))"
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        if self.look.bokeh.isActive || self.look.denoise.enabled || self.look.portrait.isActive {
                            self.editRevision &+= 1
                            self.scheduleRender()
                        }
                    case .failure(HookError.cancelled):
                        self.message = "已取消下载"
                    case .failure(let error):
                        self.message = "下载模型失败：\(error.localizedDescription)"
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                }
            }
        )
    }

    private func handleModelInventoryChanged(affectedSpec: ModelSpec?) {
        modelRevision &+= 1
        DepthModelCache.shared.invalidate()
        PortraitRetouch.invalidateExternalModels()
        SuperRes.invalidateModelCache()
        PipelineStageCache.shared.invalidateAll()
        reloadModelInventory()

        // Depth model change (install, replace, import, or delete): invalidate all non-hardware depth
        // analyses so replaced AI models or bundled fallbacks never reuse stale depth maps.
        if affectedSpec == nil || affectedSpec?.isDepthModel == true {
            for i in photos.indices where photos[i].depthMap != nil && photos[i].depthMap?.source != .hardwareDisparity {
                photos[i].depthMap = nil
            }
            if currentDepthSource != nil && currentDepthSource != .hardwareDisparity {
                currentDepthSource = nil
            }
        }

        // BiSeNet face-parsing model change: invalidate cached portrait analyses so Vision-only
        // analyses upgrade to BiSeNet after install and stale BiSeNet masks are purged after delete.
        if affectedSpec == nil || affectedSpec?.isFaceParsingModel == true {
            for i in photos.indices where photos[i].portraitAnalysis != nil {
                photos[i].portraitAnalysis = nil
            }
            currentPortraitFaceCount = nil
            currentPortraitBodyCount = nil
        }

        if (affectedSpec == nil || affectedSpec?.isSuperResModel == true) && !isSuperResModelAvailable {
            look.superRes.enabled = false
        }
        if let spec = affectedSpec, spec.isDenoiseModel, look.denoise.model == spec.id, !isDenoiseModelAvailable(spec.id) {
            if hasAnyDenoiseModel {
                look.denoise.model = preferredDenoiseModelID
            } else {
                look.denoise.enabled = false
            }
        } else if !isDenoiseModelAvailable(look.denoise.model) && hasAnyDenoiseModel {
            look.denoise.model = preferredDenoiseModelID
        }
    }

    func cancelModelDownload() {
        modelDownloader.cancel()
        downloadingModelID = nil
        modelDownloadProgress = 0
        modelDownloadDetail = ""
    }

    func importModelFile(from url: URL) {
        guard !isImportingModel else { return }
        isImportingModel = true
        Task { [weak self] in
            let outcome: Result<[String], Error> = await Task.detached(priority: .userInitiated) {
                Result { try ModelStore.importModel(from: url) }
            }.value
            guard let self else { return }
            self.isImportingModel = false
            switch outcome {
            case .success(let names):
                self.handleModelInventoryChanged(affectedSpec: nil)
                let joined = names.joined(separator: "、")
                self.message = "已导入模型：\(joined)"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if self.look.bokeh.isActive || self.look.denoise.enabled || self.look.portrait.isActive {
                    self.editRevision &+= 1
                    self.scheduleRender()
                }
            case .failure(let error):
                self.message = "导入模型失败：\(error.localizedDescription)"
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    func deleteExternalModel(_ spec: ModelSpec) {
        do {
            try ModelStore.deleteExternalModel(for: spec)
            handleModelInventoryChanged(affectedSpec: spec)
            message = "已删除外置模型：\(modelDisplayName(spec.id))"
            if look.bokeh.isActive || look.denoise.enabled || look.portrait.isActive {
                editRevision &+= 1
                scheduleRender()
            }
        } catch {
            message = "删除模型失败：\(error.localizedDescription)"
        }
    }

    func setBokehFocus(normalizedPoint: CGPoint) {
        let x = min(1, max(0, normalizedPoint.x))
        let y = min(1, max(0, normalizedPoint.y))
        var next = look.bokeh
        next.focusX = Float(x)
        next.focusY = Float(y)
        if !next.enabled { next.enabled = true }
        look.bokeh = next
        focusIndicatorPoint = CGPoint(x: x, y: y)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        focusIndicatorTask?.cancel()
        focusIndicatorTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard !Task.isCancelled else { return }
            self?.focusIndicatorPoint = nil
        }
    }

    func addBlemishSpot(normalizedPoint: CGPoint) {
        let x = Float(min(1, max(0, normalizedPoint.x)))
        let y = Float(min(1, max(0, normalizedPoint.y)))
        var next = look.portrait
        if !next.enabled { next.enabled = true }
        next.blemishSpots.append(BlemishSpot(x: x, y: y, radius: blemishSpotSize.normalizedRadius))
        look.portrait = next
        blemishTapIndicatorPoint = CGPoint(x: CGFloat(x), y: CGFloat(y))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        blemishIndicatorTask?.cancel()
        blemishIndicatorTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            self?.blemishTapIndicatorPoint = nil
        }
    }

    func undoLastBlemishSpot() {
        guard !look.portrait.blemishSpots.isEmpty else { return }
        look.portrait.blemishSpots.removeLast()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func describeError(_ error: Error) -> String {
        if let hookError = error as? HookError {
            switch hookError {
            case .missing(let id): return "缺少降噪模型：\(id)"
            case .shape: return "模型输出格式不兼容或包含无效数值"
            case .unsafeWarp: return "透视矫正角度过大或投影不稳定，请调小角度或强度"
            case .invalid: return "参数或图像缓冲区无效"
            case .storage: return "显存或临时文件映射失败"
            case .cancelled: return "已取消"
            }
        }
        return error.localizedDescription
    }

    private func stageDisplayName(_ stage: String) -> String {
        switch stage {
        case "capture": "读取 RAW"
        case "denoise": "AI 降噪"
        case "depth": "深度估计"
        case "bokeh": "光学虚化"
        case "film": "胶片显影"
        case "analysis": "透视分析"
        case "geometry": "几何透视"
        case "portrait_detect": "人脸识别"
        case "portrait": "人像精修"
        case "super_res": "AI 超分"
        case "output": "渲染与输出"
        default: stage
        }
    }

    private func depthQualityRank(_ source: DepthSourceKind) -> Int {
        switch source {
        case .personSegmentation: 0
        case .aiDepthModel: 1
        case .hardwareDisparity: 2
        }
    }

    private func recordAnalyzedPose(
        _ pose: Pose,
        for photoID: UUID,
        expectedSourceRevision: UInt64?,
        expectedIndigoModeVersion: UInt64,
        isIndigo: Bool
    ) {
        guard !isIndigo || indigoModeVersion == expectedIndigoModeVersion else { return }
        if let expectedSourceRevision {
            guard currentID == photoID && sourceRevision == expectedSourceRevision else { return }
        }
        if let i = photos.firstIndex(where: { $0.id == photoID }) {
            photos[i].analyzedPose = pose
        }
        if currentID == photoID {
            currentPose = pose
        }
    }

    private func recordDepthMap(
        _ depth: DepthMapData,
        for photoID: UUID,
        expectedSourceRevision: UInt64?,
        expectedIndigoModeVersion: UInt64,
        expectedModelRevision: UInt64,
        isIndigo: Bool
    ) {
        guard modelRevision == expectedModelRevision else { return }
        guard !isIndigo || indigoModeVersion == expectedIndigoModeVersion else { return }
        if let expectedSourceRevision {
            guard currentID == photoID && sourceRevision == expectedSourceRevision else { return }
        }
        if let i = photos.firstIndex(where: { $0.id == photoID }) {
            if let existing = photos[i].depthMap,
               depthQualityRank(depth.source) < depthQualityRank(existing.source) {
                return
            }
            photos[i].depthMap = depth
            touchAndEvictHeavyPhotoCaches(keeping: photoID)
        }
        if currentID == photoID {
            currentDepthSource = depth.source
        }
    }

    private func recordPortraitAnalysis(
        _ analysis: PortraitFaceAnalysis,
        for photoID: UUID,
        expectedSourceRevision: UInt64?,
        expectedIndigoModeVersion: UInt64,
        expectedModelRevision: UInt64,
        isIndigo: Bool
    ) {
        guard modelRevision == expectedModelRevision else { return }
        guard !isIndigo || indigoModeVersion == expectedIndigoModeVersion else { return }
        if let expectedSourceRevision {
            guard currentID == photoID && sourceRevision == expectedSourceRevision else { return }
        }
        if let i = photos.firstIndex(where: { $0.id == photoID }) {
            if let existing = photos[i].portraitAnalysis, existing.geometryKey == analysis.geometryKey {
                if existing.usedBiSeNet && !analysis.usedBiSeNet { return }
                if existing.personMask?.isAccurate == true && analysis.personMask?.isAccurate != true && !analysis.usedBiSeNet {
                    return
                }
            }
            photos[i].portraitAnalysis = analysis
            touchAndEvictHeavyPhotoCaches(keeping: photoID)
        }
        if currentID == photoID {
            currentPortraitFaceCount = analysis.faceCount
            currentPortraitBodyCount = analysis.bodyCount
        }
    }

    func lockCurrentPoseToManual() {
        guard let pose = currentPose else { return }
        let s = look.perspective.mode == .manual ? 1.0 : look.perspective.strength
        let effPitch = (look.perspective.mode == .horizontal ? 0 : (look.perspective.manual_pitch ?? pose.pitch_deg)) * s
        let effRoll = (look.perspective.manual_roll ?? pose.roll_deg) * s
        let effYaw = (look.perspective.mode == .vertical ? 0 : (look.perspective.manual_yaw ?? pose.yaw_deg)) * s
        var next = look.perspective
        next.mode = .manual
        next.strength = 1.0
        next.manual_pitch = min(45, max(-45, effPitch))
        next.manual_roll = min(45, max(-45, effRoll))
        next.manual_yaw = min(45, max(-45, effYaw))
        look.perspective = next
        message = "已锁定为手动角度，导出时将保持一致"
    }

    func clearManualPerspectiveAngles() {
        look.perspective.manual_pitch = nil
        look.perspective.manual_roll = nil
        look.perspective.manual_yaw = nil
    }

    func enterCompositionMode() {
        guard currentPhoto != nil else { return }
        compositionSnapshot = look.perspective
        let hadCrop = look.perspective.aspect != nil || look.perspective.zoom != 1.0
            || look.perspective.pan_x != 0.0 || look.perspective.pan_y != 0.0
        isCompositionMode = true
        if hadCrop {
            scheduleRender()
        } else if look.watermark != nil, let base = preWatermarkResult {
            watermarkTask?.cancel()
            result = base
        }
    }

    func cancelCompositionMode() {
        let hadCrop = compositionSnapshot.map {
            $0.aspect != nil || $0.zoom != 1.0 || $0.pan_x != 0.0 || $0.pan_y != 0.0
        } ?? false
        isCompositionMode = false
        if let snapshot = compositionSnapshot {
            let same = (look.perspective == snapshot)
            look.perspective = snapshot
            if same && hadCrop {
                scheduleRender()
            } else if same && look.watermark != nil {
                applyWatermarkToCurrentPreview()
            }
        }
        compositionSnapshot = nil
    }

    func commitCompositionMode() {
        compositionSnapshot = nil
        isCompositionMode = false
        scheduleRender()
    }

    func resetComposition() {
        look.resetPerspective()
    }

    private func makePhotoOptions(
        look: Look,
        route: RawRoute,
        photoID: UUID,
        interactiveQuality: Bool = false,
        stageContext: StageSourceContext? = nil,
        allowAnalysisWriteback: Bool = true,
        onProgress: ((String, Double) -> Void)? = nil
    ) -> PhotoOptions {
        var o = PhotoOptions()
        o.denoise = (route == .cameraRaw) ? look.denoise : DenoiseConfig()
        o.perspective = look.perspective
        o.bokeh = look.bokeh
        o.portrait = look.portrait
        o.superRes = look.superRes
        o.interactiveQuality = interactiveQuality
        o.stageContext = stageContext
        o.models = modelsDirectory
        let targetPhoto = photos.first(where: { $0.id == photoID })
        let isIndigo = targetPhoto?.source.isIndigoDNG == true
        let expectedSourceRev: UInt64? = stageContext?.sourceRevision ?? (currentID == photoID ? sourceRevision : nil)
        let expectedIndigoVer = stageContext?.indigoModeVersion ?? indigoModeVersion
        let expectedModelRev = modelRevision
        o.cachedPose = targetPhoto?.analyzedPose
        if let cachedDepth = targetPhoto?.depthMap {
            // If user installed the AI depth model after a fallback estimate, re-estimate to upgrade quality.
            if cachedDepth.source == .personSegmentation && isDepthModelAvailable {
                o.cachedDepthMap = nil
            } else {
                o.cachedDepthMap = cachedDepth
            }
        }
        o.cachedPortraitAnalysis = targetPhoto?.portraitAnalysis
        o.progress = onProgress
        if allowAnalysisWriteback {
            o.analyzed = { [weak self] pose in
                Task { @MainActor [weak self] in
                    self?.recordAnalyzedPose(
                        pose,
                        for: photoID,
                        expectedSourceRevision: expectedSourceRev,
                        expectedIndigoModeVersion: expectedIndigoVer,
                        isIndigo: isIndigo
                    )
                }
            }
            o.onDepthEstimated = { [weak self] depth in
                Task { @MainActor [weak self] in
                    self?.recordDepthMap(
                        depth,
                        for: photoID,
                        expectedSourceRevision: expectedSourceRev,
                        expectedIndigoModeVersion: expectedIndigoVer,
                        expectedModelRevision: expectedModelRev,
                        isIndigo: isIndigo
                    )
                }
            }
            o.onPortraitAnalyzed = { [weak self] analysis in
                Task { @MainActor [weak self] in
                    self?.recordPortraitAnalysis(
                        analysis,
                        for: photoID,
                        expectedSourceRevision: expectedSourceRev,
                        expectedIndigoModeVersion: expectedIndigoVer,
                        expectedModelRevision: expectedModelRev,
                        isIndigo: isIndigo
                    )
                }
            }
        }
        return o
    }

    /// Toasts clear themselves: confirmations quickly, errors a bit later.
    private func scheduleMessageDismiss() {
        messageTask?.cancel()
        guard let text = message else { return }
        let isError = text.contains("：") || text.contains("失败") || text.contains("无法")
        let nanos: UInt64 = isError ? 6_000_000_000 : 2_500_000_000
        messageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.message == text else { return }
            self.message = nil
        }
    }

    // MARK: Current photo

    var currentIndex: Int? { photos.firstIndex { $0.id == currentID } }
    var currentPhoto: Photo? { currentIndex.map { photos[$0] } }
    var currentRawRoute: RawRoute { currentPhoto?.rawRoute ?? .standard }
    var source: SourceImage? { currentIndex.map { photos[$0].source } }
    private var thumbBuffer: PixelBuffer? { currentIndex.flatMap { photos[$0].thumb } }

    @discardableResult
    func selectAdjacentPhoto(delta: Int) -> Bool {
        guard let i = currentIndex else { return false }
        let next = i + delta
        guard photos.indices.contains(next) else { return false }
        UISelectionFeedbackGenerator().selectionChanged()
        selectPhoto(photos[next].id)
        return true
    }

    func dismissRenderError() {
        if case .error = renderStatus {
            renderStatus = .idle
        }
    }

    private func setRenderReady(duration: TimeInterval) {
        renderStatusTask?.cancel()
        let status = RenderStatus.ready(duration: max(0.05, duration))
        renderStatus = status
        renderStatusTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self, self.renderStatus == status else { return }
            self.renderStatus = .idle
        }
    }

    private func setRenderError(_ text: String) {
        renderStatusTask?.cancel()
        renderStatus = .error(text)
    }

    private func commit() {
        guard let i = currentIndex else { return }
        photos[i].look = look
        if let film = selectedFilm { photos[i].filmID = film.id }
        scheduleSessionSave()
    }

    // MARK: Importing

    @ObservationIgnored private var copying = false
    @ObservationIgnored private var decoding = false

    func cancelImportAndPreview() {
        cancelImport()
        if isRendering, currentPhoto?.traceID != nil { stopFirstPreview() }
    }

    func cancelImport() {
        let task = importTask
        importTask = nil
        importReadToken = nil
        importTaskToken = nil
        copying = false
        importProgress = nil
        importProgressFraction = nil
        task?.cancel()
    }

    func stopFirstPreview() {
        guard let i = currentIndex, photos[i].traceID != nil else { return }
        if canCancelCurrentDecode {
            cancelCurrentDecode()
            return
        }
        // Invalidate queued completions even if the render worker is still draining.
        photoToken += 1
        renderGeneration += 1
        invalidatePreviewPipeline(bumpSourceRevision: false)
        activePreviewLoadProgress?.cancel()
        activePreviewLoadProgress = nil
        previewLoadTask?.cancel()
        previewLoadTask = nil
        renderTask?.cancel()
        renderTask = nil
        adjustmentGeneration = nil
        adjustmentPending = false
        queue.cancel(keyPrefix: "preview-original")
        queue.cancel(keyPrefix: "preview")
        queue.cancel(keyPrefix: "photo-preview")
        photos[i].phase = .cancelled
        renderStatus = .idle
        isRendering = false
    }

    func cancelCurrentDecode() {
        guard let i = currentIndex, activeDecodePhotoID == photos[i].id,
              case .decoding = photos[i].phase else { return }
        activeDecodeProgress?.cancel()
        importQueue.cancel(keyPrefix: "import-\(photos[i].id)")
        photos[i].phase = .cancelled
        renderStatus = .idle
        isRendering = false
    }

    var canCancelCurrentDecode: Bool {
        guard let photo = currentPhoto, case .decoding = photo.phase else { return false }
        return activeDecodePhotoID == photo.id
    }

    func retryCurrentDecode() {
        guard let i = currentIndex, case .cancelled = photos[i].phase else { return }
        photos[i].phase = photos[i].ready ? .ready : .placeholder
        selectPhoto(photos[i].id)
    }

    // One producer and one serial consumer. Do not enqueue the whole batch ahead of previews.
    func importBatch(count: Int, copy: @escaping @MainActor (Int, @escaping ImportReport) async throws -> (URL, String)) {
        guard canImportPhotos else {
            message = isRestoringSession ? "正在恢复上次图库，请稍候再导入" : "请先恢复或清空当前图库后再导入新照片"
            return
        }
        guard !copying, let film = runtime?.films.first?.id else {
            message = "请稍后再导入"
            return
        }
        copying = true
        let batchEpoch = sessionState.libraryEpoch
        let token = UUID()
        importTaskToken = token
        let trace = OSSignpostID(log: rawLog)
        os_signpost(.event, log: rawLog, name: "Selected", signpostID: trace)
        importProgressFraction = nil
        importProgress = "正在读取所选照片…"
        importTask = Task {
            defer {
                if self.importTaskToken == token {
                    self.copying = false
                    self.importProgress = nil
                    self.importProgressFraction = nil
                    self.importReadToken = nil
                    self.importTask = nil
                    self.importTaskToken = nil
                    self.decodeNext()
                }
            }
            let store = PhotoLibraryStore.shared
            var first = true
            var failures = [String]()
            for index in 0..<count {
                if Task.isCancelled || self.sessionState.libraryEpoch != batchEpoch || !self.canImportPhotos { return }
                let prefix = count > 1 ? "\(index + 1)/\(count) · " : ""
                let readToken = UUID()
                importReadToken = readToken
                importProgress = prefix + "正在读取所选照片…"
                importProgressFraction = nil
                defer { if importReadToken == readToken { importReadToken = nil } }
                do {
                    let (stagedURL, name) = try await copy(index) { [weak editor = self] stage, value in
                        Task { @MainActor in
                            guard let editor, editor.importTaskToken == token, editor.importReadToken == readToken else { return }
                            editor.importProgress = prefix + stage
                            editor.importProgressFraction = value.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
                        }
                    }
                    if Task.isCancelled || self.sessionState.libraryEpoch != batchEpoch || !self.canImportPhotos {
                        store.enqueueDiscardStagedFile(at: stagedURL)
                        return
                    }
                    importReadToken = nil
                    importProgress = prefix + "正在读取照片信息…"
                    importProgressFraction = nil
                    if first { os_signpost(.event, log: rawLog, name: "LocalFile", signpostID: trace) }
                    let mediaURL = try await store.promoteStagedFile(at: stagedURL)
                    let filename = mediaURL.lastPathComponent
                    if Task.isCancelled || self.sessionState.libraryEpoch != batchEpoch || !self.canImportPhotos {
                        store.enqueueDiscardMedia(filename: filename)
                        return
                    }
                    let worker = Task.detached(priority: .userInitiated) {
                        do {
                            try Task.checkCancellation()
                            let source = try SourceImage(url: mediaURL, ownsCopy: false)
                            try Task.checkCancellation()
                            return (source, source.embeddedPreview())
                        } catch {
                            store.enqueueDiscardMedia(filename: filename)
                            throw error
                        }
                    }
                    let (source, image) = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    if Task.isCancelled || self.sessionState.libraryEpoch != batchEpoch || !self.canImportPhotos {
                        store.enqueueDiscardMedia(filename: filename)
                        return
                    }
                    var initial = Look()
                    initial.denoise.model = preferredDenoiseModelID
                    let photo = Photo(placeholder: image, traceID: first ? trace : nil,
                                      source: source, persistedFilename: filename,
                                      name: name, look: initial, filmID: film)
                    photos.append(photo)
                    saveSessionNow()
                    if first || currentID == nil { selectPhoto(photo.id) }
                    if first && image != nil {
                        os_signpost(.event, log: rawLog, name: "PlaceholderPublished", signpostID: trace)
                    }
                    first = false
                } catch {
                    if Task.isCancelled || self.sessionState.libraryEpoch != batchEpoch { return }
                    failures.append("第 \(index + 1) 张：\(error.localizedDescription)")
                }
            }
            if !failures.isEmpty, self.sessionState.libraryEpoch == batchEpoch {
                message = failures.joined(separator: "\n")
            }
        }
    }

    private func decodeNext() {
        // Strictly lazy on-demand decode: wait for active file copies to finish so I/O stays
        // uncontended, and only decode the currently selected photo (never eager background RAWs).
        guard !copying, !decoding, let runtime, !(isRendering && currentPhoto?.ready == true) else { return }
        guard let i = currentIndex, case .placeholder = photos[i].phase else { return }
        let decodeToken = UUID()
        let id = photos[i].id, source = photos[i].source
        let isIndigo = source.isIndigoDNG
        let cancellation = Progress(totalUnitCount: 1)
        activeDecodeProgress = cancellation
        activeDecodeToken = decodeToken
        activeDecodePhotoID = id
        decoding = true
        photos[i].phase = .decoding
        let pipeline = RawPipeline(rawValue: cameraRawPipeline) ?? .original
        let indigoMode = indigoColorMode
        let modeVersion = indigoModeVersion
        Task {
            defer {
                if activeDecodeToken == decodeToken {
                    activeDecodeToken = nil
                    activeDecodeProgress = nil
                    activeDecodePhotoID = nil
                    decoding = false
                }
                decodeNext()
            }
            guard !cancellation.isCancelled, photos.contains(where: { $0.id == id }) else { return }
            var route = RawRoute.standard
            let decoded = await importQueue.run(priority: currentID == id ? .preview : .strip,
                                                key: "import-\(id)", runtime: runtime, film: nil, look: Look(),
                                                input: {
                let buffer = try source.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: pipeline, indigoMode: indigoMode, cancellation: cancellation)
                route = RawRoute(buffer)
                return buffer
            }, finish: { ($0, route, $0.uiImage()) })
            guard !cancellation.isCancelled, let j = photos.firstIndex(where: { $0.id == id }) else { return }
            if isIndigo && modeVersion != indigoModeVersion {
                if activeDecodeToken == decodeToken, case .decoding = photos[j].phase {
                    photos[j].phase = .placeholder
                }
                return
            }
            photos[j].placeholder = nil
            switch decoded {
            case .success(let pair?):
                photos[j].thumb = pair.0
                photos[j].rawRoute = pair.1
                photos[j].originalThumb = pair.2
                photos[j].phase = .ready
                if let trace = photos[j].traceID {
                    os_signpost(.event, log: rawLog, name: "ThumbnailPublished", signpostID: trace)
                }
            case .failure(let error):
                photos[j].phase = .failed(error.localizedDescription)
                message = "\(photos[j].name)：\(error.localizedDescription)"
            case .success(nil):
                if activeDecodeToken == decodeToken, case .decoding = photos[j].phase {
                    photos[j].phase = .placeholder
                }
                if currentID == id && renderTask == nil && previewLoadTask == nil {
                    isRendering = false
                    if renderStatus == .rendering { renderStatus = .idle }
                }
                return
            }
            if currentID == id {
                pendingStripRefreshAfterDecode.remove(id)
                selectPhoto(id)
            } else if pendingStripRefreshAfterDecode.remove(id) != nil {
                refreshStrip(id)
            }
        }
    }

    func selectPhoto(_ id: UUID) {
        guard let i = photos.firstIndex(where: { $0.id == id }), let runtime else { return }
        if let activeID = activeDecodePhotoID, activeID != id {
            activeDecodeProgress?.cancel()
            importQueue.cancel(keyPrefix: "import-\(activeID)")
            if let oldIdx = photos.firstIndex(where: { $0.id == activeID }), case .decoding = photos[oldIdx].phase {
                photos[oldIdx].phase = .placeholder
            }
        }
        let photo = photos[i]
        activePreviewLoadProgress?.cancel()
        activePreviewLoadProgress = nil
        previewLoadTask?.cancel()
        previewLoadTask = nil
        invalidatePreviewPipeline(bumpSourceRevision: true)
        renderTask?.cancel()                    // drop any preview still queued for the previous photo
        renderTask = nil
        renderGeneration += 1
        adjustmentGeneration = nil
        adjustmentPending = false
        renderStatusTask?.cancel()
        renderIndicatorTask?.cancel()
        queue.cancel(keyPrefix: "preview-original")
        queue.cancel(keyPrefix: "preview")
        queue.cancel(keyPrefix: "photo-preview")
        thumbQueue.cancel(keyPrefix: "thumb-")
        touchAndEvictHeavyPhotoCaches(keeping: id)
        resetRenderProgress()
        renderStageLabel = photo.source.isRaw ? "读取 RAW…" : "准备预览…"
        isRendering = true
        renderStatus = .rendering
        isSwitching = true
        currentID = id
        look = photo.look
        currentPose = photo.analyzedPose
        currentDepthSource = photo.depthMap?.source
        currentPortraitFaceCount = photo.portraitAnalysis?.faceCount
        currentPortraitBodyCount = photo.portraitAnalysis?.bodyCount
        focusIndicatorPoint = nil
        blemishTapIndicatorPoint = nil
        selectedFilm = runtime.films.first { $0.id == photo.filmID } ?? runtime.films.first
        isSwitching = false
        previewBuffer = nil
        preWatermarkResult = nil
        watermarkTask?.cancel(); watermarkTask = nil
        watermarkThumbsTask?.cancel(); watermarkThumbsTask = nil
        watermarkStyleThumbs = [:]
        result = photo.stripImage
        original = photo.originalThumb
        photoToken += 1
        guard photo.ready else {
            if case .cancelled = photo.phase { isRendering = false; renderStatus = .idle; return }
            if case .failed(let text) = photo.phase {
                isRendering = false
                setRenderError(text)
                message = text
                return
            }
            if case .decoding = photos[i].phase, activeDecodePhotoID != id {
                photos[i].phase = .placeholder
            }
            isRendering = false
            renderStatus = .idle
            decodeNext()
            return
        }
        let selectionToken = photoToken
        let isIndigo = photo.source.isIndigoDNG
        message = nil
        let pipeline = RawPipeline(rawValue: cameraRawPipeline) ?? .original
        let indigoMode = indigoColorMode
        let modeVersion = indigoModeVersion
        let previewCancellation = Progress(totalUnitCount: 1)
        activePreviewLoadProgress = previewCancellation
        previewLoadTask = Task { [weak self] in
            var handedOffToRender = false
            defer {
                if let self, self.currentID == id, self.photoToken == selectionToken {
                    if self.activePreviewLoadProgress === previewCancellation {
                        self.activePreviewLoadProgress = nil
                    }
                    self.previewLoadTask = nil
                    if !handedOffToRender && self.renderTask == nil {
                        self.isRendering = false
                        if self.renderStatus == .rendering { self.renderStatus = .idle }
                    }
                }
            }
            guard let self else { return }
            do {
                guard currentID == id, photoToken == selectionToken, !isIndigo || indigoModeVersion == modeVersion else { return }
                let basePreviewEdge = RenderPerfConfig.enableDraftSettle ? self.previewTier.settledEdge : 2000
                var decoded: PixelBuffer?
                let r = await queue.run(priority: .preview, key: "preview-original", runtime: runtime, film: nil, look: Look(),
                                        input: {
                                            let buffer = try photo.source.makeBuffer(maxEdge: basePreviewEdge, runtime: runtime, pipeline: pipeline, indigoMode: indigoMode, cancellation: previewCancellation)
                                            decoded = buffer
                                            return buffer
                                        }, finish: { rendered -> (UIImage?, PixelBuffer) in
                                            guard let decoded else { throw AppError.message("预览缓冲未就绪") }
                                            return (rendered.uiImage(), decoded)
                                        })
                let buffer: PixelBuffer
                let display: UIImage?
                switch r {
                case .success(let pair?): display = pair.0; buffer = pair.1
                case .success(nil):
                    if currentID == id && photoToken == selectionToken && (!isIndigo || indigoModeVersion == modeVersion) && renderTask == nil {
                        isRendering = false
                        if renderStatus == .rendering { renderStatus = .idle }
                    }
                    return
                case .failure(let error): throw error
                }
                guard !Task.isCancelled, currentID == id, photoToken == selectionToken, !isIndigo || indigoModeVersion == modeVersion else { return }
                if let idx = photos.firstIndex(where: { $0.id == id }) {
                    photos[idx].rawRoute = RawRoute(buffer)
                }
                previewBuffer = buffer
                original = display
                handedOffToRender = true
                scheduleRender()
            } catch {
                guard !Task.isCancelled, currentID == id, photoToken == selectionToken, !isIndigo || indigoModeVersion == modeVersion else { return }
                isRendering = false
                setRenderError(error.localizedDescription)
                message = error.localizedDescription
            }
        }
        scheduleSessionSave()
    }

    func removePhoto(_ id: UUID) {
        guard let i = photos.firstIndex(where: { $0.id == id }) else { return }
        let wasCurrent = id == currentID
        let persistedFilename = photos[i].persistedFilename
        if activeDecodePhotoID == id { activeDecodeProgress?.cancel() }
        photos[i].phase = .cancelled
        importQueue.cancel(keyPrefix: "import-\(id)")
        photos.remove(at: i)
        selection.remove(id)
        heavyCacheLRU.removeAll { $0 == id }
        thumbQueue.cancel(keyPrefix: "thumb-\(id)-")
        queue.cancel(keyPrefix: "strip-\(id)")
        deferredStripIDs.remove(id)
        pendingStripRefreshAfterDecode.remove(id)
        thumbs.removeValues(withPrefix: "\(id)-")
        if !isExporting { clearExportResult() }
        saveSessionNow()
        if let persistedFilename {
            PhotoLibraryStore.shared.enqueueRemoveMedia(filename: persistedFilename)
        }
        guard wasCurrent else { return }
        activePreviewLoadProgress?.cancel()
        activePreviewLoadProgress = nil
        previewLoadTask?.cancel()
        previewLoadTask = nil
        invalidatePreviewPipeline(bumpSourceRevision: true)
        renderTask?.cancel()
        renderTask = nil
        renderGeneration += 1
        adjustmentGeneration = nil
        adjustmentPending = false
        queue.cancel(keyPrefix: "preview-original")
        queue.cancel(keyPrefix: "preview")
        queue.cancel(keyPrefix: "photo-preview")
        if photos.isEmpty {
            currentID = nil; previewBuffer = nil; preWatermarkResult = nil; watermarkTask?.cancel(); watermarkThumbsTask?.cancel(); watermarkStyleThumbs = [:]; original = nil; result = nil; currentPose = nil; currentDepthSource = nil; currentPortraitFaceCount = nil; currentPortraitBodyCount = nil; isBlemishSpotTapActive = false; isRendering = false; renderStatus = .idle
        } else {
            selectPhoto(photos[min(i, photos.count - 1)].id)
        }
    }

    func removePhotos(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removedIndices = photos.indices.filter { ids.contains(photos[$0].id) }
        guard !removedIndices.isEmpty else { return }

        let removedCount = removedIndices.count
        let firstRemovedIndex = removedIndices[0]
        let wasCurrentRemoved = currentID.map { ids.contains($0) } ?? false
        var filenamesToDelete: [String] = []
        filenamesToDelete.reserveCapacity(removedCount)

        for idx in removedIndices {
            let id = photos[idx].id
            if activeDecodePhotoID == id { activeDecodeProgress?.cancel() }
            photos[idx].phase = .cancelled
            importQueue.cancel(keyPrefix: "import-\(id)")
            thumbQueue.cancel(keyPrefix: "thumb-\(id)-")
            queue.cancel(keyPrefix: "strip-\(id)")
            deferredStripIDs.remove(id)
            pendingStripRefreshAfterDecode.remove(id)
            thumbs.removeValues(withPrefix: "\(id)-")
            if let filename = photos[idx].persistedFilename {
                filenamesToDelete.append(filename)
            }
        }

        photos.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        heavyCacheLRU.removeAll { ids.contains($0) }
        lastBatch = nil
        if !isExporting { clearExportResult() }
        saveSessionNow()
        for filename in filenamesToDelete {
            PhotoLibraryStore.shared.enqueueRemoveMedia(filename: filename)
        }

        if wasCurrentRemoved {
            activePreviewLoadProgress?.cancel()
            activePreviewLoadProgress = nil
            previewLoadTask?.cancel()
            previewLoadTask = nil
            invalidatePreviewPipeline(bumpSourceRevision: true)
            renderTask?.cancel()
            renderTask = nil
            renderGeneration += 1
            adjustmentGeneration = nil
            adjustmentPending = false
            renderStatusTask?.cancel()
            renderIndicatorTask?.cancel()
            queue.cancel(keyPrefix: "preview")
            queue.cancel(keyPrefix: "photo-preview")
            if photos.isEmpty {
                currentID = nil
                previewBuffer = nil
                preWatermarkResult = nil
                watermarkTask?.cancel(); watermarkTask = nil
                watermarkThumbsTask?.cancel(); watermarkThumbsTask = nil
                watermarkStyleThumbs = [:]
                original = nil
                result = nil
                currentPose = nil
                currentDepthSource = nil
                currentPortraitFaceCount = nil
        currentPortraitBodyCount = nil
        isBlemishSpotTapActive = false
        blemishTapIndicatorPoint = nil
                isRendering = false
                renderStatus = .idle
                isPhotoGridMode = false
            } else {
                selectPhoto(photos[min(firstRemovedIndex, photos.count - 1)].id)
            }
        }

        message = "已移除 \(removedCount) 张照片"
    }

    // MARK: Copy / paste / sync settings

    func copySettings(from id: UUID, modules: CopyModules = .all) {
        guard let p = photos.first(where: { $0.id == id }) else { return }
        clipboard = SettingsClipboard(look: p.look, filmID: p.filmID, modules: modules)
        message = "已复制\(modules.label)"
    }

    func pasteSettings(to id: UUID) {
        guard let c = clipboard else { return }
        let before = snapshot([id])
        apply(from: c.look, filmID: c.filmID, modules: c.modules, to: id)
        lastBatch = BatchUndo(text: "已粘贴\(c.modules.label)", items: before)
        message = "已粘贴\(c.modules.label)"
    }

    func pasteToAll() {
        guard let c = clipboard, !photos.isEmpty else { return }
        let ids = photos.map(\.id)
        let before = snapshot(ids)
        for id in ids { apply(from: c.look, filmID: c.filmID, modules: c.modules, to: id) }
        lastBatch = BatchUndo(text: "已粘贴\(c.modules.label)到全部 \(ids.count) 张照片", items: before)
        message = "已粘贴\(c.modules.label)到全部 \(ids.count) 张照片"
    }

    /// Opens the photo grid (iPad compact sidebar when `inPanel == true`, or full-screen large grid).
    func openPhotoGrid(inPanel: Bool = false) {
        if inPanel {
            selection = []
            photosPanelRequest += 1
        } else {
            openFullScreenPhotoGrid(preserveSelection: false)
        }
    }

    /// Opens the full-screen Apple Photos-style large photo grid (supports expanding from iPad sidebar while preserving selection).
    func openFullScreenPhotoGrid(preserveSelection: Bool = false) {
        if !preserveSelection { selection = [] }
        isPhotoGridMode = true
    }

    func closePhotoGrid() {
        isPhotoGridMode = false
        if sheet != .export && sheet != .contactSheet { clearSelection() }
    }

    func clearSelection() {
        if !selection.isEmpty { selection = [] }
    }

    private func snapshot(_ ids: [UUID]) -> [(id: UUID, look: Look, filmID: String)] {
        var out: [(id: UUID, look: Look, filmID: String)] = []
        for id in ids {
            if let p = photos.first(where: { $0.id == id }) { out.append((id: id, look: p.look, filmID: p.filmID)) }
        }
        return out
    }

    func undoLastBatch() {
        guard let batch = lastBatch else { return }
        for item in batch.items { apply(look: item.look, filmID: item.filmID, to: item.id) }
        lastBatch = nil
        message = "已撤销"
    }

    func toggleSelection(_ id: UUID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    func selectAllPhotos() { selection = Set(photos.map(\.id)) }

    /// The current photo's film and look, applied to every selected photo.
    func applyCurrent(toSelected ids: Set<UUID>, modules: CopyModules = .all) {
        guard let currentID, let p = photos.first(where: { $0.id == currentID }) else { return }
        let targets = ids.filter { $0 != currentID }
        guard !targets.isEmpty else { message = "请先选中要应用的其他照片"; return }
        let before = snapshot(Array(targets))
        for id in targets { apply(from: p.look, filmID: p.filmID, modules: modules, to: id) }
        lastBatch = BatchUndo(text: "已应用\(modules.label)到 \(targets.count) 张照片", items: before)
    }

    func pasteToSelected(_ ids: Set<UUID>) {
        guard let c = clipboard else { return }
        guard !ids.isEmpty else { message = "请先选中照片"; return }
        let before = snapshot(Array(ids))
        for id in ids { apply(from: c.look, filmID: c.filmID, modules: c.modules, to: id) }
        lastBatch = BatchUndo(text: "已粘贴\(c.modules.label)到 \(ids.count) 张照片", items: before)
    }

    /// Turning vs staying upright changes the window's axes, so the framing starts over.
    func setSheetVertical(_ id: UUID, _ vertical: Bool) {
        guard let i = photos.firstIndex(where: { $0.id == id }), photos[i].sheetVertical != vertical else { return }
        photos[i].sheetVertical = vertical
        photos[i].sheetCrop = SheetCrop()
        scheduleSessionSave()
    }

    func setAllSheetVertical(_ vertical: Bool) {
        for photo in photos { setSheetVertical(photo.id, vertical) }
    }

    func setSheetCrop(_ id: UUID, _ crop: SheetCrop) {
        if let i = photos.firstIndex(where: { $0.id == id }), photos[i].sheetCrop != crop {
            photos[i].sheetCrop = crop
            scheduleSessionSave()
        }
    }

    func syncAll(from id: UUID, modules: CopyModules = .all) {
        guard let p = photos.first(where: { $0.id == id }) else { return }
        let targets = photos.filter { $0.id != id }.map(\.id)
        guard !targets.isEmpty else { return }
        let before = snapshot(targets)
        for otherID in targets { apply(from: p.look, filmID: p.filmID, modules: modules, to: otherID) }
        lastBatch = BatchUndo(text: "已同步\(modules.label)到 \(targets.count) 张照片", items: before)
        message = "已同步\(modules.label)到 \(targets.count) 张照片"
    }

    private func apply(from sourceLook: Look, filmID: String, modules: CopyModules, to id: UUID) {
        guard let i = photos.firstIndex(where: { $0.id == id }) else { return }
        var merged = (id == currentID) ? look : photos[i].look
        merged.apply(from: sourceLook, modules: modules)
        let targetFilmID = modules.contains(.film) ? filmID : photos[i].filmID
        apply(look: merged, filmID: targetFilmID, to: id)
    }

    private func apply(look newLook: Look, filmID: String, to id: UUID) {
        guard let i = photos.firstIndex(where: { $0.id == id }), let runtime else { return }
        if id == currentID {
            look = newLook
            selectedFilm = runtime.films.first { $0.id == filmID } ?? selectedFilm
        } else {
            photos[i].look = newLook
            photos[i].filmID = filmID
            refreshStrip(id)
            scheduleSessionSave()
        }
    }

    private func compositionOptions(for photo: Photo) -> PhotoOptions? {
        guard photo.look.perspective.appliesGeometry || photo.look.bokeh.isActive || photo.look.portrait.isActive else {
            return nil
        }
        var options = makePhotoOptions(look: photo.look, route: photo.rawRoute, photoID: photo.id, interactiveQuality: true, allowAnalysisWriteback: false)
        options.denoise = DenoiseConfig()
        options.readExif(photo.source)
        return options
    }

    private func refreshStrip(_ id: UUID) {
        guard let runtime, let i = photos.firstIndex(where: { $0.id == id }),
              photos[i].ready, let film = runtime.films.first(where: { $0.id == photos[i].filmID }) else { return }
        if isBackgroundWorkPaused {
            deferredStripIDs.insert(id)
            return
        }
        let source = photos[i].source, look = photos[i].look
        let isIndigo = source.isIndigoDNG
        let options = compositionOptions(for: photos[i])
        let pipeline = cameraRawPipeline
        let rawMode = RawPipeline(rawValue: pipeline) ?? .original
        let indigoMode = indigoColorMode
        let modeVersion = indigoModeVersion
        Task { [weak self] in
            guard let self else { return }
            let r = await self.queue.run(priority: .strip, key: "strip-\(id)", runtime: runtime, film: film, look: look,
                                         options: options,
                                         input: { try source.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: rawMode, indigoMode: indigoMode) }, finish: { $0.uiImage() })
            guard !isIndigo || self.indigoModeVersion == modeVersion else { return }
            if case .success(let image?) = r, let j = self.photos.firstIndex(where: { $0.id == id }),
               self.photos[j].look == look, self.photos[j].filmID == film.id,
               self.cameraRawPipeline == pipeline {
                self.photos[j].stripImage = image
            } else if case .success(nil) = r, self.isBackgroundWorkPaused, self.photos.contains(where: { $0.id == id }) {
                self.deferredStripIDs.insert(id)
            } else if case .failure(let error) = r, self.photos.contains(where: { $0.id == id }),
                      self.cameraRawPipeline == pipeline {
                self.message = error.localizedDescription
            }
        }
    }

    private func handleIndigoColorModeChange() {
        indigoModeVersion &+= 1
        if !isExporting { clearExportResult() }

        var currentAffected = false
        var affectedAny = false
        for i in photos.indices where photos[i].source.isIndigoDNG {
            affectedAny = true
            let id = photos[i].id
            let hadStrip = photos[i].stripImage != nil || deferredStripIDs.remove(id) != nil
            importQueue.cancel(keyPrefix: "import-\(id)")
            thumbQueue.cancel(keyPrefix: "thumb-\(id)-")
            queue.cancel(keyPrefix: "strip-\(id)")
            thumbs.removeValues(withPrefix: "\(id)-")
            if activeDecodePhotoID == id {
                activeDecodeProgress?.cancel()
                activeDecodeProgress = nil
                activeDecodeToken = nil
                activeDecodePhotoID = nil
                decoding = false
            }
            photos[i].thumb = nil
            photos[i].originalThumb = nil
            photos[i].stripImage = nil
            photos[i].depthMap = nil
            photos[i].analyzedPose = nil
            photos[i].portraitAnalysis = nil
            photos[i].rawRoute = .standard
            if case .cancelled = photos[i].phase {
                // Keep cancelled photos inactive.
            } else {
                photos[i].phase = .placeholder
            }
            if id == currentID {
                currentAffected = true
            } else if hadStrip {
                pendingStripRefreshAfterDecode.insert(id)
            }
        }
        if affectedAny {
            PipelineStageCache.shared.invalidateAll()
        }

        if currentAffected, let id = currentID {
            renderVersion += 1
            backgroundWorkResumeToken += 1
            activePreviewLoadProgress?.cancel()
            activePreviewLoadProgress = nil
            previewLoadTask?.cancel()
            previewLoadTask = nil
            invalidatePreviewPipeline(bumpSourceRevision: true)
            renderTask?.cancel()
            renderTask = nil
            renderGeneration += 1
            adjustmentGeneration = nil
            adjustmentPending = false
            renderStatusTask?.cancel()
            queue.cancel(keyPrefix: "preview-original")
            queue.cancel(keyPrefix: "preview")
            queue.cancel(keyPrefix: "photo-preview")
            previewBuffer = nil
            preWatermarkResult = nil
            watermarkTask?.cancel(); watermarkTask = nil
            watermarkThumbsTask?.cancel(); watermarkThumbsTask = nil
            watermarkStyleThumbs = [:]
            original = nil
            result = nil
            currentPose = nil
            currentDepthSource = nil
            currentPortraitFaceCount = nil
            currentPortraitBodyCount = nil
            selectPhoto(id)
        } else if affectedAny {
            decodeNext()
        }
    }

    // MARK: Films

    func select(_ film: FilmEntry) { selectedFilm = film }

    func toggleFavorite(_ film: FilmEntry) {
        if favorites.contains(film.id) { favorites.remove(film.id) } else { favorites.insert(film.id) }
        UserDefaults.standard.set(Array(favorites), forKey: "favorites")
    }

    func description(for film: FilmEntry) -> FilmDescription? { runtime?.descriptions[film.token] }

    private func thumbCacheKey(
        photoID: UUID,
        filmID: String,
        pipeline: String,
        isIndigo: Bool,
        modeVersion: UInt64,
        indigoMode: IndigoColorMode
    ) -> String {
        if isIndigo {
            return "\(photoID)-\(filmID)-\(pipeline)-\(modeVersion)-\(indigoMode.rawValue)"
        }
        return "\(photoID)-\(filmID)-\(pipeline)-std"
    }

    func cachedThumbnail(for film: FilmEntry) -> UIImage? {
        guard let id = currentID, let source else { return nil }
        let key = thumbCacheKey(
            photoID: id,
            filmID: film.id,
            pipeline: cameraRawPipeline,
            isIndigo: source.isIndigoDNG,
            modeVersion: indigoModeVersion,
            indigoMode: indigoColorMode
        )
        return thumbs.peek(key)
    }

    func thumbnail(for film: FilmEntry) async -> UIImage? {
        guard currentPhoto?.ready == true, let runtime, let source, let id = currentID else { return nil }
        let pipeline = cameraRawPipeline
        let rawMode = RawPipeline(rawValue: pipeline) ?? .original
        let isIndigo = source.isIndigoDNG
        let indigoMode = indigoColorMode
        let modeVersion = indigoModeVersion
        let key = thumbCacheKey(
            photoID: id,
            filmID: film.id,
            pipeline: pipeline,
            isIndigo: isIndigo,
            modeVersion: modeVersion,
            indigoMode: indigoMode
        )
        if let cached = thumbs.get(key) { return cached }
        guard !isBackgroundWorkPaused else { return nil }
        let r = await thumbQueue.run(priority: .thumbnail, key: "thumb-\(key)", runtime: runtime, film: film, look: Look(),
                                     input: { try source.makeBuffer(maxEdge: 180, runtime: runtime, pipeline: rawMode, indigoMode: indigoMode) }, finish: { $0.uiImage() })
        guard case .success(let rendered?) = r, let image = rendered else { return nil }
        guard photos.contains(where: { $0.id == id }), cameraRawPipeline == pipeline, !isIndigo || indigoModeVersion == modeVersion else { return nil }
        thumbs.set(key, image: image)
        return image
    }

    // MARK: Preview

    private func publishPreview(_ strip: UIImage?) {
        guard let i = currentIndex else { return }
        photos[i].stripImage = strip
        photos[i].phase = .rendered
        if let trace = photos[i].traceID {
            os_signpost(.event, log: rawLog, name: "FilmPublished", signpostID: trace)
            photos[i].traceID = nil
        }
    }

    // Coalesce all slider / look edits onto a single in-flight render (latest-wins trailing frame)
    // so rapid multi-slider dragging never cancels mid-flight and starves the preview canvas.
    // Film changes, photo switches, pipeline switches, and cancellations invalidate via renderGeneration.
    @ObservationIgnored private var adjustmentGeneration: Int?
    @ObservationIgnored private var adjustmentPending = false
    @ObservationIgnored private var inFlightPhotoID: UUID?
    @ObservationIgnored private var inFlightFilmID: String?
    @ObservationIgnored private var inFlightUsePhotoPreview = false

    private func resetRenderProgress() {
        renderStageLabel = ""
        renderStageFraction = nil
    }

    private func updateRenderStage(gen: Int, stage: String, fraction: Double) {
        guard renderGeneration == gen, isRendering else { return }
        let clamped = min(1, max(0, fraction))
        let pct = Int((clamped * 100).rounded())
        renderStageLabel = "\(stageDisplayName(stage)) \(pct)%"
        renderStageFraction = clamped
    }

    private func scheduleDelayedRenderingIndicator(for gen: Int) {
        renderIndicatorTask?.cancel()
        renderIndicatorTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self, self.renderGeneration == gen, self.isRendering else { return }
            if self.renderStatus == .idle {
                self.renderStatus = .rendering
            }
        }
    }

    func recoverStuckRenderIfNeeded() {
        guard isRendering || renderStatus == .rendering else { return }
        guard renderTask == nil, previewLoadTask == nil, !decoding, !copying else { return }
        renderIndicatorTask?.cancel()
        adjustmentGeneration = nil
        adjustmentPending = false
        isRendering = false
        if renderStatus == .rendering { renderStatus = .idle }
        if let id = currentID, let photo = currentPhoto {
            if !photo.ready {
                if case .decoding = photo.phase, activeDecodePhotoID != id,
                   let idx = photos.firstIndex(where: { $0.id == id }) {
                    photos[idx].phase = .placeholder
                }
                decodeNext()
            } else if previewBuffer == nil || result == nil {
                selectPhoto(id)
            }
        }
    }

    private func clearIdleRenderingStateIfNoWorkInFlight() {
        if renderTask == nil && previewLoadTask == nil && !decoding {
            renderIndicatorTask?.cancel()
            isRendering = false
            if renderStatus == .rendering { renderStatus = .idle }
        }
    }

    func scheduleRender(interactive: Bool = false, qualityOverride: PreviewQuality? = nil) {
        guard let runtime, let film = selectedFilm, let photo = currentPhoto, photo.ready, let photoID = currentID else {
            clearIdleRenderingStateIfNoWorkInFlight()
            return
        }
        let rawLook = self.look
        var look = rawLook
        if isCompositionMode {
            // Keep the full uncropped (perspective-corrected & rotated) canvas visible while
            // cropping in CompositionModeView so handles can expand/contract at 60fps.
            look.perspective.aspect = nil
            look.perspective.zoom = 1.0
            look.perspective.pan_x = 0.0
            look.perspective.pan_y = 0.0
        }
        let route = photo.rawRoute
        let perspectiveActive = look.perspective.appliesGeometry
        let denoiseActive = route == .cameraRaw && look.denoise.enabled
        let bokehActive = look.bokeh.isActive
        let portraitActive = look.portrait.isActive
        let usePhotoPreview = perspectiveActive || denoiseActive || bokehActive || portraitActive
        guard usePhotoPreview || previewBuffer != nil else {
            if previewLoadTask == nil {
                selectPhoto(photoID)
            } else {
                clearIdleRenderingStateIfNoWorkInFlight()
            }
            return
        }
        let buffer = previewBuffer
        let targetQuality: PreviewQuality = qualityOverride
            ?? ((RenderPerfConfig.enableDraftSettle && (interactive || isSliderDragging)) ? .draft : .settled)
        let isDraft = (targetQuality == .draft)
        settledRenderTask?.cancel()
        settledRenderTask = nil

        // Let the current in-flight Draft frame finish and publish to screen; coalesce all newer
        // slider ticks into one immediate trailing render with the latest `self.look`.
        if isDraft,
           renderTask != nil,
           adjustmentGeneration == renderGeneration,
           inFlightPhotoID == photoID,
           inFlightFilmID == film.id,
           inFlightUsePhotoPreview == usePhotoPreview {
            adjustmentPending = true
            return
        }

        renderTask?.cancel()                     // supersedes a queued or running preview (latest wins)
        renderStatusTask?.cancel()
        renderIndicatorTask?.cancel()
        renderGeneration += 1
        let gen = renderGeneration
        adjustmentGeneration = isDraft ? gen : nil
        inFlightPhotoID = photoID
        inFlightFilmID = film.id
        inFlightUsePhotoPreview = usePhotoPreview
        adjustmentPending = false
        let isIndigo = photo.source.isIndigoDNG
        let indigoMode = indigoColorMode
        let modeVersion = indigoModeVersion
        let requestIdentity = PreviewRequestIdentity(
            photoID: photoID,
            sourceRevision: sourceRevision,
            indigoModeVersion: modeVersion,
            editRevision: editRevision,
            viewportRevision: viewportRevision,
            quality: targetQuality
        )
        let photoPreviewEdge = RenderPerfConfig.enableDraftSettle
            ? (isDraft ? previewTier.draftEdge : previewTier.settledEdge)
            : 1024
        resetRenderProgress()
        isRendering = true
        // Delay showing the "正在渲染…" pill by 180ms so fast Metal frames never flicker or feel stuck.
        if renderStatus != .rendering {
            scheduleDelayedRenderingIndicator(for: gen)
        }
        let activeWatermark: Watermark? = isCompositionMode ? nil : rawLook.watermark
        let wmInfo = watermarkInfo(for: photo, index: currentIndex ?? 0, film: film)
        let startTime = CFAbsoluteTimeGetCurrent()
        renderTask = Task { [weak self] in
            defer {
                if let self, self.renderGeneration == gen {
                    self.renderTask = nil
                    self.renderIndicatorTask?.cancel()
                    self.adjustmentGeneration = nil
                    let needsTrailing = !Task.isCancelled
                        && self.currentID == photoID
                        && self.sourceRevision == requestIdentity.sourceRevision
                        && (!isIndigo || self.indigoModeVersion == modeVersion)
                        && (self.adjustmentPending || (isDraft && (self.editRevision != requestIdentity.editRevision || self.look != rawLook)))
                    if needsTrailing {
                        self.adjustmentPending = false
                        self.scheduleRender(interactive: true, qualityOverride: .draft)
                        if self.renderTask == nil && self.previewLoadTask == nil {
                            self.isRendering = false
                            if self.renderStatus == .rendering { self.renderStatus = .idle }
                        }
                    } else if self.isRendering {
                        self.adjustmentPending = false
                        self.isRendering = false
                        if self.renderStatus == .rendering { self.renderStatus = .idle }
                    }
                }
            }
            // Heavy CoreML/perspective pipeline gets a short debounce during drag; fast Metal previews run immediately.
            if usePhotoPreview && isDraft {
                try? await Task.sleep(nanoseconds: 55_000_000)
            } else if !isDraft && qualityOverride == nil {
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            if Task.isCancelled { return }
            guard let self else { return }
            // Pre-execution stale check: never start a Settled pass if newer edits already arrived.
            if !isDraft && !self.isCurrentPreviewRequest(requestIdentity) {
                RenderTelemetry.shared.recordStaleDrop()
                return
            }
            guard self.currentID == photoID, self.sourceRevision == requestIdentity.sourceRevision, !isIndigo || self.indigoModeVersion == modeVersion else {
                RenderTelemetry.shared.recordStaleDrop()
                return
            }
            let trace = OSSignpostID(log: rawLog)
            os_signpost(.begin, log: rawLog, name: "FilmPreview", signpostID: trace)
            defer { os_signpost(.end, log: rawLog, name: "FilmPreview", signpostID: trace) }
            if usePhotoPreview {
                let stageCtx = StageSourceContext(
                    photoID: photoID,
                    sourceRevision: requestIdentity.sourceRevision,
                    indigoModeVersion: modeVersion,
                    indigoModeRaw: indigoMode.rawValue,
                    quality: targetQuality
                )
                let o = self.makePhotoOptions(
                    look: look,
                    route: route,
                    photoID: photoID,
                    interactiveQuality: isDraft,
                    stageContext: stageCtx,
                    onProgress: { [weak self] stage, fraction in
                        Task { @MainActor [weak self] in
                            self?.updateRenderStage(gen: gen, stage: stage, fraction: fraction)
                        }
                    }
                )
                // Note: `previewEdge` is always non-nil here, so `PhotoBackend.render` receives `interactive: true`
                // and export-only SuperRes is strictly bypassed even for `.settled` high-quality previews.
                let r = await self.queue.photo(
                    source: photo.source,
                    runtime: runtime,
                    film: film,
                    look: look,
                    options: o,
                    previewEdge: photoPreviewEdge,
                    key: "photo-preview-\(photoID)",
                    indigoMode: indigoMode
                )
                guard !Task.isCancelled, self.currentID == photoID, self.sourceRevision == requestIdentity.sourceRevision, !isIndigo || self.indigoModeVersion == modeVersion else {
                    RenderTelemetry.shared.recordStaleDrop()
                    return
                }
                switch r {
                case .success(let rendered?):
                    // Draft frames skip 360px strip thumbnail generation to minimize per-frame CPU overhead.
                    let triple: (UIImage?, UIImage?, UIImage?) = await Task.detached(priority: .userInitiated) {
                        let baseUI = rendered.uiImage()
                        let displayUI: UIImage?
                        if let wm = activeWatermark, let base = baseUI {
                            displayUI = Watermarker.apply(base, wm: wm, info: wmInfo)
                        } else {
                            displayUI = baseUI
                        }
                        let stripUI = isDraft ? nil : rendered.downscaled(maxEdge: 360)?.uiImage()
                        return (baseUI, displayUI, stripUI)
                    }.value
                    guard !Task.isCancelled, self.currentID == photoID, self.sourceRevision == requestIdentity.sourceRevision, !isIndigo || self.indigoModeVersion == modeVersion else {
                        RenderTelemetry.shared.recordStaleDrop()
                        return
                    }
                    // Stale guard: never allow an older edit or slower Settled pass to overwrite a newer edit.
                    if requestIdentity.editRevision < self.lastPublishedEditRevision
                        || (!isDraft && !self.isCurrentPreviewRequest(requestIdentity)) {
                        RenderTelemetry.shared.recordStaleDrop()
                        return
                    }
                    self.preWatermarkResult = triple.0
                    self.result = triple.1
                    self.renderVersion += 1
                    self.lastPublishedQuality = targetQuality
                    self.lastPublishedEditRevision = requestIdentity.editRevision
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    RenderTelemetry.shared.recordPreviewCompletion(quality: targetQuality, durationSec: elapsed)
                    if self.adjustmentPending || self.editRevision != requestIdentity.editRevision || self.look != rawLook { return }
                    self.adjustmentPending = false
                    self.message = nil
                    if let strip = triple.2 { self.publishPreview(strip) }
                    self.isRendering = false
                    if elapsed >= 0.25 { self.setRenderReady(duration: elapsed) }
                    else if self.renderStatus == .rendering { self.renderStatus = .idle }
                    // Upgrade Draft -> Settled after debounce once the user is not actively dragging.
                    if isDraft && RenderPerfConfig.enableDraftSettle && !self.isSliderDragging {
                        self.scheduleSettledUpgrade(for: photoID, expectedEditRevision: requestIdentity.editRevision)
                    }
                case _ where self.adjustmentPending:
                    return
                case .success(nil):
                    self.isRendering = false
                    self.renderStatus = .idle
                case .failure(HookError.cancelled):
                    self.isRendering = false
                    self.renderStatus = .idle
                case .failure(let error):
                    let text = self.describeError(error)
                    self.message = text
                    self.isRendering = false
                    self.setRenderError(text)
                }
            } else if let buffer {
                let draftEdge = self.previewTier.draftEdge
                let rawMode = RawPipeline(rawValue: self.cameraRawPipeline) ?? .original
                let stageCtx = StageSourceContext(
                    photoID: photoID,
                    sourceRevision: requestIdentity.sourceRevision,
                    indigoModeVersion: modeVersion,
                    indigoModeRaw: indigoMode.rawValue,
                    quality: targetQuality
                )
                let r = await self.queue.run(priority: .preview, key: "preview", runtime: runtime, film: film, look: look,
                                             stageContext: stageCtx,
                                             input: {
                                                 if isDraft && RenderPerfConfig.enableDraftSettle && max(buffer.width, buffer.height) > draftEdge {
                                                     return try photo.source.makeBuffer(maxEdge: draftEdge, runtime: runtime, pipeline: rawMode, indigoMode: indigoMode)
                                                 }
                                                 return buffer
                                             },
                                             finish: { (full: PixelBuffer) -> (UIImage?, UIImage?, UIImage?) in
                                                 let baseUI = full.uiImage()
                                                 let displayUI: UIImage?
                                                 if let wm = activeWatermark, let base = baseUI {
                                                     displayUI = Watermarker.apply(base, wm: wm, info: wmInfo)
                                                 } else {
                                                     displayUI = baseUI
                                                 }
                                                 let stripUI = isDraft ? nil : full.downscaled(maxEdge: 360)?.uiImage()
                                                 return (baseUI, displayUI, stripUI)
                                             })
                guard !Task.isCancelled, self.currentID == photoID, self.sourceRevision == requestIdentity.sourceRevision, !isIndigo || self.indigoModeVersion == modeVersion else {
                    RenderTelemetry.shared.recordStaleDrop()
                    return
                }
                switch r {
                case .success(let triple?):
                    if requestIdentity.editRevision < self.lastPublishedEditRevision
                        || (!isDraft && !self.isCurrentPreviewRequest(requestIdentity)) {
                        RenderTelemetry.shared.recordStaleDrop()
                        return
                    }
                    self.preWatermarkResult = triple.0
                    self.result = triple.1
                    self.renderVersion += 1
                    self.lastPublishedQuality = targetQuality
                    self.lastPublishedEditRevision = requestIdentity.editRevision
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    RenderTelemetry.shared.recordPreviewCompletion(quality: targetQuality, durationSec: elapsed)
                    if self.adjustmentPending || self.editRevision != requestIdentity.editRevision || self.look != rawLook { return }
                    self.adjustmentPending = false
                    self.message = nil
                    if let strip = triple.2 { self.publishPreview(strip) }
                    self.isRendering = false
                    if elapsed >= 0.25 { self.setRenderReady(duration: elapsed) }
                    else if self.renderStatus == .rendering { self.renderStatus = .idle }
                    if isDraft && RenderPerfConfig.enableDraftSettle && !self.isSliderDragging {
                        self.scheduleSettledUpgrade(for: photoID, expectedEditRevision: requestIdentity.editRevision)
                    }
                case _ where self.adjustmentPending:
                    return
                case .success(nil):
                    self.isRendering = false
                    self.renderStatus = .idle
                case .failure(let error):
                    let text = self.describeError(error)
                    self.message = text
                    self.isRendering = false
                    self.setRenderError(text)
                }
            }
        }
    }

    // MARK: Watermark / Framing

    func watermarkInfo(for photo: Photo, index: Int, film: FilmEntry? = nil) -> WatermarkInfo {
        let resolvedFilm = film ?? runtime?.films.first(where: { $0.id == photo.filmID })
        return WatermarkInfo(
            properties: photo.source.properties,
            film: resolvedFilm?.name ?? "",
            category: resolvedFilm?.category ?? "",
            strength: photo.look.strength,
            number: index + 1,
            fallbackDate: photo.added
        )
    }

    func setWatermark(_ wm: Watermark?) {
        guard look.watermark != wm else { return }
        look.watermark = wm
    }

    func updateWatermark(_ mutate: (inout Watermark) -> Void) {
        var next = look.watermark ?? Watermark()
        mutate(&next)
        look.watermark = next
    }

    func applyWatermarkToCurrentPreview() {
        guard let base = preWatermarkResult, let photo = currentPhoto, let photoID = currentID else {
            scheduleRender(interactive: true)
            return
        }
        let wm = isCompositionMode ? nil : look.watermark
        watermarkTask?.cancel()
        guard let wm else {
            result = base
            renderVersion += 1
            return
        }
        let info = watermarkInfo(for: photo, index: currentIndex ?? 0, film: selectedFilm)
        let expectedEdit = editRevision
        watermarkTask = Task { [weak self] in
            let composed: UIImage = await Task.detached(priority: .userInitiated) {
                Watermarker.apply(base, wm: wm, info: info)
            }.value
            guard !Task.isCancelled, let self, self.currentID == photoID, self.editRevision == expectedEdit else { return }
            self.result = composed
            self.renderVersion += 1
        }
    }

    func applyWatermarkToAllPhotos() {
        guard let id = currentID else { return }
        syncAll(from: id, modules: .watermark)
    }

    func refreshWatermarkStyleThumbs(force: Bool = false) {
        guard let photo = currentPhoto, let photoID = currentID else { return }
        if !force && watermarkThumbsPhotoToken == photoToken && watermarkStyleThumbs.count >= WatermarkStyle.allCases.count {
            return
        }
        let baseCG: CGImage? = preWatermarkResult?.cgImage
            ?? photo.stripImage?.cgImage
            ?? photo.originalThumb?.cgImage
            ?? photo.thumb?.cgImage()
        guard let srcCG = baseCG else { return }
        let token = photoToken
        let info = watermarkInfo(for: photo, index: currentIndex ?? 0, film: selectedFilm)
        let currentWM = look.watermark
        watermarkThumbsTask?.cancel()
        watermarkThumbsPhotoToken = token
        watermarkThumbsTask = Task { [weak self] in
            let rendered: [WatermarkStyle: UIImage] = await Task.detached(priority: .utility) {
                let maxSide = 220.0
                let sw = Double(srcCG.width), sh = Double(srcCG.height)
                let scale = min(1.0, maxSide / max(1.0, max(sw, sh)))
                let tw = max(1, Int((sw * scale).rounded())), th = max(1, Int((sh * scale).rounded()))
                let thumbCG: CGImage
                if scale < 0.99,
                   let cs = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                    ctx.interpolationQuality = .high
                    ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: tw, height: th))
                    thumbCG = ctx.makeImage() ?? srcCG
                } else {
                    thumbCG = srcCG
                }
                var out: [WatermarkStyle: UIImage] = [:]
                for style in WatermarkStyle.allCases {
                    if Task.isCancelled { break }
                    var sample = currentWM ?? Watermark(style: style)
                    sample.selectStyle(style)
                    if let cg = Watermarker.apply(thumbCG, wm: sample, info: info, p3: false, tenBit: false) {
                        out[style] = UIImage(cgImage: cg, scale: 1, orientation: .up)
                    }
                }
                return out
            }.value
            guard !Task.isCancelled, let self, self.currentID == photoID, self.photoToken == token else { return }
            self.watermarkStyleThumbs = rendered
        }
    }

    // MARK: Export

    func clearExportResult() {
        let old = exportedURLs
        exportedURLs = []
        exportStatus = nil
        exportSignature = nil
        exportProgress = ""
        exportStageLabel = ""
        exportStageFraction = nil
        if !old.isEmpty {
            Task.detached(priority: .utility) {
                for url in old { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// Clears stale exported URLs/status when the target photo, mode, scope, film, look, or export options changed.
    func clearStaleExport(matching signature: String) {
        guard !isExporting else { return }
        if exportSignature != signature && (!exportedURLs.isEmpty || exportStatus != nil) {
            clearExportResult()
        }
    }

    func startExport(mode: ExportMode, scope: ExportScope, signature: String) {
        guard !isExporting else { return }
        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            if mode == .sheet {
                await self.exportSheet(signature: signature)
            } else {
                await self.export(scope: scope, signature: signature)
            }
        }
    }

    func cancelExport() {
        guard isExporting else { return }
        exportTask?.cancel()
        exportTask = nil
        queue.cancel(keyPrefix: "export-")
    }

    private func cleanupTempExportFiles(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Ensures a photo that is still in `.placeholder`/`.decoding` is decoded before export instead of failing immediately.
    private func ensureReadyForExport(_ photoID: UUID, indigoMode: IndigoColorMode, modeVersion: UInt64) async -> Photo? {
        guard let runtime, let idx = photos.firstIndex(where: { $0.id == photoID }) else { return nil }
        let source = photos[idx].source
        let isIndigo = source.isIndigoDNG
        if photos[idx].ready && (!isIndigo || modeVersion == indigoModeVersion) {
            return photos[idx]
        }
        if case .failed = photos[idx].phase, !isIndigo || modeVersion == indigoModeVersion { return nil }
        let pipeline = RawPipeline(rawValue: cameraRawPipeline) ?? .original
        let tookDecodingOwnership: Bool
        if !isIndigo || modeVersion == indigoModeVersion, case .placeholder = photos[idx].phase {
            photos[idx].phase = .decoding
            tookDecodingOwnership = true
        } else {
            tookDecodingOwnership = false
        }
        var route = RawRoute.standard
        let decoded = await queue.run(priority: .export, key: "export-prep-\(photoID)",
                                      runtime: runtime, film: nil, look: Look(),
                                      input: {
            let buffer = try source.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: pipeline, indigoMode: indigoMode)
            route = RawRoute(buffer)
            return buffer
        }, finish: { ($0, route, $0.uiImage()) })
        guard let j = photos.firstIndex(where: { $0.id == photoID }) else { return nil }
        if isIndigo && modeVersion != indigoModeVersion {
            // Mode switched while export-prep was running for an Indigo photo: never write stale thumb/originalThumb/rawRoute/error back.
            if tookDecodingOwnership, activeDecodePhotoID != photoID, case .decoding = photos[j].phase {
                photos[j].phase = .placeholder
            }
            if case .success(let pair?) = decoded {
                var snapshot = photos[j]
                snapshot.thumb = pair.0
                snapshot.rawRoute = pair.1
                snapshot.originalThumb = pair.2
                snapshot.phase = .ready
                return snapshot
            }
            return nil
        }
        switch decoded {
        case .success(let pair?):
            photos[j].placeholder = nil
            photos[j].thumb = pair.0
            photos[j].rawRoute = pair.1
            photos[j].originalThumb = pair.2
            photos[j].phase = .ready
            return photos[j]
        case .failure(let error):
            photos[j].phase = .failed(error.localizedDescription)
            return nil
        case .success(nil):
            if tookDecodingOwnership, activeDecodePhotoID != photoID, case .decoding = photos[j].phase {
                photos[j].phase = .placeholder
            }
            return nil
        }
    }

    private func updateExportStage(index: Int, total: Int, stage: String, fraction: Double) {
        let prefix = total > 1 ? "\(index + 1) / \(total) · " : ""
        let clamped = min(1, max(0, fraction))
        let pct = Int((clamped * 100).rounded())
        exportStageLabel = "\(prefix)\(stageDisplayName(stage)) \(pct)%"
        exportStageFraction = clamped
        exportProgress = exportStageLabel
    }

    func export(scope: ExportScope, signature: String? = nil) async {
        guard let runtime, !isExporting else { return }
        let targetIDs: [UUID]
        switch scope {
        case .current: targetIDs = currentIndex.map { [photos[$0].id] } ?? []
        case .selected: targetIDs = photos.filter { selection.contains($0.id) }.map(\.id)
        case .all:
            guard !copying else {
                exportStatus = ExportStatus(text: "请等待全部文件复制完成后再导出", ok: false)
                return
            }
            targetIDs = photos.map(\.id)
        }
        guard !targetIDs.isEmpty else { return }
        isExporting = true
        beginExportBackgroundPause()
        defer {
            isExporting = false
            exportStageLabel = ""
            exportStageFraction = nil
            exportTask = nil
            endExportBackgroundPause()
        }
        message = nil
        clearExportResult()
        var failures = 0
        var lastError = ""
        let options = exportOptions
        let rawMode = RawPipeline(rawValue: cameraRawPipeline) ?? .original
        let indigoMode = indigoColorMode
        let exportModeVersion = indigoModeVersion
        let batchContainsIndigo = targetIDs.contains { id in
            photos.first(where: { $0.id == id })?.source.isIndigoDNG == true
        }
        var urls: [URL] = []
        for (n, targetID) in targetIDs.enumerated() {
            guard !Task.isCancelled else {
                cleanupTempExportFiles(urls)
                exportStatus = ExportStatus(text: "已取消导出", ok: false)
                return
            }
            if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                cleanupTempExportFiles(urls)
                exportedURLs = []
                exportSignature = nil
                exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并导出", ok: false)
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                return
            }
            let prefix = targetIDs.count > 1 ? "\(n + 1) / \(targetIDs.count) · " : ""
            exportProgress = targetIDs.count > 1 ? "\(n + 1) / \(targetIDs.count)" : "正在准备全分辨率渲染…"
            exportStageLabel = "\(prefix)正在准备…"
            exportStageFraction = nil
            guard let photo = await ensureReadyForExport(targetID, indigoMode: indigoMode, modeVersion: exportModeVersion) else {
                if Task.isCancelled {
                    cleanupTempExportFiles(urls)
                    exportStatus = ExportStatus(text: "已取消导出", ok: false)
                    return
                }
                if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                    cleanupTempExportFiles(urls)
                    exportedURLs = []
                    exportSignature = nil
                    exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并导出", ok: false)
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    return
                }
                failures += 1
                if let p = photos.first(where: { $0.id == targetID }), case .failed(let reason) = p.phase {
                    lastError = "\(p.name)：\(reason)"
                } else {
                    lastError = "照片尚未就绪或解码失败"
                }
                continue
            }
            if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                cleanupTempExportFiles(urls)
                exportedURLs = []
                exportSignature = nil
                exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并导出", ok: false)
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                return
            }
            guard let film = runtime.films.first(where: { $0.id == photo.filmID }) else { continue }
            let source = photo.source
            let longest = max(source.pixelSize.width, source.pixelSize.height)
            let edge = options.maxEdge > 0 ? min(options.maxEdge, longest) : Int.max
            let base = (photo.name + "-" + film.name)
                .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "_")
            let stamp = UUID().uuidString
            let route = photo.rawRoute
            let superResWillRun = photo.look.superRes.isActive && isSuperResModelAvailable
            let usePhotoPipeline = photo.look.perspective.appliesGeometry ||
                (route == .cameraRaw && photo.look.denoise.enabled) ||
                photo.look.bokeh.isActive ||
                photo.look.portrait.isActive ||
                superResWillRun
            if usePhotoPipeline {
                let photoOptions = makePhotoOptions(look: photo.look, route: route, photoID: photo.id) { [weak self] stage, fraction in
                    Task { @MainActor [weak self] in
                        self?.updateExportStage(index: n, total: targetIDs.count, stage: stage, fraction: fraction)
                    }
                }
                let r = await queue.photo(
                    source: source,
                    runtime: runtime,
                    film: film,
                    look: photo.look,
                    options: photoOptions,
                    previewEdge: nil,
                    key: "export-\(photo.id)",
                    indigoMode: indigoMode
                )
                switch r {
                case .success(let rendered?):
                    exportStageLabel = "\(prefix)正在编码输出…"
                    exportStageFraction = 1
                    exportProgress = exportStageLabel
                    do {
                        let url = try await Task.detached(priority: .userInitiated) { () -> URL in
                            let url = FileManager.default.temporaryDirectory.appendingPathComponent("cxo-export-\(base)-\(stamp)-\(n).\(options.format.fileExtension)")
                            try autoreleasepool {
                                let sized: PixelBuffer
                                if !superResWillRun && options.maxEdge > 0 && max(rendered.width, rendered.height) > options.maxEdge,
                                   let scaled = rendered.downscaled(maxEdge: options.maxEdge) {
                                    sized = scaled
                                } else {
                                    sized = rendered
                                }
                                let info = WatermarkInfo(properties: source.properties, film: film.name, category: film.category, strength: photo.look.strength, number: n + 1, fallbackDate: photo.added)
                                let framed = Encoder.watermarked(sized, wm: photo.look.watermark, info: info)
                                try Encoder.encode(framed, to: url, format: options.format, quality: options.quality, properties: source.properties, stripGPS: options.stripGPS)
                            }
                            return url
                        }.value
                        urls.append(url)
                    } catch {
                        failures += 1
                        lastError = describeError(error)
                        message = lastError
                    }
                case .success(nil), .failure(HookError.cancelled):
                    cleanupTempExportFiles(urls)
                    exportStatus = ExportStatus(text: "已取消导出", ok: false)
                    return
                case .failure(let error):
                    failures += 1
                    lastError = describeError(error)
                    message = lastError
                }
            } else {
                // Decode, render and encode all happen on the single render worker, one photo at a time.
                let r = await queue.run(priority: .export, key: "export-\(photo.id)", runtime: runtime, film: film, look: photo.look,
                                        input: { try source.makeBuffer(maxEdge: edge, runtime: runtime, pipeline: rawMode, indigoMode: indigoMode) },
                                        finish: { (rendered: PixelBuffer) -> URL in
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cxo-export-\(base)-\(stamp)-\(n).\(options.format.fileExtension)")
                    try autoreleasepool {
                        let info = WatermarkInfo(properties: source.properties, film: film.name, category: film.category, strength: photo.look.strength, number: n + 1, fallbackDate: photo.added)
                        let framed = Encoder.watermarked(rendered, wm: photo.look.watermark, info: info)
                        try Encoder.encode(framed, to: url, format: options.format, quality: options.quality, properties: source.properties, stripGPS: options.stripGPS)
                    }
                    return url
                })
                switch r {
                case .success(let url?): urls.append(url)
                case .success(nil):
                    cleanupTempExportFiles(urls)
                    exportStatus = ExportStatus(text: "已取消导出", ok: false)
                    return
                case .failure(let error):
                    failures += 1
                    lastError = describeError(error)
                    message = lastError
                }
            }
        }
        if batchContainsIndigo && exportModeVersion != indigoModeVersion {
            cleanupTempExportFiles(urls)
            exportedURLs = []
            exportSignature = nil
            exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并导出", ok: false)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        exportedURLs = urls
        exportSignature = signature
        if urls.isEmpty {
            exportStatus = ExportStatus(text: "导出失败：\(lastError.isEmpty ? "没有可导出的照片" : lastError)", ok: false)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        } else {
            let tail = failures > 0 ? "，\(failures) 张失败" : ""
            exportStatus = ExportStatus(text: "导出成功：已渲染 \(urls.count) 张\(tail)，可分享、存到文件或存入相册", ok: failures == 0)
            UINotificationFeedbackGenerator().notificationOccurred(failures == 0 ? .success : .warning)
        }
    }

    /// Small live preview of what an export would look like; composed off the main actor, never on the render queue.
    /// Photos that go on the contact sheet: the picked ones, or everything when nothing is picked.
    var sheetPhotos: [Photo] { selection.isEmpty ? photos : photos.filter { selection.contains($0.id) } }

    func exportPreview(mode: ExportMode, options: ExportOptions) async -> UIImage? {
        guard let runtime else { return nil }
        switch mode {
        case .single:
            guard let i = currentIndex, let cg = (preWatermarkResult ?? result)?.cgImage,
                  photos[i].ready, let film = runtime.films.first(where: { $0.id == photos[i].filmID }) else { return nil }
            let info = WatermarkInfo(properties: photos[i].source.properties, film: film.name, category: film.category,
                                     strength: photos[i].look.strength, number: i + 1, fallbackDate: photos[i].added)
            let wm = photos[i].look.watermark
            return await Task.detached(priority: .utility) { () -> UIImage? in
                guard var buffer = PixelBuffer.from(cgImage: cg) else { return nil }
                if let small = buffer.downscaled(maxEdge: 1400) { buffer = small }
                return Encoder.watermarked(buffer, wm: wm, info: info).uiImage()
            }.value
        case .sheet:
            var frames: [(buffer: PixelBuffer, name: String, category: String, params: String, vertical: Bool, crop: SheetCrop)] = []
            for photo in sheetPhotos {
                guard let film = runtime.films.first(where: { $0.id == photo.filmID }) else { continue }
                guard let buffer = photo.stripImage?.cgImage.flatMap({ PixelBuffer.from(cgImage: $0) })
                        ?? photo.thumb
                        ?? photo.placeholder?.cgImage.flatMap({ PixelBuffer.from(cgImage: $0) }) else { return nil }
                let params = WatermarkInfo(properties: photo.source.properties, film: film.name, category: film.category,
                                           strength: photo.look.strength, number: 1).edgeParams
                frames.append((buffer, film.name, film.category, params, photo.sheetVertical, photo.sheetCrop))
            }
            let is135 = options.sheetFormat == .f135, cols = options.sheetColumns, vertical = options.sheetVertical
            let done = frames
            return await Task.detached(priority: .utility) { () -> UIImage? in
                Encoder.contactSheet(done, is135: is135, columns: cols, cellEdge: 260, vertical: vertical)?.uiImage()
            }.value
        }
    }

    /// Renders every open photo with its own film and look, then lays them out as one contact sheet.
    func exportSheet(signature: String? = nil) async {
        guard let runtime, !photos.isEmpty, !isExporting else { return }
        guard !copying || !selection.isEmpty else {
            exportStatus = ExportStatus(text: "请等待全部文件复制完成后再生成索引图", ok: false)
            return
        }
        let targetIDs = sheetPhotos.map(\.id)
        guard !targetIDs.isEmpty else { return }
        isExporting = true
        beginExportBackgroundPause()
        defer {
            isExporting = false
            exportTask = nil
            endExportBackgroundPause()
        }
        message = nil
        clearExportResult()
        let options = exportOptions
        let rawMode = RawPipeline(rawValue: cameraRawPipeline) ?? .original
        let indigoMode = indigoColorMode
        let exportModeVersion = indigoModeVersion
        let batchContainsIndigo = targetIDs.contains { id in
            photos.first(where: { $0.id == id })?.source.isIndigoDNG == true
        }
        let cols = max(1, min(options.sheetColumns, targetIDs.count))
        let edge = Int(min(1000.0, 6000.0 / Double(cols)))
        var frames: [(buffer: PixelBuffer, name: String, category: String, params: String, vertical: Bool, crop: SheetCrop)] = []
        for (n, targetID) in targetIDs.enumerated() {
            guard !Task.isCancelled else {
                exportStatus = ExportStatus(text: "已取消生成索引图", ok: false)
                return
            }
            if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                exportedURLs = []
                exportSignature = nil
                exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并生成索引图", ok: false)
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                return
            }
            exportProgress = "\(n + 1) / \(targetIDs.count)"
            guard let photo = await ensureReadyForExport(targetID, indigoMode: indigoMode, modeVersion: exportModeVersion),
                  let film = runtime.films.first(where: { $0.id == photo.filmID }) else { continue }
            if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                exportedURLs = []
                exportSignature = nil
                exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并生成索引图", ok: false)
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                return
            }
            let source = photo.source
            let longest = max(source.pixelSize.width, source.pixelSize.height)
            let r = await queue.run(priority: .export, key: "export-sheet-\(photo.id)", runtime: runtime, film: film, look: photo.look,
                                    options: compositionOptions(for: photo),
                                    input: { try source.makeBuffer(maxEdge: min(edge, longest), runtime: runtime, pipeline: rawMode, indigoMode: indigoMode) },
                                    finish: { (b: PixelBuffer) -> PixelBuffer in b })
            switch r {
            case .success(let buffer?):
                let params = WatermarkInfo(properties: source.properties, film: film.name, category: film.category,
                                           strength: photo.look.strength, number: n + 1).edgeParams
                frames.append((buffer, film.name, film.category, params, photo.sheetVertical, photo.sheetCrop))
            case .success(nil):
                exportStatus = ExportStatus(text: "已取消生成索引图", ok: false)
                return
            case .failure(let error): message = error.localizedDescription
            }
        }
        guard !Task.isCancelled else { return }
        if batchContainsIndigo && exportModeVersion != indigoModeVersion {
            exportedURLs = []
            exportSignature = nil
            exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并生成索引图", ok: false)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        // Compositing and encoding a large contact sheet must not block the main actor.
        let completedFrames = frames
        do {
            let url = try await Task.detached(priority: .userInitiated) { () -> URL in
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cxo-export-sheet-\(UUID().uuidString).\(options.format.fileExtension)")
                try autoreleasepool {
                    guard let sheet = Encoder.contactSheet(completedFrames, is135: options.sheetFormat == .f135,
                                                           columns: cols, cellEdge: Double(edge), vertical: options.sheetVertical) else {
                        throw AppError.message("无法生成索引图")
                    }
                    try Encoder.encode(sheet, to: url, format: options.format, quality: options.quality, properties: [:])
                }
                return url
            }.value
            guard !Task.isCancelled else {
                cleanupTempExportFiles([url])
                return
            }
            if batchContainsIndigo && exportModeVersion != indigoModeVersion {
                cleanupTempExportFiles([url])
                exportedURLs = []
                exportSignature = nil
                exportStatus = ExportStatus(text: "Indigo 色彩模式已切换，请重新渲染并生成索引图", ok: false)
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                return
            }
            exportedURLs = [url]
            exportSignature = signature
            exportStatus = ExportStatus(text: "导出成功：索引图已生成（\(completedFrames.count) 张），可分享、存到文件或存入相册", ok: true)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            message = error.localizedDescription
            exportStatus = ExportStatus(text: "导出失败：\(error.localizedDescription)", ok: false)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func saveToPhotos() async {
        guard !exportedURLs.isEmpty, !isSavingToPhotos else { return }
        isSavingToPhotos = true
        defer { isSavingToPhotos = false }
        let urls = exportedURLs
        do {
            try await Encoder.saveToPhotos(urls)
            exportStatus = ExportStatus(text: "已存入相册（\(urls.count) 张）", ok: true)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            exportStatus = ExportStatus(text: "存入相册失败：\(error.localizedDescription)", ok: false)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    // MARK: Super-Resolution Patch Sample

    func srSample(
        center: CGPoint,
        scale: SuperResScale,
        progress: (@MainActor (Double) -> Void)? = nil,
        completion: @escaping @MainActor (UIImage?, UIImage?, CGSize?, String?, String?) -> Void
    ) {
        guard let srcCG = (preWatermarkResult ?? result ?? original)?.cgImage else {
            completion(nil, nil, nil, nil, "当前照片预览尚未就绪")
            return
        }
        let detail = look.superRes.detail
        let imgW = srcCG.width
        let imgH = srcCG.height
        let patchSide = min(384, min(imgW, imgH))
        let regionFrac = CGSize(
            width: CGFloat(patchSide) / CGFloat(max(1, imgW)),
            height: CGFloat(patchSide) / CGFloat(max(1, imgH))
        )
        Task.detached(priority: .userInitiated) {
            do {
                let out = try SuperRes.upscalePatch(
                    sourceCGImage: srcCG,
                    center: center,
                    scale: scale,
                    detail: detail,
                    progress: { p in
                        if let progress {
                            Task { @MainActor in progress(p) }
                        }
                    }
                )
                let baseUI = UIImage(cgImage: out.base, scale: 1, orientation: .up)
                let srUI = UIImage(cgImage: out.sr, scale: 1, orientation: .up)
                await MainActor.run {
                    completion(baseUI, srUI, regionFrac, out.modelName, nil)
                }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run {
                    completion(nil, nil, nil, nil, msg)
                }
            }
        }
    }

    // MARK: Bindings

    func intBinding(_ path: WritableKeyPath<Look, Int>) -> Binding<Double> {
        Binding(get: { Double(self.look[keyPath: path]) }, set: { self.look[keyPath: path] = Int($0.rounded()) })
    }
    func floatBinding(_ path: WritableKeyPath<Look, Float>) -> Binding<Double> {
        Binding(get: { Double(self.look[keyPath: path]) }, set: { self.look[keyPath: path] = Float($0) })
    }
    func doubleBinding(_ path: WritableKeyPath<Look, Double>) -> Binding<Double> {
        Binding(get: { self.look[keyPath: path] }, set: { self.look[keyPath: path] = $0 })
    }
}
