import Foundation

struct PersistedPhoto: Codable, Equatable {
    var id: UUID
    var filename: String
    var name: String
    var filmID: String
    var look: Look
    var sheetVertical: Bool
    var sheetCrop: SheetCrop
}

struct UnsupportedManifestVersionError: LocalizedError, Equatable {
    let version: Int

    var errorDescription: String? {
        "不支持的图库清单版本（v\(version)），请更新应用后再打开"
    }
}

struct PersistedSession: Codable, Equatable {
    static let currentVersion = 1

    var version: Int = currentVersion
    var revision: UInt64? = nil
    var currentID: UUID? = nil
    var exportOptions: ExportOptions = ExportOptions()
    var photos: [PersistedPhoto] = []

    enum CodingKeys: String, CodingKey {
        case version, revision, currentID, exportOptions, photos
    }

    init(
        version: Int = currentVersion,
        revision: UInt64? = nil,
        currentID: UUID? = nil,
        exportOptions: ExportOptions = ExportOptions(),
        photos: [PersistedPhoto] = []
    ) {
        self.version = version
        self.revision = revision
        self.currentID = currentID
        self.exportOptions = exportOptions
        self.photos = photos
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        guard decodedVersion == Self.currentVersion else {
            throw UnsupportedManifestVersionError(version: decodedVersion)
        }
        self.version = decodedVersion
        self.revision = try container.decodeIfPresent(UInt64.self, forKey: .revision)
        self.currentID = try container.decodeIfPresent(UUID.self, forKey: .currentID)
        self.exportOptions = try container.decodeIfPresent(ExportOptions.self, forKey: .exportOptions) ?? ExportOptions()
        self.photos = try container.decode([PersistedPhoto].self, forKey: .photos)
    }
}

/// Pure, deterministic state machine coordinating startup restore, fail-closed persistence gating,
/// manifest failure / recovery protection, retention of temporarily unreadable photos, and
/// clear-vs-import epoch isolation.
///
/// Safety invariants:
/// 1. Starts `.uninitialized` (fail-closed): automatic saves are rejected until startup confirms
///    either a valid manifest, a genuinely empty fresh library, or an explicit user reset/rebuild.
/// 2. Automatic orphan pruning is ONLY authorized when a trusted primary manifest loaded cleanly.
struct SessionLifecycleState {
    enum Phase: Equatable {
        case uninitialized
        case restoring
        case ready
        case manifestLoadFailed
    }

    private(set) var phase: Phase = .uninitialized
    private(set) var pendingSaveAfterRestore = false
    private(set) var manifestLoadError: String? = nil
    private(set) var recoverableMediaFilenames: [String] = []
    private(set) var libraryEpoch: UInt64 = 0
    private(set) var restoringManifestFilenames: Set<String> = []
    private(set) var retainedUnreadablePhotos: [PersistedPhoto] = []

    var isRestoring: Bool { phase == .restoring }
    var isReady: Bool { phase == .ready }
    var isManifestLoadFailed: Bool { phase == .manifestLoadFailed }
    var canImportNewPhotos: Bool { phase == .ready }

    /// Marks the start of asynchronous startup manifest loading & photo restore.
    /// Must be called synchronously before awaiting disk I/O so an immediate background
    /// save cannot overwrite `session.json`.
    mutating func beginAsyncRestore() {
        phase = .restoring
        pendingSaveAfterRestore = false
        manifestLoadError = nil
        recoverableMediaFilenames = []
        restoringManifestFilenames = []
    }

    mutating func setRestoringManifestPhotos(_ persistedPhotos: [PersistedPhoto]) {
        phase = .restoring
        manifestLoadError = nil
        recoverableMediaFilenames = []
        restoringManifestFilenames = Set(persistedPhotos.map(\.filename))
    }

    mutating func beginRestore(persistedPhotos: [PersistedPhoto]) {
        beginAsyncRestore()
        setRestoringManifestPhotos(persistedPhotos)
    }

    /// Marks a fresh library as ready (used when `.missingEmpty` is confirmed on first launch).
    mutating func finishFreshEmptyStartup() -> Bool {
        phase = .ready
        manifestLoadError = nil
        recoverableMediaFilenames = []
        restoringManifestFilenames = []
        let shouldSave = pendingSaveAfterRestore
        pendingSaveAfterRestore = false
        return shouldSave
    }

    /// Records a manifest read/decode/version failure and blocks automatic overwrites, imports,
    /// and orphan pruning until the user successfully retries loading or explicitly clears.
    mutating func recordManifestLoadFailure(_ reason: String) {
        phase = .manifestLoadFailed
        pendingSaveAfterRestore = false
        manifestLoadError = reason
        recoverableMediaFilenames = []
        restoringManifestFilenames = []
    }

    /// Records that both primary and backup manifests are absent while media files still exist on
    /// disk. Enters recovery mode: blocks auto-overwrite, auto-prune, and new imports until the
    /// user chooses to rebuild the library index or explicitly clear.
    mutating func recordMissingManifestWithMedia(_ filenames: [String]) {
        phase = .manifestLoadFailed
        pendingSaveAfterRestore = false
        manifestLoadError = "图库记录缺失，但检测到本地保留了 \(filenames.count) 个照片文件"
        recoverableMediaFilenames = filenames
        restoringManifestFilenames = []
    }

    mutating func finishRestore(
        retainedUnreadable: [PersistedPhoto],
        hadMissingEntries: Bool,
        allowOrphanPrune: Bool
    ) -> (shouldSave: Bool, shouldPruneOrphans: Bool, keepManifestFilenames: Set<String>) {
        phase = .ready
        manifestLoadError = nil
        recoverableMediaFilenames = []
        if !retainedUnreadable.isEmpty {
            let existingIDs = Set(retainedUnreadablePhotos.map(\.id))
            for entry in retainedUnreadable where !existingIDs.contains(entry.id) {
                retainedUnreadablePhotos.append(entry)
            }
        }
        let keep = restoringManifestFilenames.union(retainedUnreadablePhotos.map(\.filename))
        restoringManifestFilenames = []
        let shouldSave = pendingSaveAfterRestore || hadMissingEntries
        pendingSaveAfterRestore = false
        return (shouldSave, allowOrphanPrune, keep)
    }

    /// Updates retained unreadable entries after a user-initiated retry pass.
    mutating func finishRetryUnreadable(
        stillUnreadable: [PersistedPhoto],
        recoveredCount: Int,
        hadMissingEntries: Bool
    ) -> (shouldSave: Bool, keepManifestFilenames: Set<String>) {
        retainedUnreadablePhotos = stillUnreadable
        let keep = Set(retainedUnreadablePhotos.map(\.filename))
        let shouldSave = recoveredCount > 0 || hadMissingEntries
        return (shouldSave, keep)
    }

    /// Returns `true` ONLY when the session is `.ready`.
    /// - In `.uninitialized` or `.manifestLoadFailed`: always returns `false` (fail-closed).
    /// - In `.restoring`: returns `false`, and ONLY records `pendingSaveAfterRestore` for real
    ///   user mutations (`isUserMutation == true`), so lifecycle/background flushes during startup
    ///   never mark the session dirty or overwrite restored settings.
    mutating func consumeSavePermission(isUserMutation: Bool = true) -> Bool {
        switch phase {
        case .ready:
            return true
        case .restoring:
            if isUserMutation {
                pendingSaveAfterRestore = true
            }
            return false
        case .uninitialized, .manifestLoadFailed:
            return false
        }
    }

    /// Captures the exact set of known media files to remove when clearing the library and bumps
    /// the library epoch to invalidate any in-flight restore/import from before the clear.
    mutating func beginClearAll(
        currentPhotoFilenames: [String]
    ) -> (epoch: UInt64, filenamesToDelete: Set<String>, sweepUnindexedMedia: Bool) {
        let wasManifestFailed = (phase == .manifestLoadFailed)
        libraryEpoch &+= 1
        phase = .ready
        pendingSaveAfterRestore = false
        manifestLoadError = nil
        let filenames = Set(currentPhotoFilenames)
            .union(retainedUnreadablePhotos.map(\.filename))
            .union(restoringManifestFilenames)
            .union(recoverableMediaFilenames)
        recoverableMediaFilenames = []
        retainedUnreadablePhotos = []
        restoringManifestFilenames = []
        let shouldSweep = wasManifestFailed || filenames.isEmpty
        return (libraryEpoch, filenames, shouldSweep)
    }

    /// Combines currently loaded photos with any entries whose files existed on disk but failed
    /// transiently during startup restore, preventing subsequent saves from dropping them.
    func mergedPersistedPhotos(active: [PersistedPhoto]) -> [PersistedPhoto] {
        guard !retainedUnreadablePhotos.isEmpty else { return active }
        let activeIDs = Set(active.map(\.id))
        var merged = active
        for entry in retainedUnreadablePhotos where !activeIDs.contains(entry.id) {
            merged.append(entry)
        }
        return merged
    }
}

/// Persists imported media files and editing state across app launches under
/// `Application Support/CXOFilmPack/Library` (excluded from iCloud backup).
///
/// All manifest writes, staged-file promotions, deletions, and orphan cleanups are serialized on
/// `ioQueue` with monotonic revision checks so asynchronous saves cannot overwrite newer state
/// out of order, and in-flight imports are isolated in `Staging/` + `protectedMediaFilenames`.
final class PhotoLibraryStore: @unchecked Sendable {
    enum MediaFileStatus: Equatable {
        case available(URL)
        case missing
        case temporarilyUnreadable
    }

    enum ManifestLoadResult: Equatable {
        case missingEmpty
        case missingWithExistingMedia([String])
        case loadedPrimary(PersistedSession, pendingMediaFilenames: [String])
        case loadedFromBackup(PersistedSession, unindexedMediaFilenames: [String])
        case failed(String)
    }

    enum PersistenceEvent: Equatable, Sendable {
        case saved(revision: UInt64)
        case savedBackupFailed(revision: UInt64, message: String)
        case failed(revision: UInt64, message: String)
    }

    static let shared = PhotoLibraryStore()

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "dev.cxo.filmpack.photo-library-store", qos: .userInitiated)
    private let stateLock = NSLock()

    // Protected by `stateLock`
    private var nextRevisionCounter: UInt64 = 0
    private var latestRequestedRevision: UInt64 = 0
    private var activeStagingFilenames: Set<String> = []
    private var directoriesEnsured = false
    private var lastSaveErrorMessage: String? = nil
    private var lastBackupErrorMessage: String? = nil
    private var pendingFailedSnapshot: (session: PersistedSession, revision: UInt64)? = nil
    private var pendingBackupSyncSnapshot: (session: PersistedSession, revision: UInt64)? = nil
    private var saveEventHandler: (@Sendable (PersistenceEvent) -> Void)? = nil
    private var writeFileOverride: (@Sendable (Data, URL) throws -> Void)? = nil
    private var listDirectoryOverride: (@Sendable (URL) throws -> [String])? = nil

    // Accessed exclusively on `ioQueue`
    private var lastWrittenRevision: UInt64 = 0
    private var lastWrittenFilenames: Set<String> = []
    private var protectedMediaFilenames: Set<String> = []

    let rootURL: URL
    let mediaURL: URL
    let stagingURL: URL
    let pendingURL: URL
    let manifestURL: URL
    let backupManifestURL: URL

    convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(rootURL: base.appendingPathComponent("CXOFilmPack/Library", isDirectory: true))
    }

    init(rootURL: URL) {
        self.rootURL = rootURL
        self.mediaURL = rootURL.appendingPathComponent("Media", isDirectory: true)
        self.stagingURL = rootURL.appendingPathComponent("Staging", isDirectory: true)
        self.pendingURL = rootURL.appendingPathComponent("Pending", isDirectory: true)
        self.manifestURL = rootURL.appendingPathComponent("session.json")
        self.backupManifestURL = rootURL.appendingPathComponent("session.backup.json")
        ensureDirectoriesIfNeeded()
    }

    func setSaveEventHandler(_ handler: (@Sendable (PersistenceEvent) -> Void)?) {
        stateLock.lock()
        saveEventHandler = handler
        stateLock.unlock()
    }

    /// Test hook for injecting write failures (e.g. ENOSPC or backup-only write failure).
    func setWriteFileOverride(_ override: (@Sendable (Data, URL) throws -> Void)?) {
        stateLock.lock()
        writeFileOverride = override
        stateLock.unlock()
    }

    /// Test hook for injecting directory enumeration failures (e.g. EACCES / EIO).
    func setListDirectoryOverride(_ override: (@Sendable (URL) throws -> [String])?) {
        stateLock.lock()
        listDirectoryOverride = override
        stateLock.unlock()
    }

    var lastSaveError: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastSaveErrorMessage
    }

    var lastBackupError: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastBackupErrorMessage
    }

    var hasPendingFailedSave: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingFailedSnapshot != nil || pendingBackupSyncSnapshot != nil
    }

    private func ensureDirectoriesIfNeeded() {
        stateLock.lock()
        let alreadyReady = directoriesEnsured
        stateLock.unlock()
        if alreadyReady && fm.fileExists(atPath: mediaURL.path) && fm.fileExists(atPath: stagingURL.path) && fm.fileExists(atPath: pendingURL.path) {
            return
        }
        do {
            try fm.createDirectory(at: mediaURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: pendingURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = rootURL
            try? dir.setResourceValues(values)
            stateLock.lock()
            directoriesEnsured = true
            stateLock.unlock()
        } catch {
            // Directory creation will be retried on write if needed.
        }
    }

    private func sanitizedFilename(id: UUID, pathExtension: String) -> String {
        let cleaned = pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return cleaned.isEmpty ? id.uuidString : "\(id.uuidString).\(cleaned)"
    }

    private func isValidFilename(_ filename: String) -> Bool {
        !filename.isEmpty && !filename.contains("/") && filename != "." && filename != ".."
    }

    /// Lists regular filenames inside a directory (sorted deterministically), explicitly
    /// distinguishing a missing/empty directory from a permission or I/O read failure.
    private func listRegularFilenamesLocked(in directoryURL: URL) -> Result<[String], Error> {
        stateLock.lock()
        let override = listDirectoryOverride
        stateLock.unlock()
        if let override {
            do {
                let rawNames = try override(directoryURL)
                return .success(rawNames.filter { isValidFilename($0) }.sorted())
            } catch let error as NSError {
                if isNoSuchFileError(error) { return .success([]) }
                return .failure(error)
            }
        }
        do {
            let items = try fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            var names: [String] = []
            for item in items {
                let name = item.lastPathComponent
                guard isValidFilename(name) else { continue }
                if let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir {
                    continue
                }
                names.append(name)
            }
            return .success(names.sorted())
        } catch let error as NSError {
            if isNoSuchFileError(error) {
                return .success([])
            }
            return .failure(error)
        }
    }

    private func listMediaFilenamesLocked() -> Result<[String], Error> {
        listRegularFilenamesLocked(in: mediaURL)
    }

    private func listPendingFilenamesLocked() -> Result<[String], Error> {
        listRegularFilenamesLocked(in: pendingURL)
    }

    private func createPendingMarkerLocked(filename: String) throws {
        guard isValidFilename(filename) else { return }
        try fm.createDirectory(at: pendingURL, withIntermediateDirectories: true)
        let markerURL = pendingURL.appendingPathComponent(filename)
        if !fm.fileExists(atPath: markerURL.path) {
            try Data().write(to: markerURL, options: .atomic)
        }
    }

    private func removePendingMarkerLocked(filename: String) {
        guard isValidFilename(filename) else { return }
        let markerURL = pendingURL.appendingPathComponent(filename)
        try? fm.removeItem(at: markerURL)
    }

    func listMediaFilenamesAsync() async -> Result<[String], Error> {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.listMediaFilenamesLocked())
            }
        }
    }

    /// Creates a unique URL inside the isolated `Staging/` directory and marks it active so
    /// background temp/staging cleanup cannot delete an in-flight import copy.
    /// Does not call `ioQueue.sync`, so it never stalls behind queued disk I/O.
    func makeStagingURL(id: UUID = UUID(), pathExtension: String) -> URL {
        ensureDirectoriesIfNeeded()
        let filename = sanitizedFilename(id: id, pathExtension: pathExtension)
        stateLock.lock()
        activeStagingFilenames.insert(filename)
        stateLock.unlock()
        return stagingURL.appendingPathComponent(filename)
    }

    func makeMediaURL(id: UUID = UUID(), pathExtension: String) -> URL {
        ensureDirectoriesIfNeeded()
        return mediaURL.appendingPathComponent(sanitizedFilename(id: id, pathExtension: pathExtension))
    }

    func fileURL(forFilename filename: String) -> URL {
        mediaURL.appendingPathComponent(filename)
    }

    /// Distinguishes genuinely missing media files (`ENOENT`) from files that exist or cannot be
    /// inspected transiently (e.g. Data Protection lock / I/O error) so restore never deletes them.
    func inspectMediaFile(filename: String) -> MediaFileStatus {
        guard isValidFilename(filename) else { return .missing }
        let url = fileURL(forFilename: filename)
        do {
            let reachable = try url.checkResourceIsReachable()
            return reachable ? .available(url) : .missing
        } catch let error as NSError {
            if isNoSuchFileError(error) { return .missing }
            return .temporarilyUnreadable
        }
    }

    private func isNoSuchFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    private func decodeManifestFile(at url: URL) -> Result<PersistedSession, Error> {
        do {
            let data = try Data(contentsOf: url)
            let session = try JSONDecoder().decode(PersistedSession.self, from: data)
            return .success(session)
        } catch {
            return .failure(error)
        }
    }

    private func loadManifestLocked() -> ManifestLoadResult {
        switch decodeManifestFile(at: manifestURL) {
        case .success(let session):
            switch listPendingFilenamesLocked() {
            case .failure(let pendingError):
                return .failed("无法检查待保存媒体记录：\(pendingError.localizedDescription)")
            case .success(let pendingNames):
                let primaryNames = Set(session.photos.map(\.filename))
                lastWrittenFilenames = primaryNames
                var pendingUnindexed: [String] = []
                for filename in pendingNames where !primaryNames.contains(filename) {
                    if inspectMediaFile(filename: filename) != .missing {
                        pendingUnindexed.append(filename)
                        protectedMediaFilenames.insert(filename)
                    }
                }
                return .loadedPrimary(session, pendingMediaFilenames: pendingUnindexed)
            }
        case .failure(let primaryError):
            // Never fall back to an older backup if the primary manifest is a newer unsupported version.
            if primaryError is UnsupportedManifestVersionError {
                return .failed(primaryError.localizedDescription)
            }
            let primaryMissing = isNoSuchFileError(primaryError as NSError)
            switch decodeManifestFile(at: backupManifestURL) {
            case .success(let backupSession):
                let mediaScan = listMediaFilenamesLocked()
                let pendingScan = listPendingFilenamesLocked()
                switch (mediaScan, pendingScan) {
                case (.failure(let scanError), _):
                    return .failed("备份清单已读取，但无法扫描本地媒体目录：\(scanError.localizedDescription)")
                case (_, .failure(let pendingError)):
                    return .failed("备份清单已读取，但无法检查待保存媒体记录：\(pendingError.localizedDescription)")
                case (.success(let mediaFiles), .success(let pendingNames)):
                    let backupNames = Set(backupSession.photos.map(\.filename))
                    var unindexedSet = Set(mediaFiles.filter { !backupNames.contains($0) })
                    for filename in pendingNames where !backupNames.contains(filename) {
                        if inspectMediaFile(filename: filename) != .missing {
                            unindexedSet.insert(filename)
                            protectedMediaFilenames.insert(filename)
                        }
                    }
                    return .loadedFromBackup(backupSession, unindexedMediaFilenames: unindexedSet.sorted())
                }
            case .failure(let backupError):
                let backupMissing = isNoSuchFileError(backupError as NSError)
                if primaryMissing && backupMissing {
                    switch listMediaFilenamesLocked() {
                    case .failure(let scanError):
                        return .failed("无法扫描本地媒体目录：\(scanError.localizedDescription)")
                    case .success(let existingMedia):
                        return existingMedia.isEmpty ? .missingEmpty : .missingWithExistingMedia(existingMedia)
                    }
                }
                let reason = primaryMissing ? backupError.localizedDescription : primaryError.localizedDescription
                return .failed(reason)
            }
        }
    }

    /// Asynchronously reads and decodes the persisted session manifest on `ioQueue`.
    /// Distinguishes genuinely empty first launch from missing-manifest-with-existing-media,
    /// trusted primary load, backup recovery (with unindexed disk media list), and hard failure.
    func loadSession() async -> ManifestLoadResult {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.loadManifestLocked())
            }
        }
    }

    /// Synchronous manifest load helper (prefer `loadSession()` on the main thread).
    func loadManifest() -> ManifestLoadResult {
        ioQueue.sync {
            loadManifestLocked()
        }
    }

    /// Atomically moves an imported file from `Staging/` into `Media/` on the serial IO queue and
    /// writes a durable `Pending/` protection marker BEFORE moving so even a failed save + process
    /// restart can never lose or orphan-prune the newly imported photo.
    func promoteStagedFile(at stagedURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                let filename = stagedURL.lastPathComponent
                defer {
                    self.stateLock.lock()
                    self.activeStagingFilenames.remove(filename)
                    self.stateLock.unlock()
                }
                self.ensureDirectoriesIfNeeded()
                let destination = self.mediaURL.appendingPathComponent(filename)
                do {
                    try self.createPendingMarkerLocked(filename: filename)
                    if self.fm.fileExists(atPath: destination.path) {
                        try self.fm.removeItem(at: destination)
                    }
                    try self.fm.moveItem(at: stagedURL, to: destination)
                    self.protectedMediaFilenames.insert(filename)
                    continuation.resume(returning: destination)
                } catch {
                    self.removePendingMarkerLocked(filename: filename)
                    try? self.fm.removeItem(at: stagedURL)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Removes a failed or cancelled staged file and releases its active-staging protection.
    func enqueueDiscardStagedFile(at stagedURL: URL) {
        let filename = stagedURL.lastPathComponent
        ioQueue.async {
            try? self.fm.removeItem(at: stagedURL)
            self.stateLock.lock()
            self.activeStagingFilenames.remove(filename)
            self.stateLock.unlock()
        }
    }

    /// Removes a promoted media file that failed validation or was invalidated by a clear.
    func enqueueDiscardMedia(filename: String) {
        enqueueRemoveMedia(filename: filename)
    }

    /// Allocates a strictly increasing process-wide snapshot revision for this store.
    func allocateRevision() -> UInt64 {
        stateLock.lock()
        nextRevisionCounter &+= 1
        let rev = nextRevisionCounter
        stateLock.unlock()
        return rev
    }

    /// Serializes a session snapshot write onto `ioQueue` with monotonic revision enforcement.
    /// Older revisions are dropped if a newer snapshot has already been requested or written.
    func enqueueSave(_ session: PersistedSession, revision: UInt64) {
        stateLock.lock()
        guard revision > latestRequestedRevision else {
            stateLock.unlock()
            return
        }
        latestRequestedRevision = revision
        stateLock.unlock()

        ioQueue.async {
            self.writeSessionLocked(session, revision: revision)
        }
    }

    /// Re-enqueues the most recent failed primary write or failed backup sync if it has not been
    /// superseded by a newer revision.
    @discardableResult
    func enqueueRetryFailedSave() -> Bool {
        stateLock.lock()
        let latest = latestRequestedRevision
        if let pending = pendingFailedSnapshot, pending.revision >= latest {
            stateLock.unlock()
            ioQueue.async {
                self.writeSessionLocked(pending.session, revision: pending.revision)
            }
            return true
        }
        if let pendingBackup = pendingBackupSyncSnapshot, pendingBackup.revision >= latest {
            stateLock.unlock()
            ioQueue.async {
                self.syncBackupLocked(pendingBackup.session, revision: pendingBackup.revision)
            }
            return true
        }
        stateLock.unlock()
        return false
    }

    private func writeData(_ data: Data, to url: URL) throws {
        stateLock.lock()
        let override = writeFileOverride
        stateLock.unlock()
        if let override {
            try override(data, url)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    private func encodeSession(_ session: PersistedSession, revision: UInt64) throws -> Data {
        var stamped = session
        stamped.revision = revision
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        return try encoder.encode(stamped)
    }

    private func syncBackupLocked(_ session: PersistedSession, revision: UInt64) {
        stateLock.lock()
        let latest = latestRequestedRevision
        stateLock.unlock()
        guard revision >= latest else { return }

        ensureDirectoriesIfNeeded()
        do {
            let data = try encodeSession(session, revision: revision)
            try writeData(data, to: backupManifestURL)
            stateLock.lock()
            lastBackupErrorMessage = nil
            pendingBackupSyncSnapshot = nil
            let handler = saveEventHandler
            stateLock.unlock()
            handler?(.saved(revision: revision))
        } catch {
            let reason = error.localizedDescription
            stateLock.lock()
            if revision >= latestRequestedRevision {
                lastBackupErrorMessage = reason
                pendingBackupSyncSnapshot = (session, revision)
            }
            let handler = saveEventHandler
            stateLock.unlock()
            handler?(.savedBackupFailed(revision: revision, message: reason))
        }
    }

    @discardableResult
    private func writeSessionLocked(_ session: PersistedSession, revision: UInt64) -> Bool {
        stateLock.lock()
        let latest = latestRequestedRevision
        stateLock.unlock()

        guard revision >= latest, revision > lastWrittenRevision else { return true }
        ensureDirectoriesIfNeeded()
        do {
            let data = try encodeSession(session, revision: revision)
            try writeData(data, to: manifestURL)
            lastWrittenRevision = revision
            let persistedNames = Set(session.photos.map(\.filename))
            lastWrittenFilenames = persistedNames
            protectedMediaFilenames.subtract(persistedNames)
            for filename in persistedNames {
                removePendingMarkerLocked(filename: filename)
            }

            var backupFailure: String? = nil
            do {
                try writeData(data, to: backupManifestURL)
            } catch {
                backupFailure = error.localizedDescription
            }

            stateLock.lock()
            lastSaveErrorMessage = nil
            pendingFailedSnapshot = nil
            if let backupFailure {
                lastBackupErrorMessage = backupFailure
                pendingBackupSyncSnapshot = (session, revision)
            } else {
                lastBackupErrorMessage = nil
                pendingBackupSyncSnapshot = nil
            }
            let handler = saveEventHandler
            stateLock.unlock()

            if let backupFailure {
                handler?(.savedBackupFailed(revision: revision, message: backupFailure))
            } else {
                handler?(.saved(revision: revision))
            }
            return true
        } catch {
            // Protect any newly imported media files from this failed snapshot across restarts.
            for photo in session.photos where isValidFilename(photo.filename) && !lastWrittenFilenames.contains(photo.filename) {
                protectedMediaFilenames.insert(photo.filename)
                if inspectMediaFile(filename: photo.filename) != .missing {
                    try? createPendingMarkerLocked(filename: photo.filename)
                }
            }
            let reason = error.localizedDescription
            stateLock.lock()
            if revision >= latestRequestedRevision {
                lastSaveErrorMessage = reason
                pendingFailedSnapshot = (session, revision)
            }
            let handler = saveEventHandler
            stateLock.unlock()
            handler?(.failed(revision: revision, message: reason))
            return false
        }
    }

    func enqueueRemoveMedia(filename: String) {
        guard isValidFilename(filename) else { return }
        ioQueue.async {
            self.protectedMediaFilenames.remove(filename)
            self.removePendingMarkerLocked(filename: filename)
            let url = self.fileURL(forFilename: filename)
            try? self.fm.removeItem(at: url)
        }
    }

    /// Clears ONLY the exact files recorded when `clearAllPhotos()` started (or pre-existing
    /// unprotected media files when explicitly clearing after a manifest load failure) and persists
    /// the cleared manifest at `revision` unless a newer save revision has already superseded it.
    func enqueueClearLibrary(
        removing filenames: Set<String>,
        saving emptySession: PersistedSession,
        revision: UInt64,
        sweepUnindexedMedia: Bool = false
    ) {
        stateLock.lock()
        if revision > latestRequestedRevision {
            latestRequestedRevision = revision
        }
        stateLock.unlock()

        ioQueue.async {
            let initialWriteOK = self.writeSessionLocked(emptySession, revision: revision)
            var targets = filenames
            if sweepUnindexedMedia {
                if case .success(let mediaNames) = self.listMediaFilenamesLocked() {
                    for name in mediaNames where !self.protectedMediaFilenames.contains(name) {
                        targets.insert(name)
                    }
                }
                if case .success(let pendingNames) = self.listPendingFilenamesLocked() {
                    for name in pendingNames where !self.protectedMediaFilenames.contains(name) {
                        targets.insert(name)
                    }
                }
            }
            for filename in targets where self.isValidFilename(filename) {
                self.protectedMediaFilenames.remove(filename)
                self.removePendingMarkerLocked(filename: filename)
                let url = self.fileURL(forFilename: filename)
                try? self.fm.removeItem(at: url)
            }
            if !initialWriteOK {
                self.writeSessionLocked(emptySession, revision: revision)
            } else {
                self.stateLock.lock()
                let needsBackupRetry = self.pendingBackupSyncSnapshot?.revision == revision
                self.stateLock.unlock()
                if needsBackupRetry {
                    self.syncBackupLocked(emptySession, revision: revision)
                }
            }
        }
    }

    /// Prunes files inside `Media/` that are neither in `filenames`, nor protected in-memory,
    /// nor marked in durable `Pending/`. Fails closed (does not prune) if `Pending/` cannot be read.
    /// Must ONLY be called after a trusted primary manifest has completed restore.
    func enqueuePruneOrphans(keeping filenames: Set<String>) {
        ioQueue.async {
            guard case .success(let pendingNames) = self.listPendingFilenamesLocked() else {
                return
            }
            let keep = filenames
                .union(self.protectedMediaFilenames)
                .union(pendingNames)
            guard let items = try? self.fm.contentsOfDirectory(at: self.mediaURL, includingPropertiesForKeys: nil) else {
                return
            }
            for item in items where !keep.contains(item.lastPathComponent) {
                try? self.fm.removeItem(at: item)
            }
        }
    }

    private func computeStorageBytesLocked() -> Int64 {
        guard let items = try? fm.contentsOfDirectory(at: mediaURL, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for item in items {
            if let size = (try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Asynchronously computes total bytes under `Media/` on `ioQueue` without blocking the main thread.
    func storageBytesAsync() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.computeStorageBytesLocked())
            }
        }
    }

    /// Synchronous storage size helper (prefer `storageBytesAsync()` on the main thread).
    func storageBytes() -> Int64 {
        ioQueue.sync {
            computeStorageBytesLocked()
        }
    }

    /// Removes leftover decoded RAW caches, exported temporary files, and abandoned staging files
    /// from prior runs without touching any active staging imports.
    func enqueueCleanupStaleTempFiles() {
        ioQueue.async {
            let tmp = self.fm.temporaryDirectory
            if let items = try? self.fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for item in items {
                    let name = item.lastPathComponent
                    if name.hasPrefix("cxo-raw-") && name.hasSuffix(".rgb16") {
                        try? self.fm.removeItem(at: item)
                    } else if name.hasPrefix("cxo-export-") {
                        try? self.fm.removeItem(at: item)
                    }
                }
            }

            self.stateLock.lock()
            let activeStaging = self.activeStagingFilenames
            self.stateLock.unlock()
            if let staged = try? self.fm.contentsOfDirectory(at: self.stagingURL, includingPropertiesForKeys: nil) {
                for item in staged where !activeStaging.contains(item.lastPathComponent) {
                    try? self.fm.removeItem(at: item)
                }
            }

            // Remove stale `Pending/` markers only when their media file is confirmed missing (`ENOENT`).
            if case .success(let pendingNames) = self.listPendingFilenamesLocked() {
                for name in pendingNames where !self.protectedMediaFilenames.contains(name) {
                    if self.inspectMediaFile(filename: name) == .missing {
                        self.removePendingMarkerLocked(filename: name)
                    }
                }
            }
        }
    }

    /// Waits for all queued IO operations to finish (used by tests and deterministic verification).
    func flush() {
        ioQueue.sync {}
    }
}
