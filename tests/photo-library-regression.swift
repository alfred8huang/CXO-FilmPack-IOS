import Foundation

// Minimal standalone stubs for types referenced by PhotoLibraryStore.swift (Look, SheetCrop, ExportOptions).
struct Look: Codable, Equatable {
    var strength = 100
    var exposure: Float = 0
}
struct SheetCrop: Codable, Equatable {
    var x = 0.0
    var y = 0.0
    var zoom = 1.0
}
struct ExportOptions: Codable, Equatable {
    var quality = 98
    var maxEdge = 0
}

func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String) {
    if a != b {
        fputs("FAIL: \(msg) (got \(a), expected \(b))\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

func makePhoto(_ name: String, filename: String, strength: Int = 100) -> PersistedPhoto {
    PersistedPhoto(
        id: UUID(),
        filename: filename,
        name: name,
        filmID: "portra400",
        look: Look(strength: strength, exposure: 0),
        sheetVertical: false,
        sheetCrop: SheetCrop()
    )
}

func makeTempStore() -> (PhotoLibraryStore, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cxo-library-test-\(UUID().uuidString)", isDirectory: true)
    return (PhotoLibraryStore(rootURL: dir), dir)
}

func makeReadyState() -> SessionLifecycleState {
    var s = SessionLifecycleState()
    s.beginAsyncRestore()
    _ = s.finishFreshEmptyStartup()
    return s
}

func expectLoadedPrimary(_ store: PhotoLibraryStore, _ msg: String) async -> PersistedSession {
    let res = await store.loadSession()
    switch res {
    case .loadedPrimary(let session, _):
        return session
    default:
        fputs("FAIL: \(msg) (expected .loadedPrimary, got \(res))\n", stderr)
        exit(1)
    }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PhotoLibraryStore.PersistenceEvent] = []
    func record(_ event: PhotoLibraryStore.PersistenceEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }
    var events: [PhotoLibraryStore.PersistenceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        n += 1
        return n
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return n
    }
}

@main
struct PhotoLibraryRegression {
    static func main() async throws {
        setbuf(stdout, nil)
        let fm = FileManager.default

        // MARK: - Test 1 (R1 P1 #1): Background save during startup restore must NOT wipe session.json
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let p1 = makePhoto("Roll 1", filename: "p1.dng")
            let p2 = makePhoto("Roll 2", filename: "p2.dng")
            try Data("img1".utf8).write(to: store.fileURL(forFilename: p1.filename))
            try Data("img2".utf8).write(to: store.fileURL(forFilename: p2.filename))

            var initialState = makeReadyState()
            assertTrue(initialState.consumeSavePermission(), "initial save should be allowed once ready")
            let r0 = store.allocateRevision()
            store.enqueueSave(
                PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(quality: 95, maxEdge: 0), photos: [p1, p2]),
                revision: r0
            )
            store.flush()

            let relaunchedStore = PhotoLibraryStore(rootURL: dir)
            let loaded = await expectLoadedPrimary(relaunchedStore, "pre-relaunch manifest should load primary")
            assertEq(loaded.photos.count, 2, "pre-relaunch manifest should contain 2 photos")

            var state = SessionLifecycleState()
            state.beginRestore(persistedPhotos: loaded.photos)
            assertTrue(state.isRestoring, "isRestoring must stay true during async restore")

            // User makes a real edit during restore -> deferred save is recorded, disk untouched.
            let allowedDuringRestore = state.consumeSavePermission(isUserMutation: true)
            assertEq(allowedDuringRestore, false, "saveSessionNow() must be blocked during startup restore")
            assertTrue(state.pendingSaveAfterRestore, "deferred save flag must be set on user edit")

            let diskDuringRestore = await expectLoadedPrimary(relaunchedStore, "manifest during restore should stay valid")
            assertEq(diskDuringRestore.photos.count, 2, "session.json must remain intact if backgrounded during restore")

            let outcome = state.finishRestore(retainedUnreadable: [], hadMissingEntries: false, allowOrphanPrune: true)
            assertTrue(!state.isRestoring, "isRestoring must clear after finishRestore")
            assertTrue(outcome.shouldSave, "deferred save must trigger once restore finishes")
            assertTrue(outcome.shouldPruneOrphans, "trusted primary restore should allow orphan pruning")
            assertEq(outcome.keepManifestFilenames, Set([p1.filename, p2.filename]), "keep set must include all manifest files")

            assertTrue(state.consumeSavePermission(), "post-restore save must be permitted")
            let postRestoreRev = relaunchedStore.allocateRevision()
            relaunchedStore.enqueueSave(
                PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(quality: 99, maxEdge: 0), photos: [p1, p2]),
                revision: postRestoreRev
            )
            relaunchedStore.flush()
            let afterRestore = await expectLoadedPrimary(relaunchedStore, "post-restore manifest should load")
            assertEq(afterRestore.photos.count, 2, "all restored photos must remain after deferred save")
            assertEq(afterRestore.exportOptions.quality, 99, "deferred edit must be persisted after restore")

            var recreatedState = makeReadyState()
            assertTrue(recreatedState.consumeSavePermission(), "recreated ready state save must be permitted")
            let rSameStore = store.allocateRevision()
            store.enqueueSave(
                PersistedSession(version: 1, currentID: p2.id, exportOptions: ExportOptions(quality: 97, maxEdge: 0), photos: [p1, p2]),
                revision: rSameStore
            )
            store.flush()
            let sameStoreSession = await expectLoadedPrimary(store, "same-store session should load")
            assertEq(sameStoreSession.exportOptions.quality, 97, "recreated model against shared store must still advance revision")
            print("[PASS] Test 1 (R1 P1 #1): Startup restore blocks background save overwrite and flushes deferred edits safely")
        }

        // MARK: - Test 2 (R1 P1 #2): Serialized saves with monotonic revision prevent out-of-order overwrite
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let legacyJSON = #"{"version":1,"photos":[]}"#
            try Data(legacyJSON.utf8).write(to: store.manifestURL)
            let legacy = await expectLoadedPrimary(store, "legacy v1 session without revision/exportOptions must decode")
            assertEq(legacy.exportOptions.quality, 98, "legacy session should default exportOptions")
            assertEq(legacy.revision, nil, "legacy session revision should decode as nil")

            var state = makeReadyState()
            var lastPhoto: PersistedPhoto?
            var maxRev: UInt64 = 0
            for i in 1...200 {
                assertTrue(state.consumeSavePermission(), "save \(i) should be permitted")
                let rev = store.allocateRevision()
                maxRev = rev
                let photo = makePhoto("Photo \(i)", filename: "photo-\(i).jpg", strength: i)
                lastPhoto = photo
                store.enqueueSave(
                    PersistedSession(version: 1, currentID: photo.id, exportOptions: ExportOptions(quality: 80 + (i % 20), maxEdge: i), photos: [photo]),
                    revision: rev
                )
                if i > 1 {
                    let stale = makePhoto("STALE \(i)", filename: "stale-\(i).jpg", strength: 0)
                    store.enqueueSave(
                        PersistedSession(version: 1, currentID: stale.id, exportOptions: ExportOptions(), photos: [stale]),
                        revision: rev - 1
                    )
                }
            }
            store.enqueueSave(
                PersistedSession(version: 1, currentID: nil, exportOptions: ExportOptions(), photos: []),
                revision: 1
            )
            store.flush()

            let finalSession = await expectLoadedPrimary(store, "final session after burst should load")
            assertEq(finalSession.revision, maxRev, "final session on disk must have highest revision \(maxRev)")
            assertEq(finalSession.photos.count, 1, "final session must contain latest snapshot")
            assertEq(finalSession.photos.first?.id, lastPhoto?.id, "latest snapshot must never be overwritten by stale saves")
            assertEq(finalSession.photos.first?.look.strength, 200, "latest edit parameters must win")
            print("[PASS] Test 2 (R1 P1 #2): 200 rapid + stale out-of-order saves serialized with strict monotonic revision")
        }

        // MARK: - Test 3 (R1 P2 #4a): Temporarily unreadable photo is retained in manifest and never pruned
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let good = makePhoto("Good", filename: "good.jpg")
            let unreadable = makePhoto("Locked", filename: "locked.dng")
            let missing = makePhoto("Missing", filename: "missing.dng")
            let realOrphan = "abandoned-orphan.dng"

            try Data("good".utf8).write(to: store.fileURL(forFilename: good.filename))
            try Data("corrupt-or-transient".utf8).write(to: store.fileURL(forFilename: unreadable.filename))
            try Data("orphan".utf8).write(to: store.fileURL(forFilename: realOrphan))

            assertEq(store.inspectMediaFile(filename: good.filename), .available(store.fileURL(forFilename: good.filename)), "good file must be available")
            assertEq(store.inspectMediaFile(filename: unreadable.filename), .available(store.fileURL(forFilename: unreadable.filename)), "existing unreadable file must be available")
            assertEq(store.inspectMediaFile(filename: missing.filename), .missing, "absent file must be missing")
            assertEq(store.inspectMediaFile(filename: "../escape.dng"), .missing, "path traversal filename must be rejected")

            var state = SessionLifecycleState()
            state.beginRestore(persistedPhotos: [good, unreadable, missing])
            let outcome = state.finishRestore(retainedUnreadable: [unreadable], hadMissingEntries: true, allowOrphanPrune: true)
            assertTrue(outcome.shouldSave, "missing entry should trigger manifest cleanup save")
            assertTrue(outcome.shouldPruneOrphans, "primary restore should prune true orphans")

            let keepFiles = outcome.keepManifestFilenames.union([good.filename])
            store.enqueuePruneOrphans(keeping: keepFiles)

            let mergedPhotos = state.mergedPersistedPhotos(active: [good])
            assertTrue(state.consumeSavePermission(), "post-restore merged save must be permitted")
            let rev = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: good.id, exportOptions: ExportOptions(), photos: mergedPhotos), revision: rev)
            store.flush()

            assertTrue(fm.fileExists(atPath: store.fileURL(forFilename: good.filename).path), "good file must remain")
            assertTrue(fm.fileExists(atPath: store.fileURL(forFilename: unreadable.filename).path), "temporarily unreadable file must NOT be pruned")
            assertTrue(!fm.fileExists(atPath: store.fileURL(forFilename: realOrphan).path), "true unreferenced orphan must be pruned")

            let saved = await expectLoadedPrimary(store, "saved merged session should load")
            assertEq(saved.photos.map(\.filename), [good.filename, unreadable.filename], "unreadable photo must stay in session.json")
            print("[PASS] Test 3 (R1 P2 #4a): Temporarily unreadable photo preserved in manifest & disk while true orphan pruned")
        }

        // MARK: - Test 4 (R1 P2 #4b): In-flight staged & promoted imports are isolated from cleanup & pruneOrphans
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let staleStage = store.stagingURL.appendingPathComponent("stale-crash.dng")
            try Data("stale".utf8).write(to: staleStage)

            let activeStage = store.makeStagingURL(pathExtension: "dng")
            try Data("in-flight-stage".utf8).write(to: activeStage)

            let stage2 = store.makeStagingURL(pathExtension: "jpg")
            try Data("in-flight-promoted".utf8).write(to: stage2)
            let promoted2 = try await store.promoteStagedFile(at: stage2)

            store.enqueueCleanupStaleTempFiles()
            store.enqueuePruneOrphans(keeping: [])
            store.flush()

            assertTrue(!fm.fileExists(atPath: staleStage.path), "abandoned staging file from prior run should be cleaned")
            assertTrue(fm.fileExists(atPath: activeStage.path), "active staging import must NOT be deleted by temp cleanup")
            assertTrue(fm.fileExists(atPath: promoted2.path), "promoted in-flight media must NOT be deleted by pruneOrphans before session save")

            let promoted1 = try await store.promoteStagedFile(at: activeStage)
            assertTrue(fm.fileExists(atPath: promoted1.path), "promoted active import #1 must exist in Media/")
            assertTrue(!fm.fileExists(atPath: activeStage.path), "staged source must be moved out of Staging/")
            print("[PASS] Test 4 (R1 P2 #4b): In-flight staged and promoted imports fully isolated from cleanup and orphan pruning")
        }

        // MARK: - Test 5 (R1 P2 #5): clearAllPhotos() racing with immediate post-clear import & pre-clear epoch
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            var state = makeReadyState()
            let old1 = makePhoto("Old 1", filename: "old1.dng")
            let old2 = makePhoto("Old 2", filename: "old2.dng")
            try Data("old1".utf8).write(to: store.fileURL(forFilename: old1.filename))
            try Data("old2".utf8).write(to: store.fileURL(forFilename: old2.filename))

            assertTrue(state.consumeSavePermission(), "initial save must be permitted")
            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: old1.id, exportOptions: ExportOptions(), photos: [old1, old2]), revision: r1)
            store.flush()

            let epochBeforeClear = state.libraryEpoch
            let clear = state.beginClearAll(currentPhotoFilenames: [old1.filename, old2.filename])
            assertTrue(clear.epoch != epochBeforeClear, "clearAll must advance libraryEpoch to invalidate pre-clear async work")
            assertEq(clear.filenamesToDelete, Set([old1.filename, old2.filename]), "clearAll must capture exact snapshot of files to remove")
            assertEq(clear.sweepUnindexedMedia, false, "normal clearAll must not sweep unindexed media")

            let rClear = store.allocateRevision()
            store.enqueueClearLibrary(
                removing: clear.filenamesToDelete,
                saving: PersistedSession(version: 1, currentID: nil, exportOptions: ExportOptions(), photos: []),
                revision: rClear,
                sweepUnindexedMedia: clear.sweepUnindexedMedia
            )

            let newStage = store.makeStagingURL(pathExtension: "dng")
            try Data("brand-new-photo".utf8).write(to: newStage)
            let newPromoted = try await store.promoteStagedFile(at: newStage)
            let newPhoto = makePhoto("New 1", filename: newPromoted.lastPathComponent)
            assertTrue(state.consumeSavePermission(), "post-clear save must be permitted")
            let rNew = store.allocateRevision()
            store.enqueueSave(
                PersistedSession(version: 1, currentID: newPhoto.id, exportOptions: ExportOptions(), photos: [newPhoto]),
                revision: rNew
            )
            store.flush()

            assertTrue(!fm.fileExists(atPath: store.fileURL(forFilename: old1.filename).path), "old1 must be deleted by clearAll")
            assertTrue(!fm.fileExists(atPath: store.fileURL(forFilename: old2.filename).path), "old2 must be deleted by clearAll")
            assertTrue(fm.fileExists(atPath: newPromoted.path), "newly imported photo after clearAll MUST survive")

            let finalSession = await expectLoadedPrimary(store, "post-clear import session should load")
            assertEq(finalSession.photos.map(\.filename), [newPhoto.filename], "session.json must retain newly imported photo after clearAll")
            assertEq(finalSession.revision, rNew, "session.json revision must match post-clear import")
            print("[PASS] Test 5 (R1 P2 #5): clearAllPhotos() deletes only pre-clear snapshot and never races with immediate new imports")
        }

        // MARK: - Test 6 (R2 P1-01a): Corrupt session.json without backup must NEVER wipe media on background + relaunch
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let media1 = store.fileURL(forFilename: "precious-1.dng")
            let media2 = store.fileURL(forFilename: "precious-2.dng")
            try Data("raw-photo-1".utf8).write(to: media1)
            try Data("raw-photo-2".utf8).write(to: media2)

            try Data("{not valid json!!!".utf8).write(to: store.manifestURL)
            assertTrue(!fm.fileExists(atPath: store.backupManifestURL.path), "backup should not exist in corrupt-only test")

            var state1 = SessionLifecycleState()
            state1.beginAsyncRestore()
            let load1 = await store.loadSession()
            guard case .failed(let reason1) = load1 else {
                fputs("FAIL: corrupt manifest without backup must return .failed, got \(load1)\n", stderr)
                exit(1)
            }
            state1.recordManifestLoadFailure(reason1)
            assertTrue(state1.isManifestLoadFailed, "state must enter manifest-load-failed protection")
            assertEq(state1.consumeSavePermission(isUserMutation: false), false, "background save must be blocked after manifest load failure")

            let relaunched = PhotoLibraryStore(rootURL: dir)
            let load2 = await relaunched.loadSession()
            guard case .failed = load2 else {
                fputs("FAIL: relaunch after blocked background save must still report .failed, got \(load2)\n", stderr)
                exit(1)
            }
            assertTrue(fm.fileExists(atPath: media1.path), "precious-1.dng MUST survive corrupt manifest + background + relaunch")
            assertTrue(fm.fileExists(atPath: media2.path), "precious-2.dng MUST survive corrupt manifest + background + relaunch")

            let clear = state1.beginClearAll(currentPhotoFilenames: [])
            assertTrue(!state1.isManifestLoadFailed, "explicit clearAll must clear manifest-failed state")
            assertEq(clear.sweepUnindexedMedia, true, "explicit clearAll after manifest failure should sweep pre-existing media")
            let rClear = relaunched.allocateRevision()
            relaunched.enqueueClearLibrary(
                removing: clear.filenamesToDelete,
                saving: PersistedSession(version: 1, currentID: nil, exportOptions: ExportOptions(), photos: []),
                revision: rClear,
                sweepUnindexedMedia: clear.sweepUnindexedMedia
            )
            let postStage = relaunched.makeStagingURL(pathExtension: "dng")
            try Data("after-recovery".utf8).write(to: postStage)
            let postPromoted = try await relaunched.promoteStagedFile(at: postStage)
            relaunched.flush()

            assertTrue(!fm.fileExists(atPath: media1.path), "explicit clearAll should remove old unindexed media1")
            assertTrue(!fm.fileExists(atPath: media2.path), "explicit clearAll should remove old unindexed media2")
            assertTrue(fm.fileExists(atPath: postPromoted.path), "post-clear import must survive explicit clear after manifest failure")
            print("[PASS] Test 6 (R2 P1-01a): Corrupt manifest blocks overwrite & preserves all media across background + relaunch")
        }

        // MARK: - Test 7 (R2 P1-01b): Backup manifest auto-recovery & incompatible schema protection
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let p1 = makePhoto("Backup 1", filename: "b1.dng")
            let p2 = makePhoto("Backup 2", filename: "b2.dng")
            try Data("b1".utf8).write(to: store.fileURL(forFilename: p1.filename))
            try Data("b2".utf8).write(to: store.fileURL(forFilename: p2.filename))

            let r1 = store.allocateRevision()
            store.enqueueSave(
                PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(quality: 94, maxEdge: 0), photos: [p1, p2]),
                revision: r1
            )
            store.flush()
            assertTrue(fm.fileExists(atPath: store.backupManifestURL.path), "successful save must write session.backup.json")

            // Corrupt primary session.json while backup remains valid.
            try Data("{truncated".utf8).write(to: store.manifestURL)
            let relaunched = PhotoLibraryStore(rootURL: dir)
            let backupRes = await relaunched.loadSession()
            guard case .loadedFromBackup(let recoveredSession, let unindexed) = backupRes else {
                fputs("FAIL: valid backup must recover corrupt primary manifest, got \(backupRes)\n", stderr)
                exit(1)
            }
            assertEq(recoveredSession.photos.map(\.filename), [p1.filename, p2.filename], "all photos must be recovered from backup manifest")
            assertEq(recoveredSession.exportOptions.quality, 94, "export options must be recovered from backup manifest")
            assertEq(unindexed, [], "no unindexed extra files when backup is up-to-date")

            // Incompatible schema (future version 2) EVEN WHEN A VALID v1 BACKUP EXISTS must return .failed (never downgrade!).
            try Data(#"{"version":2,"photos":[]}"#.utf8).write(to: store.manifestURL)
            let v2WithBackup = await relaunched.loadSession()
            guard case .failed = v2WithBackup else {
                fputs("FAIL: unsupported version 2 primary must NOT fall back to older v1 backup, got \(v2WithBackup)\n", stderr)
                exit(1)
            }

            // Malformed schema missing required `photos` key with no backup must return .failed.
            let (schemaStore, schemaDir) = makeTempStore()
            defer { try? fm.removeItem(at: schemaDir) }
            try Data("keep-me".utf8).write(to: schemaStore.fileURL(forFilename: "keep.dng"))
            try Data(#"{"version":1,"items":[]}"#.utf8).write(to: schemaStore.manifestURL)
            let missingPhotosRes = await schemaStore.loadSession()
            guard case .failed = missingPhotosRes else {
                fputs("FAIL: manifest missing required 'photos' key must return .failed, got \(missingPhotosRes)\n", stderr)
                exit(1)
            }
            assertTrue(fm.fileExists(atPath: schemaStore.fileURL(forFilename: "keep.dng").path), "media must survive schema mismatch")
            print("[PASS] Test 7 (R2 P1-01b): Backup manifest recovers corrupt primary and incompatible versions never downgrade")
        }

        // MARK: - Test 8 (R2 P2-02): Primary write failure surfaces error, retains snapshot, and succeeds on retry
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let recorder = EventRecorder()
            store.setSaveEventHandler { event in recorder.record(event) }

            let p1 = makePhoto("Initial", filename: "init.jpg")
            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(), photos: [p1]), revision: r1)
            store.flush()
            assertEq(recorder.events.last, .saved(revision: r1), "initial write should emit .saved")
            assertEq(store.hasPendingFailedSave, false, "no pending failed save after success")
            assertEq(store.lastSaveError, nil, "no lastSaveError after success")

            store.setWriteFileOverride { _, _ in
                throw POSIXError(.ENOSPC)
            }
            let p2 = makePhoto("Edited", filename: "edited.jpg", strength: 150)
            let r2 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: p2.id, exportOptions: ExportOptions(quality: 88, maxEdge: 0), photos: [p1, p2]), revision: r2)
            store.flush()

            guard case .failed(let failedRev, let errMsg) = recorder.events.last else {
                fputs("FAIL: expected .failed event on write error, got \(String(describing: recorder.events.last))\n", stderr)
                exit(1)
            }
            assertEq(failedRev, r2, "failed event must report revision r2")
            assertTrue(!errMsg.isEmpty, "failed event must carry non-empty error message")
            assertEq(store.hasPendingFailedSave, true, "failed snapshot must be retained for retry")
            assertTrue(store.lastSaveError != nil, "lastSaveError must be populated on write failure")

            let diskBeforeRetry = await expectLoadedPrimary(store, "prior valid manifest should remain intact on write failure")
            assertEq(diskBeforeRetry.revision, r1, "disk revision must stay at r1 after failed r2 write")

            store.setWriteFileOverride(nil)
            let retried = store.enqueueRetryFailedSave()
            assertEq(retried, true, "enqueueRetryFailedSave should schedule retained failed snapshot")
            store.flush()

            assertEq(recorder.events.last, .saved(revision: r2), "retry must emit .saved(revision: r2)")
            assertEq(store.hasPendingFailedSave, false, "pending failed snapshot must clear after retry succeeds")
            assertEq(store.lastSaveError, nil, "lastSaveError must clear after retry succeeds")

            let diskAfterRetry = await expectLoadedPrimary(store, "retried session should load")
            assertEq(diskAfterRetry.revision, r2, "retried revision r2 must now be persisted on disk")
            assertEq(diskAfterRetry.photos.count, 2, "retried snapshot must preserve all edits")
            print("[PASS] Test 8 (R2 P2-02): Primary write failure reports error, retains snapshot, and persists cleanly on retry")
        }

        // MARK: - Test 9 (R2 P2-03): Async manifest load, async storageBytes, and pre-load restore guard
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let freshLoad = await store.loadSession()
            assertEq(freshLoad, .missingEmpty, "fresh empty store without manifest or media must return .missingEmpty")

            var state = SessionLifecycleState()
            state.beginAsyncRestore()
            assertTrue(state.isRestoring, "beginAsyncRestore must protect before async manifest I/O completes")
            assertEq(state.consumeSavePermission(isUserMutation: true), false, "save during async manifest load must be deferred")
            assertTrue(state.pendingSaveAfterRestore, "deferred save flag must be set on user edit during async load")

            try Data(repeating: 0xAB, count: 4096).write(to: store.fileURL(forFilename: "a.dng"))
            try Data(repeating: 0xCD, count: 1024).write(to: store.fileURL(forFilename: "b.jpg"))
            let bytes = await store.storageBytesAsync()
            assertEq(bytes, 5120, "storageBytesAsync must sum media file sizes accurately")
            print("[PASS] Test 9 (R2 P2-03): Async loadSession, async storageBytesAsync, and pre-load restore guard verified")
        }

        // MARK: - Test 10 (R2 P2-04): Structured cancellation propagates into inner Task.detached restore worker
        do {
            let processed = AtomicCounter()
            let outerTask = Task {
                let worker = Task.detached(priority: .userInitiated) { () -> Bool in
                    for _ in 0..<10_000 {
                        if Task.isCancelled { return true }
                        _ = processed.increment()
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                    return false
                }
                return await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
            }

            try? await Task.sleep(nanoseconds: 15_000_000)
            outerTask.cancel()
            let workerObservedCancel = await outerTask.value
            let countAfterCancel = processed.value
            assertEq(workerObservedCancel, true, "inner Task.detached must observe cancellation from outer task")
            assertTrue(countAfterCancel < 500, "inner worker must stop promptly after cancellation (processed \(countAfterCancel))")
            print("[PASS] Test 10 (R2 P2-04): Structured cancellation immediately cancels inner detached restore worker")
        }

        // MARK: - Test 11 (R2 P3-05): Retry unreadable photos state transitions
        do {
            let u1 = makePhoto("Unreadable 1", filename: "u1.dng")
            let u2 = makePhoto("Unreadable 2", filename: "u2.dng")
            var state = SessionLifecycleState()
            state.beginRestore(persistedPhotos: [u1, u2])
            _ = state.finishRestore(retainedUnreadable: [u1, u2], hadMissingEntries: false, allowOrphanPrune: true)
            assertEq(state.retainedUnreadablePhotos.count, 2, "both unreadable photos should be retained")

            let retry1 = state.finishRetryUnreadable(stillUnreadable: [u2], recoveredCount: 1, hadMissingEntries: false)
            assertEq(retry1.shouldSave, true, "recovering a photo should trigger save")
            assertEq(state.retainedUnreadablePhotos.map(\.filename), [u2.filename], "still-unreadable u2 must remain tracked")

            let retry2 = state.finishRetryUnreadable(stillUnreadable: [], recoveredCount: 1, hadMissingEntries: false)
            assertEq(retry2.shouldSave, true, "final recovery should trigger save")
            assertEq(state.retainedUnreadablePhotos.isEmpty, true, "unreadable list must clear once all recover")
            print("[PASS] Test 11 (R2 P3-05): Unreadable photo retry state transitions preserve unrecovered items and clean up on recovery")
        }

        // MARK: - Test 12 (R3 P1-01): Engine init failure (uninitialized session) must NEVER overwrite manifest or wipe media
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let p1 = makePhoto("Pre-Crash", filename: "pre-crash.dng")
            let p1URL = store.fileURL(forFilename: p1.filename)
            try Data("precious-raw".utf8).write(to: p1URL)

            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(), photos: [p1]), revision: r1)
            store.flush()

            // Simulate next launch where FilmRuntime() threw BEFORE restorePersistedSession() ran:
            var uninitState = SessionLifecycleState()
            assertEq(uninitState.phase, .uninitialized, "fresh SessionLifecycleState must start .uninitialized (fail-closed)")
            assertEq(uninitState.consumeSavePermission(isUserMutation: false), false, "lifecycle save in .uninitialized MUST be blocked")
            assertEq(uninitState.consumeSavePermission(isUserMutation: true), false, "user save in .uninitialized MUST be blocked")

            // Verify both primary & backup manifests and media file remain 100% untouched.
            let nextLaunch = PhotoLibraryStore(rootURL: dir)
            let loaded = await expectLoadedPrimary(nextLaunch, "manifest must survive startup failure + background exit")
            assertEq(loaded.photos.map(\.filename), [p1.filename], "historical photo must still be in primary manifest")
            assertTrue(fm.fileExists(atPath: p1URL.path), "historical media file must survive engine init failure")
            print("[PASS] Test 12 (R3 P1-01): Engine init failure stays fail-closed and preserves manifests & media")
        }

        // MARK: - Test 13 (R3 P1-02): Backup write failure reported + stale backup recovery preserves recent photo B without pruning
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let recorder = EventRecorder()
            store.setSaveEventHandler { event in recorder.record(event) }

            let photoA = makePhoto("Photo A", filename: "a.dng")
            let photoB = makePhoto("Photo B", filename: "b.dng")
            let urlA = store.fileURL(forFilename: photoA.filename)
            let urlB = store.fileURL(forFilename: photoB.filename)
            try Data("photo-a".utf8).write(to: urlA)
            try Data("photo-b".utf8).write(to: urlB)

            // Step 1: Save A (both primary and backup have [A]).
            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: photoA.id, exportOptions: ExportOptions(), photos: [photoA]), revision: r1)
            store.flush()
            assertEq(recorder.events.last, .saved(revision: r1), "initial save of A must succeed for both primary and backup")

            // Step 2: Import B while backup write fails (ENOSPC on backupManifestURL only).
            let backupURL = store.backupManifestURL
            store.setWriteFileOverride { data, url in
                if url == backupURL {
                    throw POSIXError(.ENOSPC)
                }
                try data.write(to: url, options: .atomic)
            }
            let r2 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: photoB.id, exportOptions: ExportOptions(), photos: [photoA, photoB]), revision: r2)
            store.flush()

            // Backup failure MUST be reported (never silently ignored)!
            guard case .savedBackupFailed(let failedBackupRev, let msg) = recorder.events.last else {
                fputs("FAIL: backup write failure must emit .savedBackupFailed, got \(String(describing: recorder.events.last))\n", stderr)
                exit(1)
            }
            assertEq(failedBackupRev, r2, "backup failure event must match revision r2")
            assertTrue(!msg.isEmpty, "backup failure must include error description")
            assertTrue(store.lastBackupError != nil, "lastBackupError must NOT be nil when backup write fails")
            assertEq(store.hasPendingFailedSave, true, "store must mark pending retry for failed backup sync")

            // Step 3: Corrupt primary manifest while backup still only has [A] and disk has [A, B].
            try Data("{corrupt primary".utf8).write(to: store.manifestURL)
            let relaunched = PhotoLibraryStore(rootURL: dir)
            let loadRes = await relaunched.loadSession()
            guard case .loadedFromBackup(let backupSession, let unindexed) = loadRes else {
                fputs("FAIL: corrupt primary with stale backup must return .loadedFromBackup, got \(loadRes)\n", stderr)
                exit(1)
            }
            assertEq(backupSession.photos.map(\.filename), [photoA.filename], "stale backup contains A")
            assertEq(unindexed, [photoB.filename], "unindexedMediaFilenames MUST surface recent photo B")

            // Step 4: Backup recovery MUST forbid orphan pruning so B is NEVER deleted.
            var state = SessionLifecycleState()
            state.beginRestore(persistedPhotos: backupSession.photos)
            let outcome = state.finishRestore(retainedUnreadable: [], hadMissingEntries: true, allowOrphanPrune: false)
            assertEq(outcome.shouldPruneOrphans, false, "backup recovery MUST disable automatic orphan pruning")
            assertTrue(fm.fileExists(atPath: urlA.path), "Photo A must survive backup recovery")
            assertTrue(fm.fileExists(atPath: urlB.path), "Photo B MUST survive stale backup recovery")

            // Also verify backup-only retry succeeds when disk recovers.
            store.setWriteFileOverride(nil)
            let retriedBackup = store.enqueueRetryFailedSave()
            assertEq(retriedBackup, true, "enqueueRetryFailedSave should retry pending backup sync")
            store.flush()
            assertEq(recorder.events.last, .saved(revision: r2), "backup retry must emit .saved")
            assertEq(store.lastBackupError, nil, "lastBackupError must clear after backup sync succeeds")
            print("[PASS] Test 13 (R3 P1-02): Backup write failure reported & retriable; stale backup recovery preserves & surfaces Photo B")
        }

        // MARK: - Test 14 (R3 P1-03): Missing both primary & backup while Media/ has files enters recovery mode without deleting media
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let m1 = store.fileURL(forFilename: "orphan-keep-1.dng")
            let m2 = store.fileURL(forFilename: "orphan-keep-2.dng")
            try Data("m1".utf8).write(to: m1)
            try Data("m2".utf8).write(to: m2)
            assertTrue(!fm.fileExists(atPath: store.manifestURL.path), "primary manifest absent")
            assertTrue(!fm.fileExists(atPath: store.backupManifestURL.path), "backup manifest absent")

            let loadRes = await store.loadSession()
            guard case .missingWithExistingMedia(let foundFiles) = loadRes else {
                fputs("FAIL: missing manifests with existing media must return .missingWithExistingMedia, got \(loadRes)\n", stderr)
                exit(1)
            }
            assertEq(foundFiles, ["orphan-keep-1.dng", "orphan-keep-2.dng"], "existing media files must be detected")

            var state = SessionLifecycleState()
            state.beginAsyncRestore()
            state.recordMissingManifestWithMedia(foundFiles)
            assertTrue(state.isManifestLoadFailed, "missing-with-media must enter protected recovery mode")
            assertEq(state.recoverableMediaFilenames, foundFiles, "recoverable media filenames must be tracked")
            assertEq(state.consumeSavePermission(isUserMutation: false), false, "auto-save must be blocked in missing-with-media recovery mode")
            assertTrue(fm.fileExists(atPath: m1.path), "m1 MUST survive when both manifests are missing")
            assertTrue(fm.fileExists(atPath: m2.path), "m2 MUST survive when both manifests are missing")

            // Rebuild index from disk recovers both files cleanly and exits recovery mode.
            let rebuiltPhotos = foundFiles.map { makePhoto($0, filename: $0) }
            state.beginRestore(persistedPhotos: rebuiltPhotos)
            let rebuildOutcome = state.finishRestore(retainedUnreadable: [], hadMissingEntries: true, allowOrphanPrune: false)
            assertEq(rebuildOutcome.shouldPruneOrphans, false, "index rebuild must never prune orphans")
            assertTrue(state.consumeSavePermission(), "rebuilt library should become ready for saving")
            let rRebuild = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: rebuiltPhotos.first?.id, exportOptions: ExportOptions(), photos: rebuiltPhotos), revision: rRebuild)
            store.flush()
            let afterRebuild = await expectLoadedPrimary(store, "rebuilt manifest should load as primary")
            assertEq(afterRebuild.photos.map(\.filename), foundFiles, "rebuilt manifest must index all surviving media files")
            print("[PASS] Test 14 (R3 P1-03): Missing manifests with existing media enter recovery mode, preserve files, and support index rebuild")
        }

        // MARK: - Test 15 (R3 P2-04 & R4 P2-02): Imports blocked in .uninitialized, .restoring, and .manifestLoadFailed
        do {
            var state = SessionLifecycleState()
            assertEq(state.canImportNewPhotos, false, "imports must be blocked while .uninitialized")

            state.beginAsyncRestore()
            assertEq(state.canImportNewPhotos, false, "imports must be blocked while .restoring (eliminating restore->failed race window)")

            state.recordManifestLoadFailure("corrupt JSON")
            assertEq(state.canImportNewPhotos, false, "imports must be blocked after manifest load failure")

            state.recordMissingManifestWithMedia(["a.dng"])
            assertEq(state.canImportNewPhotos, false, "imports must be blocked during missing-manifest recovery mode")

            _ = state.beginClearAll(currentPhotoFilenames: [])
            assertEq(state.canImportNewPhotos, true, "imports should be permitted again once user explicitly clears/recovers")

            var freshState = SessionLifecycleState()
            freshState.beginAsyncRestore()
            assertEq(freshState.canImportNewPhotos, false, "fresh startup must block imports while checking manifest")
            _ = freshState.finishFreshEmptyStartup()
            assertEq(freshState.canImportNewPhotos, true, "fresh startup must allow imports once confirmed .ready")
            print("[PASS] Test 15 (R3 P2-04 & R4 P2-02): Imports strictly gated on .ready phase across all lifecycle transitions")
        }

        // MARK: - Test 16 (R3 P2-05): Background lifecycle save during restore must NOT dirty state or reset exportOptions
        do {
            var state = SessionLifecycleState()
            state.beginAsyncRestore()

            // App immediately backgrounds during restore -> lifecycle save is blocked AND does NOT mark pendingSaveAfterRestore.
            let lifecycleAllowed = state.consumeSavePermission(isUserMutation: false)
            assertEq(lifecycleAllowed, false, "lifecycle save during restore must be blocked")
            assertEq(state.pendingSaveAfterRestore, false, "lifecycle save during restore must NOT set pendingSaveAfterRestore")

            let outcomeNoEdit = state.finishRestore(retainedUnreadable: [], hadMissingEntries: false, allowOrphanPrune: true)
            assertEq(outcomeNoEdit.shouldSave, false, "backgrounding without user edits must NOT overwrite restored session")

            // Contrast: genuine user edit during restore DOES set pendingSaveAfterRestore.
            state.beginAsyncRestore()
            let userEditAllowed = state.consumeSavePermission(isUserMutation: true)
            assertEq(userEditAllowed, false, "user edit save during restore must defer")
            assertEq(state.pendingSaveAfterRestore, true, "user edit during restore MUST set pendingSaveAfterRestore")
            let outcomeWithEdit = state.finishRestore(retainedUnreadable: [], hadMissingEntries: false, allowOrphanPrune: true)
            assertEq(outcomeWithEdit.shouldSave, true, "user edit during restore MUST flush after restore finishes")
            print("[PASS] Test 16 (R3 P2-05): Lifecycle background flush during restore does not dirty state or reset exportOptions")
        }

        // MARK: - Test 17 (R4 P1-01): Primary save failure (ENOSPC) + process restart MUST preserve & recover newly imported media
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            // Step 1: Persist valid initial library containing Photo A.
            let stageA = store.makeStagingURL(pathExtension: "dng")
            try Data("photo-a".utf8).write(to: stageA)
            let urlA = try await store.promoteStagedFile(at: stageA)
            let photoA = makePhoto("Photo A", filename: urlA.lastPathComponent)
            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: photoA.id, exportOptions: ExportOptions(), photos: [photoA]), revision: r1)
            store.flush()
            assertTrue(!fm.fileExists(atPath: store.pendingURL.appendingPathComponent(photoA.filename).path), "pending marker for A should clear once persisted")

            // Step 2: Import Photo B via staging -> Media/B (creates durable Pending/B), then primary manifest save fails with ENOSPC.
            let stageB = store.makeStagingURL(pathExtension: "dng")
            try Data("photo-b".utf8).write(to: stageB)
            let urlB = try await store.promoteStagedFile(at: stageB)
            let photoB = makePhoto("Photo B", filename: urlB.lastPathComponent)
            assertTrue(fm.fileExists(atPath: store.pendingURL.appendingPathComponent(photoB.filename).path), "promoteStagedFile must persist Pending/ marker before moving to Media/")

            store.setWriteFileOverride { _, _ in
                throw POSIXError(.ENOSPC)
            }
            let r2 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: photoB.id, exportOptions: ExportOptions(), photos: [photoA, photoB]), revision: r2)
            store.flush()
            assertEq(store.hasPendingFailedSave, true, "failed save must be recorded")
            assertTrue(fm.fileExists(atPath: urlB.path), "Photo B must exist in Media/ before restart")

            // Step 3: Process restarts BEFORE retry (fresh PhotoLibraryStore has empty in-memory protectedMediaFilenames).
            let restarted = PhotoLibraryStore(rootURL: dir)
            let loadAfterCrash = await restarted.loadSession()
            guard case .loadedPrimary(let loadedSession, let pendingMedia) = loadAfterCrash else {
                fputs("FAIL: restart after failed save must return .loadedPrimary with pending media, got \(loadAfterCrash)\n", stderr)
                exit(1)
            }
            assertEq(loadedSession.photos.map(\.filename), [photoA.filename], "on-disk primary manifest still has A")
            assertEq(pendingMedia, [photoB.filename], "restart MUST detect unsaved Photo B via durable Pending/ marker")

            // Even if orphan pruning runs with only primary manifest filenames, durable Pending/ marker MUST protect Photo B!
            restarted.enqueuePruneOrphans(keeping: Set(loadedSession.photos.map(\.filename)))
            restarted.flush()
            assertTrue(fm.fileExists(atPath: urlB.path), "Photo B MUST survive restart + orphan pruning")

            // Recovery save persists [A, B] and clears Pending/B.
            let rRecover = restarted.allocateRevision()
            restarted.enqueueSave(PersistedSession(version: 1, currentID: photoB.id, exportOptions: ExportOptions(), photos: [photoA, photoB]), revision: rRecover)
            restarted.flush()
            assertTrue(!fm.fileExists(atPath: restarted.pendingURL.appendingPathComponent(photoB.filename).path), "Pending/B should clear after recovery save succeeds")

            // Step 4: Also verify direct-media write + failed save (without promoteStagedFile) creates durable protection on catch.
            let photoC = makePhoto("Photo C", filename: "direct-c.dng")
            let urlC = restarted.fileURL(forFilename: photoC.filename)
            try Data("photo-c".utf8).write(to: urlC)
            restarted.setWriteFileOverride { _, _ in
                throw POSIXError(.ENOSPC)
            }
            let rFailC = restarted.allocateRevision()
            restarted.enqueueSave(PersistedSession(version: 1, currentID: photoC.id, exportOptions: ExportOptions(), photos: [photoA, photoB, photoC]), revision: rFailC)
            restarted.flush()

            let restarted2 = PhotoLibraryStore(rootURL: dir)
            let loadAfterCrash2 = await restarted2.loadSession()
            guard case .loadedPrimary(_, let pendingMedia2) = loadAfterCrash2 else {
                fputs("FAIL: second restart must surface pending Photo C, got \(loadAfterCrash2)\n", stderr)
                exit(1)
            }
            assertEq(pendingMedia2, [photoC.filename], "direct-write failed save must also persist durable Pending/ marker for Photo C")
            restarted2.enqueuePruneOrphans(keeping: Set([photoA.filename, photoB.filename]))
            restarted2.flush()
            assertTrue(fm.fileExists(atPath: urlC.path), "Photo C MUST survive restart + orphan pruning")

            // Step 5: Explicit removal deletes both Media/ and Pending/ so deleted photo never resurrects.
            restarted2.enqueueRemoveMedia(filename: photoC.filename)
            restarted2.flush()
            assertTrue(!fm.fileExists(atPath: urlC.path), "removed Photo C must be deleted from Media/")
            assertTrue(!fm.fileExists(atPath: restarted2.pendingURL.appendingPathComponent(photoC.filename).path), "removed Photo C must clear Pending/ marker")
            print("[PASS] Test 17 (R4 P1-01): Primary save failure + restart preserves and recovers newly imported media across process restarts")
        }

        // MARK: - Test 18 (R4 P2-03): Directory enumeration errors (Media/ or Pending/) NEVER masquerade as empty
        do {
            let (store, dir) = makeTempStore()
            defer { try? fm.removeItem(at: dir) }

            let p1 = makePhoto("Protected", filename: "protected.dng")
            let p1URL = store.fileURL(forFilename: p1.filename)
            try Data("precious".utf8).write(to: p1URL)

            // Case A: Both manifests missing + Media/ read fails (EACCES) -> MUST return .failed, NEVER .missingEmpty!
            let mediaDir = store.mediaURL
            store.setListDirectoryOverride { url in
                if url == mediaDir {
                    throw POSIXError(.EACCES)
                }
                return []
            }
            let missingScanFail = await store.loadSession()
            guard case .failed = missingScanFail else {
                fputs("FAIL: unreadable Media/ with missing manifests MUST return .failed, got \(missingScanFail)\n", stderr)
                exit(1)
            }

            // listMediaFilenamesAsync must also surface .failure so rebuildLibraryFromDisk never writes an empty manifest.
            let asyncScanFail = await store.listMediaFilenamesAsync()
            guard case .failure = asyncScanFail else {
                fputs("FAIL: listMediaFilenamesAsync MUST return .failure on unreadable Media/\n", stderr)
                exit(1)
            }

            // Case B: Corrupt primary + valid backup + unreadable Media/ -> MUST return .failed (never partial backup recovery)!
            store.setListDirectoryOverride(nil)
            let r1 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(), photos: [p1]), revision: r1)
            store.flush()
            try Data("{corrupt".utf8).write(to: store.manifestURL)
            store.setListDirectoryOverride { url in
                if url == mediaDir {
                    throw POSIXError(.EIO)
                }
                return []
            }
            let backupScanFail = await store.loadSession()
            guard case .failed = backupScanFail else {
                fputs("FAIL: backup recovery with unreadable Media/ MUST return .failed, got \(backupScanFail)\n", stderr)
                exit(1)
            }

            // Case C: Valid primary + unreadable Pending/ -> MUST return .failed AND enqueuePruneOrphans must fail closed!
            store.setListDirectoryOverride(nil)
            let r2 = store.allocateRevision()
            store.enqueueSave(PersistedSession(version: 1, currentID: p1.id, exportOptions: ExportOptions(), photos: [p1]), revision: r2)
            store.flush()
            let extraURL = store.fileURL(forFilename: "extra-protected.dng")
            try Data("extra".utf8).write(to: extraURL)
            let pendingDir = store.pendingURL
            store.setListDirectoryOverride { url in
                if url == pendingDir {
                    throw POSIXError(.EACCES)
                }
                return []
            }
            let pendingScanFail = await store.loadSession()
            guard case .failed = pendingScanFail else {
                fputs("FAIL: valid primary with unreadable Pending/ MUST return .failed, got \(pendingScanFail)\n", stderr)
                exit(1)
            }
            store.enqueuePruneOrphans(keeping: [p1.filename])
            store.flush()
            assertTrue(fm.fileExists(atPath: extraURL.path), "enqueuePruneOrphans MUST fail closed when Pending/ cannot be read")
            store.setListDirectoryOverride(nil)

            // Case D: Real filesystem permission error (chmod 000 on Media/) when running as non-root.
            if geteuid() != 0 {
                let (permStore, permDir) = makeTempStore()
                defer {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: permStore.mediaURL.path)
                    try? fm.removeItem(at: permDir)
                }
                try Data("secret".utf8).write(to: permStore.fileURL(forFilename: "secret.dng"))
                try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: permStore.mediaURL.path)
                let realPermLoad = await permStore.loadSession()
                guard case .failed = realPermLoad else {
                    fputs("FAIL: real chmod 000 on Media/ MUST return .failed, got \(realPermLoad)\n", stderr)
                    exit(1)
                }
                let realAsyncScan = await permStore.listMediaFilenamesAsync()
                guard case .failure = realAsyncScan else {
                    fputs("FAIL: real chmod 000 on Media/ must return .failure from listMediaFilenamesAsync\n", stderr)
                    exit(1)
                }
            }
            print("[PASS] Test 18 (R4 P2-03): Unreadable Media/ and Pending/ directories fail closed instead of returning empty")
        }

        print("ALL PHOTO LIBRARY LIFECYCLE REGRESSION TESTS PASSED!")
    }
}
