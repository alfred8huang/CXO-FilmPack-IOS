import Foundation
import CoreFoundation
import os

// MARK: - Assertion Helper

@inline(__always)
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

// MARK: - Minimal macOS UI/Engine Shims for Verbatim Production EditorModel & ControlViews Methods

private let rawLog = OSLog(subsystem: "CXOFilmPack.TimingTest", category: "RAW")

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

enum HookError: Error {
    case cancelled
}

enum RawPipeline: String, Sendable {
    case original
}

enum IndigoColorMode: String, CaseIterable, Sendable {
    case linear = "linear"
    case adobeSDR = "adobeSDR"
}

enum ExportMode: String, Hashable { case single, sheet }
enum ExportScope: Hashable { case current, selected, all }
enum OutputFormat: String { case jpeg, png; var fileExtension: String { rawValue } }
enum WatermarkStyle: String { case none }
enum StripOrientation: String { case horizontal }
enum SheetFormat: String { case f135 }

struct SheetCrop: Equatable {
    var x: Double = 0
    var y: Double = 0
    var zoom: Double = 1
}

struct PerspectiveConfig: Equatable {
    var appliesGeometry: Bool = false
    var correctsPerspective: Bool = false
}

struct DenoiseConfig: Equatable {
    var enabled: Bool = false
}

struct Pose: Equatable {}

struct Look: Equatable {
    var strength: Int = 100
    var perspective = PerspectiveConfig()
    var denoise = DenoiseConfig()
}

struct ExportOptions: Equatable {
    var format: OutputFormat = .jpeg
    var quality: Int = 95
    var maxEdge: Int = 0
    var style: WatermarkStyle = .none
    var orientation: StripOrientation = .horizontal
    var sheetFormat: SheetFormat = .f135
    var sheetColumns: Int = 4
    var sheetVertical: Bool = false
}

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

final class UIImage: @unchecked Sendable {
    let tag: String
    let cgImage: DummyCGImage? = DummyCGImage()
    init(tag: String) { self.tag = tag }
}

struct DummyCGImage {
    let bytesPerRow = 16
    let height = 16
}

struct UINotificationFeedbackGenerator {
    enum FeedbackType { case success, warning, error }
    func notificationOccurred(_ type: FeedbackType) {}
}

struct FilmEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let category: String = "Color"
}

final class FilmRuntime: @unchecked Sendable {
    let films: [FilmEntry] = [
        FilmEntry(id: "portra400", name: "Portra 400"),
        FilmEntry(id: "gold200", name: "Gold 200")
    ]
}

struct PixelBuffer: @unchecked Sendable {
    let tag: String
    let width: Int
    let height: Int
    let isFloat: Bool
    let is16: Bool
    let linearRaw: Bool?
    let cameraRaw: Bool?
    let supportsAIDenoise: Bool
    let data: Data

    init(tag: String, isFloat: Bool = false, is16: Bool = false, linearRaw: Bool? = nil, cameraRaw: Bool? = nil, supportsAIDenoise: Bool = false) {
        self.tag = tag
        self.width = 360
        self.height = 240
        self.isFloat = isFloat
        self.is16 = is16
        self.linearRaw = linearRaw
        self.cameraRaw = cameraRaw
        self.supportsAIDenoise = supportsAIDenoise
        self.data = Data(count: 64)
    }

    func uiImage() -> UIImage? { UIImage(tag: tag) }
    func downscaled(maxEdge: Int) -> PixelBuffer? {
        PixelBuffer(tag: "\(tag)-down\(maxEdge)", isFloat: isFloat, is16: is16, linearRaw: linearRaw, cameraRaw: cameraRaw, supportsAIDenoise: supportsAIDenoise)
    }
}

enum RawRoute: Equatable {
    case cameraRaw
    case raw9Linear
    case multiFrameRaw
    case standard

    init(_ buffer: PixelBuffer) {
        if buffer.linearRaw != nil { self = .raw9Linear }
        else if buffer.supportsAIDenoise { self = .cameraRaw }
        else if buffer.cameraRaw != nil { self = .multiFrameRaw }
        else { self = .standard }
    }
}

enum ImportPhase {
    case placeholder, decoding, ready, rendered, failed(String), cancelled
}

final class SourceImage: @unchecked Sendable {
    let label: String
    let isIndigoDNG: Bool
    let isProRAW: Bool
    let pixelSize = (width: 3000, height: 2000)
    let properties: [String: Any] = [:]

    init(label: String, isIndigoDNG: Bool, isProRAW: Bool = false) {
        self.label = label
        self.isIndigoDNG = isIndigoDNG
        self.isProRAW = isProRAW
    }

    func makeBuffer(maxEdge: Int, runtime: FilmRuntime, pipeline: RawPipeline, indigoMode: IndigoColorMode, cancellation: Progress? = nil) throws -> PixelBuffer {
        if isIndigoDNG {
            if indigoMode == .adobeSDR {
                return PixelBuffer(tag: "\(label)-e\(maxEdge)-adobeSDR", isFloat: false, is16: true, linearRaw: nil)
            } else {
                return PixelBuffer(tag: "\(label)-e\(maxEdge)-linear", isFloat: true, is16: false, linearRaw: true)
            }
        } else if isProRAW {
            return PixelBuffer(tag: "\(label)-e\(maxEdge)-proraw", isFloat: true, is16: false, linearRaw: true)
        } else {
            return PixelBuffer(tag: "\(label)-e\(maxEdge)-jpeg", isFloat: false, is16: false, linearRaw: nil)
        }
    }
}

struct Photo: Identifiable {
    var phase = ImportPhase.placeholder
    var placeholder: UIImage?
    var traceID: OSSignpostID?
    var ready: Bool { thumb != nil }
    var id = UUID()
    let source: SourceImage
    let persistedFilename: String? = nil
    let name: String
    var thumb: PixelBuffer?
    var originalThumb: UIImage?
    var look = Look()
    var filmID: String
    var stripImage: UIImage?
    var analyzedPose: Pose?
    var sheetVertical = false
    var sheetCrop = SheetCrop()
    var rawRoute: RawRoute = .standard
}

struct PhotoOptions: @unchecked Sendable {}

struct WatermarkInfo {
    let properties: [String: Any]
    let film: String
    let category: String
    let strength: Int
    let number: Int
    var edgeParams: String { "p" }
}

final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = false
    private var released = false
    private var cancelled = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Bool, Never>] = []

    func enter() async -> Bool {
        let shouldWait: Bool = lock.withLock {
            arrived = true
            let w = arrivalWaiters
            arrivalWaiters.removeAll()
            for c in w { c.resume() }
            if cancelled { return false }
            if released { return false }
            return true
        }
        if !shouldWait {
            return lock.withLock { !cancelled }
        }
        return await withCheckedContinuation { cont in
            lock.withLock {
                if cancelled {
                    cont.resume(returning: false)
                } else if released {
                    cont.resume(returning: true)
                } else {
                    releaseWaiters.append(cont)
                }
            }
        }
    }

    func waitUntilEntered() async {
        let already: Bool = lock.withLock { arrived }
        if already { return }
        await withCheckedContinuation { cont in
            lock.withLock {
                if arrived {
                    cont.resume()
                } else {
                    arrivalWaiters.append(cont)
                }
            }
        }
    }

    func release() {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            released = true
            let w = releaseWaiters
            releaseWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume(returning: true) }
    }

    func cancel() {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            cancelled = true
            let w = releaseWaiters
            releaseWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume(returning: false) }
    }
}

enum Encoder {
    private static let lock = NSLock()
    nonisolated(unsafe) static var encodedURLs: [URL] = []
    nonisolated(unsafe) static var sheetEncodeGate: TestGate? = nil

    static func reset() {
        lock.withLock {
            encodedURLs.removeAll()
            sheetEncodeGate = nil
        }
    }

    static func watermarked(_ buf: PixelBuffer, style: WatermarkStyle, info: WatermarkInfo, orientation: StripOrientation) -> PixelBuffer {
        buf
    }

    static func contactSheet(
        _ frames: [(buffer: PixelBuffer, name: String, category: String, params: String, vertical: Bool, crop: SheetCrop)],
        is135: Bool, columns: Int, cellEdge: Double, vertical: Bool
    ) -> PixelBuffer? {
        guard !frames.isEmpty else { return nil }
        return PixelBuffer(tag: "sheet-\(frames.count)")
    }

    static func encode(_ buf: PixelBuffer, to url: URL, format: OutputFormat, quality: Int, properties: [String: Any]) throws {
        try Data("encoded-\(buf.tag)".utf8).write(to: url)
        let gate: TestGate? = lock.withLock {
            encodedURLs.append(url)
            return buf.tag.hasPrefix("sheet-") ? sheetEncodeGate : nil
        }
        if let gate {
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                _ = await gate.enter()
                sem.signal()
            }
            sem.wait()
        }
    }
}

/// Controlled RenderQueue supporting exact deterministic pauses per job key while preserving real cancellation semantics.
final class RenderQueue: @unchecked Sendable {
    enum Priority { case preview, export, thumbnail, strip }

    private let lock = NSLock()
    private var armedGates: [(prefix: String, gate: TestGate)] = []
    private var activeJobs: [(id: UUID, key: String, gate: TestGate?)] = []
    private(set) var cancelledPrefixes: [String] = []
    private(set) var executedKeys: [String] = []

    func armGate(forKeyPrefix prefix: String) -> TestGate {
        let gate = TestGate()
        lock.withLock { armedGates.append((prefix, gate)) }
        return gate
    }

    func resetLogs() {
        lock.withLock {
            cancelledPrefixes.removeAll()
            executedKeys.removeAll()
            armedGates.removeAll()
            activeJobs.removeAll()
        }
    }

    private func takeGate(forKey key: String) -> TestGate? {
        lock.withLock {
            if let idx = armedGates.firstIndex(where: { key.hasPrefix($0.prefix) }) {
                return armedGates.remove(at: idx).gate
            }
            return nil
        }
    }

    func cancelPreparation(key: String) {}

    func cancel(keyPrefix prefix: String) {
        let toCancel: [TestGate] = lock.withLock {
            cancelledPrefixes.append(prefix)
            return activeJobs.compactMap { $0.key.hasPrefix(prefix) ? $0.gate : nil }
        }
        for g in toCancel { g.cancel() }
    }

    func cancel(where predicate: (String) -> Bool) {
        let toCancel: [TestGate] = lock.withLock {
            return activeJobs.compactMap { predicate($0.key) ? $0.gate : nil }
        }
        for g in toCancel { g.cancel() }
    }

    func run<T: Sendable>(
        priority: Priority,
        key: String,
        runtime: FilmRuntime,
        film: FilmEntry?,
        look: Look,
        options: PhotoOptions? = nil,
        input: @escaping () throws -> PixelBuffer,
        finish: @escaping (PixelBuffer) throws -> T
    ) async -> Result<T?, Error> {
        let jobID = UUID()
        let gate = takeGate(forKey: key)
        lock.withLock {
            executedKeys.append(key)
            activeJobs.append((jobID, key, gate))
        }
        defer {
            lock.withLock { activeJobs.removeAll { $0.id == jobID } }
        }
        if let gate {
            let ok = await gate.enter()
            if !ok { return .success(nil) }
        }
        do {
            let buf = try input()
            let rendered = film.map { f in
                PixelBuffer(tag: "\(buf.tag)+\(f.id)", isFloat: buf.isFloat, is16: buf.is16, linearRaw: buf.linearRaw, cameraRaw: buf.cameraRaw, supportsAIDenoise: buf.supportsAIDenoise)
            } ?? buf
            let out = try finish(rendered)
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    func photo(
        source: SourceImage,
        runtime: FilmRuntime,
        film: FilmEntry,
        look: Look,
        options: PhotoOptions,
        previewEdge: Int?,
        key: String,
        indigoMode: IndigoColorMode
    ) async -> Result<PixelBuffer?, Error> {
        await run(priority: previewEdge == nil ? .export : .preview, key: key, runtime: runtime, film: film, look: look,
                  input: { try source.makeBuffer(maxEdge: previewEdge ?? 2000, runtime: runtime, pipeline: .original, indigoMode: indigoMode) },
                  finish: { $0 })
    }
}

struct ThumbLRUCache {
    let maxCount: Int
    private var storage: [String: UIImage] = [:]
    private var order: [String] = []
    init(maxCount: Int = 120) { self.maxCount = max(1, maxCount) }
    var count: Int { storage.count }
    mutating func get(_ key: String) -> UIImage? { storage[key] }
    func peek(_ key: String) -> UIImage? { storage[key] }
    mutating func set(_ key: String, image: UIImage) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        storage[key] = image
        order.append(key)
    }
    mutating func removeValues(withPrefix prefix: String) {
        storage = storage.filter { !$0.key.hasPrefix(prefix) }
        order.removeAll { $0.hasPrefix(prefix) }
    }
    mutating func removeAll() { storage.removeAll(); order.removeAll() }
}

// MARK: - Production Editor Harness (verbatim methods spliced from EditorModel.swift)

@MainActor
final class ProductionEditorHarness {
    var runtime: FilmRuntime? = FilmRuntime()
    var photos: [Photo] = []
    var currentID: UUID?
    var original: UIImage?
    var result: UIImage?
    var photoToken = 0
    var selectedFilm: FilmEntry?
    var look = Look()
    var isRendering = false {
        didSet { if !isRendering && oldValue { decodeNext() } }
    }
    var renderStatus: RenderStatus = .idle
    var renderVersion = 0
    var message: String? = nil
    var exportOptions = ExportOptions()
    let cameraRawPipeline = RawPipeline.original.rawValue
    private(set) var indigoModeVersion: UInt64 = 0
    var indigoColorMode: IndigoColorMode = .linear {
        didSet {
            guard indigoColorMode != oldValue else { return }
            handleIndigoColorModeChange()
        }
    }
    var isExporting = false
    var backgroundWorkResumeToken = 0
    var exportProgress = ""
    var exportStageLabel = ""
    var exportStageFraction: Double? = nil
    var exportedURLs: [URL] = []
    var exportStatus: ExportStatus?
    var exportSignature: String? = nil
    var currentPose: Pose? = nil
    var selection: Set<UUID> = []

    var renderStatusTask: Task<Void, Never>?
    var exportTask: Task<Void, Never>?
    var isSwitching = false
    var previewBuffer: PixelBuffer?
    var renderTask: Task<Void, Never>?
    var renderGeneration = 0
    var adjustmentGeneration: Int?
    var adjustmentPending = false
    let queue = RenderQueue()
    var thumbs = ThumbLRUCache(maxCount: 120)
    var isBackgroundWorkPaused = false
    var deferredStripIDs: Set<UUID> = []
    var pendingStripRefreshAfterDecode: Set<UUID> = []
    var activeDecodeProgress: Progress?
    var activeDecodeToken: UUID?
    var activeDecodePhotoID: UUID?
    var copying = false
    var decoding = false

    var currentIndex: Int? { photos.firstIndex { $0.id == currentID } }
    var currentPhoto: Photo? { currentIndex.map { photos[$0] } }
    var source: SourceImage? { currentIndex.map { photos[$0].source } }
    var sheetPhotos: [Photo] { selection.isEmpty ? photos : photos.filter { selection.contains($0.id) } }

    init() {
        selectedFilm = runtime?.films.first
    }

    func setRenderError(_ text: String) { renderStatus = .error(text) }
    func setRenderReady(duration: TimeInterval) { renderStatus = .ready(duration: duration) }
    func scheduleSessionSave() {}
    func compositionOptions(for photo: Photo) -> PhotoOptions? { nil }
    func makePhotoOptions(look: Look, route: RawRoute, photoID: UUID, onProgress: ((String, Double) -> Void)? = nil) -> PhotoOptions { PhotoOptions() }
    func updateExportStage(index: Int, total: Int, stage: String, fraction: Double) {}
    func describeError(_ error: Error) -> String { error.localizedDescription }
    func triggerDecodeNext() { decodeNext() }
    func triggerRefreshStrip(_ id: UUID) { refreshStrip(id) }

    // __EXTRACTED_PRODUCTION_EDITOR_METHODS__
}

// MARK: - Production ExportView Signature Harness (verbatim computed property spliced from ControlViews.swift)

@MainActor
struct ProductionExportViewHarness {
    let model: ProductionEditorHarness
    let mode: ExportMode
    var scope: ExportScope = .current

    private var effectiveScope: ExportScope {
        if model.photos.count < 2 { return .current }
        if scope == .selected && model.selection.isEmpty { return .current }
        return scope
    }

    // __EXTRACTED_PRODUCTION_EXPORT_SIGNATURE__

    var signatureForTest: String { currentExportSignature }
    var hasFreshExportForTest: Bool {
        !model.exportedURLs.isEmpty && model.exportSignature == currentExportSignature && !model.isExporting
    }
}

// MARK: - Helper to wait for async condition on MainActor

@MainActor
func waitUntil(timeoutSeconds: Double = 3.0, _ predicate: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while !predicate() {
        if Date() > deadline { return false }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return true
}

// MARK: - Main Timing Regression Suite

@main
struct IndigoTimingRegressionTests {
    @MainActor
    static func main() async throws {
        // ── T1: Non-Indigo (JPEG & Apple ProRAW) in-flight preview survives Indigo mode switch; isRendering & background decode recover ──
        for (kindLabel, nonIndigoSource) in [
            ("JPEG", SourceImage(label: "jpeg", isIndigoDNG: false, isProRAW: false)),
            ("AppleProRAW", SourceImage(label: "proraw", isIndigoDNG: false, isProRAW: true))
        ] {
            let m = ProductionEditorHarness()
            let filmID = m.runtime!.films[0].id
            let nonIndigoID = UUID()
            let bgIndigoID = UUID()

            var nonIndigoPhoto = Photo(phase: .ready, id: nonIndigoID, source: nonIndigoSource, name: kindLabel, filmID: filmID)
            nonIndigoPhoto.thumb = try nonIndigoSource.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            nonIndigoPhoto.originalThumb = nonIndigoPhoto.thumb?.uiImage()

            let bgIndigoSource = SourceImage(label: "bgIndigo", isIndigoDNG: true)
            var bgIndigoPhoto = Photo(phase: .rendered, id: bgIndigoID, source: bgIndigoSource, name: "IndigoBG", filmID: filmID)
            bgIndigoPhoto.thumb = try bgIndigoSource.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            bgIndigoPhoto.originalThumb = bgIndigoPhoto.thumb?.uiImage()
            bgIndigoPhoto.stripImage = UIImage(tag: "old-indigo-strip-linear")
            bgIndigoPhoto.rawRoute = .raw9Linear

            m.photos = [nonIndigoPhoto, bgIndigoPhoto]

            // Pre-populate non-Indigo film thumbnail cache and verify it survives Indigo mode switch.
            m.currentID = nonIndigoID
            let preThumb = await m.thumbnail(for: m.runtime!.films[0])
            expect(preThumb != nil, "T1(\(kindLabel)): initial film thumbnail failed")

            // Pause 2000px preview-original and subsequent film preview render.
            let origGate = m.queue.armGate(forKeyPrefix: "preview-original")
            let renderGate = m.queue.armGate(forKeyPrefix: "preview")
            m.selectPhoto(nonIndigoID)
            await origGate.waitUntilEntered()
            expect(m.isRendering == true && m.previewBuffer == nil, "T1(\(kindLabel)): expected isRendering=true during preview-original")

            // Switch Indigo mode WHILE non-Indigo 2000px preview is in flight!
            m.indigoColorMode = .adobeSDR
            expect(m.cachedThumbnail(for: m.runtime!.films[0]) != nil,
                   "T1(\(kindLabel)): non-Indigo film thumbnail cache must NOT be evicted by Indigo mode switch")
            expect(m.photos[1].thumb == nil && m.photos[1].originalThumb == nil && m.photos[1].stripImage == nil,
                   "T1(\(kindLabel)): background Indigo photo caches must be invalidated on mode switch")
            expect(m.decoding == false,
                   "T1(\(kindLabel)): background decode must wait while current ready non-Indigo photo is rendering")

            // Release 2000px preview-original -> must NOT be dropped!
            origGate.release()
            await renderGate.waitUntilEntered()
            expect(m.previewBuffer != nil && m.original != nil,
                   "T1(\(kindLabel)): non-Indigo previewBuffer/original was dropped after Indigo mode switch!")

            // Switch Indigo mode AGAIN while non-Indigo scheduleRender is in flight!
            m.indigoColorMode = .linear
            renderGate.release()

            // Non-Indigo render must complete, clear isRendering, AND resume background Indigo decode + strip refresh!
            let nonIndigoDone = await waitUntil {
                !m.isRendering && m.result != nil && m.photos[0].stripImage != nil
            }
            expect(nonIndigoDone, "T1(\(kindLabel)): non-Indigo scheduleRender stalled or dropped after Indigo mode switch (isRendering=\(m.isRendering))")

            let bgRecovered = await waitUntil {
                m.photos[1].thumb?.tag == "bgIndigo-e360-linear" &&
                m.photos[1].stripImage?.tag == "bgIndigo-e360-linear+portra400"
            }
            expect(bgRecovered, "T1(\(kindLabel)): background Indigo decode/strip did not recover after non-Indigo render finished")

            // Also verify non-Indigo first import (decodeNext) & refreshStrip are NOT dropped on Indigo mode switch.
            let extraNonIndigoID = UUID()
            let extraSource = SourceImage(label: "\(kindLabel)2", isIndigoDNG: false, isProRAW: nonIndigoSource.isProRAW)
            m.photos.append(Photo(phase: .placeholder, id: extraNonIndigoID, source: extraSource, name: "\(kindLabel)2", filmID: filmID))
            let importGate = m.queue.armGate(forKeyPrefix: "import-\(extraNonIndigoID)")
            m.triggerDecodeNext()
            await importGate.waitUntilEntered()
            m.indigoColorMode = .adobeSDR
            importGate.release()
            let extraReady = await waitUntil { m.photos[2].ready && m.photos[2].originalThumb != nil }
            expect(extraReady, "T1(\(kindLabel)): non-Indigo first import was dropped by Indigo mode switch")

            let stripGate = m.queue.armGate(forKeyPrefix: "strip-\(extraNonIndigoID)")
            m.triggerRefreshStrip(extraNonIndigoID)
            await stripGate.waitUntilEntered()
            m.indigoColorMode = .linear
            stripGate.release()
            let stripReady = await waitUntil { m.photos[2].stripImage != nil }
            expect(stripReady, "T1(\(kindLabel)): non-Indigo refreshStrip was dropped or cancelled by Indigo mode switch")
        }
        print("PASS [T1/5]: Non-Indigo (JPEG & Apple ProRAW) preview/render/import/strip survive Indigo mode switch & resume background decode")

        // ── T2: Indigo rapid B -> A -> B during first import & non-current refresh (only latest version publishes) ──
        do {
            let m = ProductionEditorHarness()
            let filmID = m.runtime!.films[0].id
            let indigoID = UUID()
            let bgIndigoID = UUID()
            let indigoSrc = SourceImage(label: "indigoCur", isIndigoDNG: true)
            let bgSrc = SourceImage(label: "indigoBg", isIndigoDNG: true)

            let curPhoto = Photo(phase: .placeholder, id: indigoID, source: indigoSrc, name: "IndigoCur", filmID: filmID)
            var bgPhoto = Photo(phase: .rendered, id: bgIndigoID, source: bgSrc, name: "IndigoBg", filmID: filmID)
            bgPhoto.thumb = try bgSrc.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            bgPhoto.originalThumb = bgPhoto.thumb?.uiImage()
            bgPhoto.stripImage = UIImage(tag: "stale-bg-strip")
            m.photos = [curPhoto, bgPhoto]
            m.currentID = indigoID

            // Start v0 (Mode B) decode, pause it.
            let g0 = m.queue.armGate(forKeyPrefix: "import-\(indigoID)")
            m.triggerDecodeNext()
            await g0.waitUntilEntered()

            // Rapid switch B -> A (v1), pause v1 decode.
            let g1 = m.queue.armGate(forKeyPrefix: "import-\(indigoID)")
            m.indigoColorMode = .adobeSDR
            await g1.waitUntilEntered()

            // Rapid switch A -> B (v2), pause v2 decode.
            let g2 = m.queue.armGate(forKeyPrefix: "import-\(indigoID)")
            m.indigoColorMode = .linear
            await g2.waitUntilEntered()

            // Release stale v0 and v1 BEFORE v2 completes!
            g0.release()
            g1.release()
            try? await Task.sleep(nanoseconds: 40_000_000)
            expect(m.photos[0].thumb == nil && m.photos[0].originalThumb == nil,
                   "T2: stale v0/v1 decode wrote back before v2 completed!")
            expect(m.decoding == true && m.activeDecodePhotoID == indigoID,
                   "T2: stale v0/v1 clobbered activeDecodeToken/decoding owned by v2!")

            // Now release v2 -> must publish Mode B (v2) for both current Indigo and background Indigo strip!
            g2.release()
            let v2Done = await waitUntil {
                m.photos[0].thumb?.tag == "indigoCur-e360-linear" &&
                m.result?.tag == "indigoCur-e2000-linear+portra400" &&
                !m.isRendering &&
                m.photos[1].thumb?.tag == "indigoBg-e360-linear" &&
                m.photos[1].stripImage?.tag == "indigoBg-e360-linear+portra400"
            }
            expect(v2Done, "T2: rapid B->A->B failed to converge cleanly to latest v2 state")

            // Also verify stale non-current Indigo refreshStrip returning late is ignored.
            let staleStripGate = m.queue.armGate(forKeyPrefix: "strip-\(bgIndigoID)")
            m.triggerRefreshStrip(bgIndigoID)
            await staleStripGate.waitUntilEntered()
            m.indigoColorMode = .adobeSDR // cancels stale strip & re-decodes bgIndigo in adobeSDR
            staleStripGate.release()
            let bgUpdated = await waitUntil {
                m.photos[1].thumb?.tag == "indigoBg-e360-adobeSDR" &&
                m.photos[1].stripImage?.tag == "indigoBg-e360-adobeSDR+portra400" &&
                m.result?.tag == "indigoCur-e2000-adobeSDR+portra400"
            }
            expect(bgUpdated, "T2: background Indigo strip/preview did not update to adobeSDR cleanly")
            _ = curPhoto
        }
        print("PASS [T2/5]: Indigo rapid B->A->B (import + current preview + non-current strip) publishes only latest version")

        // ── T3: Batch export containing Indigo rejects publish & cleans temp files on mid-export mode switch ──
        do {
            Encoder.reset()
            let m = ProductionEditorHarness()
            let filmID = m.runtime!.films[0].id
            let jpegID = UUID(), indigoID = UUID()
            let jpegSrc = SourceImage(label: "expJpeg", isIndigoDNG: false)
            let indigoSrc = SourceImage(label: "expIndigo", isIndigoDNG: true)

            var p1 = Photo(phase: .ready, id: jpegID, source: jpegSrc, name: "J1", filmID: filmID)
            p1.thumb = try jpegSrc.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            p1.originalThumb = p1.thumb?.uiImage()
            // Indigo photo starts unready (.placeholder) to test mode switch during ensureReadyForExport (T3a)
            let p2 = Photo(phase: .placeholder, id: indigoID, source: indigoSrc, name: "I1", filmID: filmID)
            m.photos = [p1, p2]
            m.currentID = jpegID

            let view = ProductionExportViewHarness(model: m, mode: .single, scope: .all)
            let sigLinear = view.signatureForTest

            // T3a: Mode switch during ensureReadyForExport(indigoID) after JPEG already wrote temp file
            let prepGate = m.queue.armGate(forKeyPrefix: "export-prep-\(indigoID)")
            let t3a = Task { @MainActor in
                await m.export(scope: .all, signature: sigLinear)
            }
            await prepGate.waitUntilEntered()
            expect(Encoder.encodedURLs.count == 1 && FileManager.default.fileExists(atPath: Encoder.encodedURLs[0].path),
                   "T3a: expected JPEG temp file written before Indigo export-prep")
            let jpegTempA = Encoder.encodedURLs[0]

            m.indigoColorMode = .adobeSDR
            prepGate.release()
            await t3a.value

            expect(m.exportedURLs.isEmpty && m.exportSignature == nil && m.exportStatus?.ok == false,
                   "T3a: stale batch export must NOT publish URLs/signature after Indigo mode switch during prep")
            expect(!FileManager.default.fileExists(atPath: jpegTempA.path),
                   "T3a: temp file from stale batch export was not cleaned up!")
            expect(m.photos[1].thumb?.tag != "expIndigo-e360-linear",
                   "T3a: stale export-prep wrote old linear thumb back to model!")

            // Wait for background decode of Indigo in adobeSDR to finish so both photos are ready for T3b
            let readyForT3b = await waitUntil { m.photos[1].thumb?.tag == "expIndigo-e360-adobeSDR" }
            expect(readyForT3b, "T3b setup: Indigo did not finish re-decoding in adobeSDR")

            // T3b: Mode switch during the FINAL full-res export encode right before line 2043 publish!
            Encoder.reset()
            let sigSDR = view.signatureForTest
            let finalExportGate = m.queue.armGate(forKeyPrefix: "export-\(indigoID)")
            let t3b = Task { @MainActor in
                await m.export(scope: .all, signature: sigSDR)
            }
            await finalExportGate.waitUntilEntered()
            m.indigoColorMode = .linear
            finalExportGate.release()
            await t3b.value

            expect(Encoder.encodedURLs.count == 2, "T3b: expected both photos to have written temp files before final publish check")
            for u in Encoder.encodedURLs {
                expect(!FileManager.default.fileExists(atPath: u.path),
                       "T3b: stale batch temp file was NOT deleted before aborting publish: \(u.lastPathComponent)")
            }
            expect(m.exportedURLs.isEmpty && m.exportSignature == nil && m.exportStatus?.ok == false,
                   "T3b: stale batch export published old URLs/signature when mode switched during final encode!")
        }
        print("PASS [T3/5]: Batch export containing Indigo blocks stale publish & cleans temp files on mode switch (prep & final encode)")

        // ── T4: Contact sheet containing Indigo rejects publish & cleans temp file on mid-export mode switch ──
        do {
            Encoder.reset()
            let m = ProductionEditorHarness()
            let filmID = m.runtime!.films[0].id
            let jpegID = UUID(), indigoID = UUID()
            let jpegSrc = SourceImage(label: "shJpeg", isIndigoDNG: false)
            let indigoSrc = SourceImage(label: "shIndigo", isIndigoDNG: true)

            var p1 = Photo(phase: .ready, id: jpegID, source: jpegSrc, name: "J1", filmID: filmID)
            p1.thumb = try jpegSrc.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            var p2 = Photo(phase: .ready, id: indigoID, source: indigoSrc, name: "I1", filmID: filmID)
            p2.thumb = try indigoSrc.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            m.photos = [p1, p2]
            m.currentID = jpegID

            let sheetView = ProductionExportViewHarness(model: m, mode: .sheet)
            let sigSheetLinear = sheetView.signatureForTest

            // T4a: Switch during per-photo sheet render
            let sheetPhotoGate = m.queue.armGate(forKeyPrefix: "export-sheet-\(indigoID)")
            let t4a = Task { @MainActor in
                await m.exportSheet(signature: sigSheetLinear)
            }
            await sheetPhotoGate.waitUntilEntered()
            m.indigoColorMode = .adobeSDR
            sheetPhotoGate.release()
            await t4a.value
            expect(m.exportedURLs.isEmpty && m.exportSignature == nil && m.exportStatus?.ok == false,
                   "T4a: stale contact sheet published after mode switch during frame render")

            let readyForT4b = await waitUntil { m.photos[1].thumb?.tag == "shIndigo-e360-adobeSDR" }
            expect(readyForT4b, "T4b setup: Indigo did not finish re-decoding in adobeSDR")

            // T4b: Switch during detached final contact sheet encode right before line 2157 publish!
            Encoder.reset()
            let sigSheetSDR = sheetView.signatureForTest
            let sheetEncodeGate = TestGate()
            Encoder.sheetEncodeGate = sheetEncodeGate
            let t4b = Task { @MainActor in
                await m.exportSheet(signature: sigSheetSDR)
            }
            await sheetEncodeGate.waitUntilEntered()
            expect(Encoder.encodedURLs.count == 1 && FileManager.default.fileExists(atPath: Encoder.encodedURLs[0].path),
                   "T4b: expected contact sheet temp file written before gate release")
            let sheetTempURL = Encoder.encodedURLs[0]

            m.indigoColorMode = .linear
            sheetEncodeGate.release()
            await t4b.value

            expect(!FileManager.default.fileExists(atPath: sheetTempURL.path),
                   "T4b: stale contact sheet temp file was NOT deleted!")
            expect(m.exportedURLs.isEmpty && m.exportSignature == nil && m.exportStatus?.ok == false,
                   "T4b: stale contact sheet published old URL/signature after mode switch during final encode!")
        }
        print("PASS [T4/5]: Contact sheet containing Indigo blocks stale publish & cleans temp file on mode switch (frame & final encode)")

        // ── T5: Verbatim ControlViews.currentExportSignature includes indigoColorMode & gates Share/Save on hasFreshExport ──
        do {
            let m = ProductionEditorHarness()
            let filmID = m.runtime!.films[0].id
            let p1 = Photo(phase: .ready, id: UUID(), source: SourceImage(label: "a", isIndigoDNG: false), name: "A", filmID: filmID)
            let p2 = Photo(phase: .ready, id: UUID(), source: SourceImage(label: "b", isIndigoDNG: true), name: "B", filmID: filmID)
            m.photos = [p1, p2]
            m.currentID = p1.id
            m.selection = [p2.id]

            for (label, mode, scope) in [
                ("single/current", ExportMode.single, ExportScope.current),
                ("single/selected", ExportMode.single, ExportScope.selected),
                ("single/all", ExportMode.single, ExportScope.all),
                ("sheet", ExportMode.sheet, ExportScope.current)
            ] {
                m.indigoColorMode = .linear
                let view = ProductionExportViewHarness(model: m, mode: mode, scope: scope)
                let sigB = view.signatureForTest
                expect(sigB.contains("|linear|"), "T5(\(label)): signature missing indigoColorMode=linear: \(sigB)")

                m.exportedURLs = [URL(fileURLWithPath: "/tmp/dummy.jpg")]
                m.exportSignature = sigB
                expect(view.hasFreshExportForTest == true, "T5(\(label)): expected hasFreshExport == true for matching signature")

                // Simulate mode change without clearing URLs (worst-case UI guard verification)
                m.isExporting = true
                m.indigoColorMode = .adobeSDR
                m.isExporting = false
                let sigA = view.signatureForTest
                expect(sigA.contains("|adobeSDR|") && sigA != sigB,
                       "T5(\(label)): signature did not change on indigoColorMode switch: \(sigB) vs \(sigA)")
                expect(view.hasFreshExportForTest == false,
                       "T5(\(label)): Share/Save gate must hide stale exportedURLs when signature mismatches indigoColorMode")
                m.exportedURLs = []
                m.exportSignature = nil
            }

            // Static structural check on production ControlViews.swift ShareLink / Save button guard
            let controlViews = try String(contentsOfFile: "iOS/CXOFilmPack/UI/ControlViews.swift", encoding: .utf8)
            expect(controlViews.contains("if hasFreshExport, !m.isExporting {"),
                   "T5: ControlViews.swift must guard Share/Save buttons with `if hasFreshExport, !m.isExporting {`")
            expect(!controlViews.contains("if !m.exportedURLs.isEmpty, !m.isExporting {"),
                   "T5: ControlViews.swift still contains legacy unverified `!m.exportedURLs.isEmpty` Share/Save guard")
        }
        print("PASS [T5/5]: Verbatim ControlViews.currentExportSignature (single/selected/all/sheet) & hasFreshExport Share/Save gate verified")
        do {
            let m = ProductionEditorHarness()
            let id = UUID()
            let source = SourceImage(label: "cancel", isIndigoDNG: false)
            m.photos = [Photo(phase: .placeholder, id: id, source: source, name: "Cancel",
                              filmID: m.runtime!.films[0].id)]
            let gate = m.queue.armGate(forKeyPrefix: "import-\(id)")
            m.selectPhoto(id)
            await gate.waitUntilEntered()
            let original = m.activeDecodeProgress
            m.cancelCurrentDecode()
            expect(original?.isCancelled == true && !m.isRendering, "first decode did not cancel")
            if case .cancelled = m.photos[0].phase {} else { fatalError("missing cancelled state") }
            m.retryCurrentDecode()
            gate.release()
            let resumed = await waitUntil { m.photos[0].ready && !m.decoding && !m.isRendering }
            expect(resumed, "cancelled decode did not resume on retry")
        }
        print("PASS: first decode cancellation and immediate retry")
        do {
            let m = ProductionEditorHarness()
            let id = UUID()
            let source = SourceImage(label: "first-preview", isIndigoDNG: false)
            var photo = Photo(phase: .ready, traceID: OSSignpostID(log: rawLog), id: id,
                              source: source, name: "First", filmID: m.runtime!.films[0].id)
            photo.thumb = try source.makeBuffer(maxEdge: 360, runtime: m.runtime!, pipeline: .original, indigoMode: .linear)
            m.photos = [photo]
            let gate = m.queue.armGate(forKeyPrefix: "preview-original")
            m.selectPhoto(id)
            await gate.waitUntilEntered()
            m.stopFirstPreview()
            gate.release()
            try await Task.sleep(nanoseconds: 50_000_000)
            expect(!m.isRendering && m.previewBuffer == nil && m.photos[0].ready,
                   "cancelled preview published stale data or discarded decoded source")
            m.retryCurrentDecode()
            let ready = await waitUntil { m.result != nil && !m.isRendering && m.photos[0].traceID == nil }
            expect(ready, "first preview retry did not publish")
        }
        print("PASS: first preview cancellation, stale completion and retry")
        print("ALL INDIGO EDITOR TIMING TESTS PASSED")
    }
}
