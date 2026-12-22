import Foundation

/// Identifies the source photograph and preview quality tier for stage caching.
/// Exports always pass `nil` so preview caches can never read or alter export output.
struct StageSourceContext: Hashable, Sendable {
    let photoID: UUID
    let sourceRevision: UInt64
    let indigoModeVersion: UInt64
    let indigoModeRaw: String
    let quality: PreviewQuality
}

/// Cacheable checkpoints inside `Renderer` (Stage 0) and `PhotoBackend.render` (Stages 1–3).
enum PipelineStageID: String, Hashable, Sendable {
    /// Metal pre-film 6-byte/px RGB16 input (post-development/RAW-decode, pre-film-LUT & pre-grain).
    case stage0PreFilm
    /// Post-capture + AI denoise + optical bokeh, pre-film.
    case stage1PreFilm
    /// Post-film (and post-materialized-warp when applicable), pre-portrait.
    case stage2PostFilm
    /// Post-portrait (and pre-grain / pre-edge light leak).
    case stage3PreOutput
}

/// Immutable wrapper around encoded DisplayRGB bytes (8-bit or 16-bit sRGB after linear bokeh re-quantization)
/// or 6-byte/px RGB16 Stage 0 pre-film tile data.
struct FrozenPixelData: Sendable {
    let width: Int
    let height: Int
    let is16: Bool
    let bytesPerPixel: Int
    let data: Data

    var byteCount: Int { data.count }
}

/// Domain-tagged read-only stage payload preventing RAW linear, DisplayRGB encoded, and Stage 0 RGB16 confusion.
enum StagePayload: Sendable {
    case preFilmRgb16(FrozenPixelData)
    case rawLinear(FrozenLinearFrame)
    case displayEncoded(FrozenPixelData)
    case postFilmEncoded(FrozenLinearFrame)

    var byteCount: Int {
        switch self {
        case .preFilmRgb16(let pixels): pixels.byteCount
        case .rawLinear(let frame): frame.byteCount
        case .displayEncoded(let pixels): pixels.byteCount
        case .postFilmEncoded(let frame): frame.byteCount
        }
    }
}

/// Canonical Stage 0 (`preFilm` 6-byte/px RGB16) cache key for Metal previews.
/// Depends on source identity, dimensions, input route, filmID, strength, and normalized
/// light/color development parameters — and is strictly invariant to grain settings.
struct PreFilmKey: Hashable, Sendable {
    let source: StageSourceContext
    let width: Int
    let height: Int
    let pipelineID: String
    let inputToken: String
    let isFloat: Bool
    let is16: Bool
    let bytesPerPixel: Int
    let cacheBacked: Bool
    let filmID: String
    let strength: Int
    let exposureBits: UInt64
    let brightness: Int
    let contrast: Int
    let highlights: Int
    let shadows: Int
    let whites: Int
    let blacks: Int
    let curve: Int
    let temperature: Int
    let tint: Int
    let hue: Int
    let saturation: Int
    let vibrance: Int

    init(
        source: StageSourceContext,
        width: Int,
        height: Int,
        pipelineID: String,
        inputToken: String,
        isFloat: Bool,
        is16: Bool,
        bytesPerPixel: Int,
        cacheBacked: Bool,
        filmID: String,
        strength: Int,
        lightOn: Bool,
        exposure: Double,
        brightness: Int,
        contrast: Int,
        highlights: Int,
        shadows: Int,
        whites: Int,
        blacks: Int,
        curve: Int,
        colorOn: Bool,
        temperature: Int,
        tint: Int,
        hue: Int,
        saturation: Int,
        vibrance: Int
    ) {
        self.source = source
        self.width = width
        self.height = height
        self.pipelineID = pipelineID
        self.inputToken = inputToken
        self.isFloat = isFloat
        self.is16 = is16
        self.bytesPerPixel = bytesPerPixel
        self.cacheBacked = cacheBacked
        self.filmID = filmID
        self.strength = strength
        let effExp = lightOn ? (exposure == 0 ? 0.0 : exposure) : 0.0
        self.exposureBits = effExp.bitPattern
        self.brightness = lightOn ? brightness : 0
        self.contrast = lightOn ? contrast : 0
        self.highlights = lightOn ? highlights : 0
        self.shadows = lightOn ? shadows : 0
        self.whites = lightOn ? whites : 0
        self.blacks = lightOn ? blacks : 0
        self.curve = lightOn ? curve : 0
        self.temperature = colorOn ? temperature : 0
        self.tint = colorOn ? tint : 0
        self.hue = colorOn ? hue : 0
        self.saturation = colorOn ? saturation : 0
        self.vibrance = colorOn ? vibrance : 0
    }

    var cacheKey: StageCacheKey {
        let sig = "s0|\(source.photoID.uuidString)|r\(source.sourceRevision)|im\(source.indigoModeVersion)|\(source.indigoModeRaw)|\(source.quality.rawValue)|\(width)x\(height)|\(pipelineID)|\(inputToken)|f\(isFloat ? 1 : 0)|b16:\(is16 ? 1 : 0)|bpp\(bytesPerPixel)|cb\(cacheBacked ? 1 : 0)|film:\(filmID)|str:\(strength)|exp:\(exposureBits)|br:\(brightness)|co:\(contrast)|hi:\(highlights)|sh:\(shadows)|wh:\(whites)|bl:\(blacks)|cu:\(curve)|te:\(temperature)|ti:\(tint)|hu:\(hue)|sa:\(saturation)|vi:\(vibrance)"
        return StageCacheKey(stage: .stage0PreFilm, signature: sig)
    }
}

/// Canonical cache key combining stage identity with a deterministic parameter signature.
struct StageCacheKey: Hashable, Sendable {
    let stage: PipelineStageID
    let signature: String
}

/// RAII lease tracking a checked-out stage payload so memory diagnostics continue counting
/// retained frames if the cache evicts or replaces them concurrently (without double-counting
/// frames that are still resident in `entries`).
final class StageInFlightLease: @unchecked Sendable {
    private weak var cache: PipelineStageCache?
    fileprivate let entryID: UInt64
    let byteCount: Int
    private var released = false
    private let lock = NSLock()

    fileprivate init(cache: PipelineStageCache, entryID: UInt64, byteCount: Int) {
        self.cache = cache
        self.entryID = entryID
        self.byteCount = byteCount
    }

    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        lock.unlock()
        cache?.endInFlight(entryID: entryID)
    }

    deinit {
        release()
    }
}

/// RAII reservation for the 3-phase store protocol (`reserve` -> allocate snapshot -> `commit`).
/// Ensures LRU eviction happens BEFORE allocating a new `FrozenLinearFrame` snapshot and guarantees
/// `reservedBytes` is always released if snapshot allocation fails, throws, or is cancelled.
final class StageStoreReservation: @unchecked Sendable {
    private weak var cache: PipelineStageCache?
    let key: StageCacheKey
    let byteCount: Int
    let expectedEpoch: UInt64
    private var finished = false
    private let lock = NSLock()

    fileprivate init(cache: PipelineStageCache, key: StageCacheKey, byteCount: Int, expectedEpoch: UInt64) {
        self.cache = cache
        self.key = key
        self.byteCount = byteCount
        self.expectedEpoch = expectedEpoch
    }

    fileprivate func belongs(to candidate: PipelineStageCache) -> Bool {
        cache === candidate
    }

    fileprivate func consumeForCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        return true
    }

    func cancel() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        cache?.cancelReservation(bytes: byteCount)
    }

    deinit {
        cancel()
    }
}

/// Dynamic checkpoint cache for `PhotoBackend` previews.
///
/// Design invariants:
/// - Strict memory budget: 24 MiB under LiveContainer, 48 MiB on standard devices, 0 MiB on memory warning.
/// - 3-phase `reserve` -> allocate -> `commit` evicts LRU entries BEFORE snapshot allocation so transient
///   peak memory never spikes by an extra full frame.
/// - All stored payloads are strictly read-only (`FrozenLinearFrame` / `FrozenPixelData`).
/// - Monotonic `epoch` rejects stale writes from cancelled/superseded preview tasks.
/// - `inFlightBytes` counts ONLY evicted-but-still-referenced leases plus active reservations (never
///   double-counting still-resident entries), so `bytes + inFlightBytes` equals true tracked memory.
final class PipelineStageCache: @unchecked Sendable {
    static let shared = PipelineStageCache()

    static func defaultBudgetBytes(isLiveContainer: Bool) -> Int {
        isLiveContainer ? 24 * 1024 * 1024 : 48 * 1024 * 1024
    }

    private struct Entry {
        let id: UInt64
        let key: StageCacheKey
        let payload: StagePayload
        var lastUsed: UInt64
    }

    private struct CheckedOutInfo {
        let bytes: Int
        var refCount: Int
    }

    private let lock = NSLock()
    private var budgetBytes: Int
    private var entries: [StageCacheKey: Entry] = [:]
    private var residentEntryIDs: Set<UInt64> = []
    private var checkedOut: [UInt64: CheckedOutInfo] = [:]
    private var residentBytes = 0
    private var reservedBytes = 0
    private var peakBytes = 0
    private var hitCount = 0
    private var missCount = 0
    private var evictionCount = 0
    private var tick: UInt64 = 0
    private var nextEntryID: UInt64 = 1
    private var epoch: UInt64 = 1
    private var pausedUntil: CFAbsoluteTime = 0

    init(budgetBytes: Int = 48 * 1024 * 1024) {
        self.budgetBytes = max(0, budgetBytes)
    }

    func configureBudget(bytes: Int) {
        lock.lock()
        budgetBytes = max(0, bytes)
        evictToFitLocked(targetBytes: budgetBytes)
        publishStatsLocked()
        lock.unlock()
    }

    var currentEpoch: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return epoch
    }

    var activeBudgetBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return CFAbsoluteTimeGetCurrent() < pausedUntil ? 0 : budgetBytes
    }

    /// Checks out a read-only stage payload if present, returning a lease that tracks its lifetime
    /// without double-counting while the entry remains resident.
    func checkout(key: StageCacheKey) -> (payload: StagePayload, lease: StageInFlightLease)? {
        lock.lock()
        if var entry = entries[key] {
            tick &+= 1
            entry.lastUsed = tick
            entries[key] = entry
            hitCount += 1
            let bytes = entry.payload.byteCount
            if var info = checkedOut[entry.id] {
                info.refCount += 1
                checkedOut[entry.id] = info
            } else {
                checkedOut[entry.id] = CheckedOutInfo(bytes: bytes, refCount: 1)
            }
            updatePeakLocked()
            publishStatsLocked()
            lock.unlock()
            return (entry.payload, StageInFlightLease(cache: self, entryID: entry.id, byteCount: bytes))
        }
        missCount += 1
        publishStatsLocked()
        lock.unlock()
        return nil
    }

    /// Phase 1 of 3-phase store: validates epoch and active budget against total accounted bytes
    /// (`residentBytes + evictedInFlightBytes + reservedBytes`), evicts unpinned LRU entries BEFORE
    /// returning so `accountedBytes + byteCount <= limit`, and returns an RAII reservation.
    /// Call `commit(_:payload:)` after allocating the snapshot.
    func reserve(key: StageCacheKey, byteCount: Int, expectedEpoch: UInt64) -> StageStoreReservation? {
        guard byteCount > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }

        guard expectedEpoch == epoch else { return nil }
        let limit = CFAbsoluteTimeGetCurrent() < pausedUntil ? 0 : budgetBytes
        guard limit > 0, byteCount <= limit else { return nil }

        // Check feasibility BEFORE mutating `entries`: evicting a checked-out (pinned) entry does not
        // free memory because its bytes remain accounted in `evictedInFlightBytesLocked()`.
        let accounted = accountedBytesLocked()
        let reclaimable = reclaimableResidentBytesLocked()
        guard (accounted - reclaimable) + byteCount <= limit else {
            publishStatsLocked()
            return nil
        }

        // Prefer reclaiming an unpinned entry for the same key first.
        if let existing = entries[key], checkedOut[existing.id] == nil {
            entries.removeValue(forKey: key)
            residentEntryIDs.remove(existing.id)
            residentBytes = max(0, residentBytes - existing.payload.byteCount)
        }
        if accountedBytesLocked() + byteCount > limit {
            evictUnpinnedToFitLocked(incomingBytes: byteCount, limit: limit)
        }
        guard accountedBytesLocked() + byteCount <= limit else {
            publishStatsLocked()
            return nil
        }

        reservedBytes += byteCount
        updatePeakLocked()
        publishStatsLocked()
        return StageStoreReservation(cache: self, key: key, byteCount: byteCount, expectedEpoch: expectedEpoch)
    }

    /// Phase 3 of 3-phase store: verifies reservation ownership and exact byte count, releases the
    /// reservation, and inserts `payload` if `epoch` is still unchanged and active budget permits it.
    @discardableResult
    func commit(_ reservation: StageStoreReservation, payload: StagePayload) -> Bool {
        let actualBytes = payload.byteCount
        guard reservation.belongs(to: self), actualBytes == reservation.byteCount else {
            reservation.cancel()
            return false
        }
        guard reservation.consumeForCommit() else { return false }

        lock.lock()
        defer { lock.unlock() }

        reservedBytes = max(0, reservedBytes - reservation.byteCount)
        guard actualBytes > 0, reservation.expectedEpoch == epoch else {
            publishStatsLocked()
            return false
        }
        let limit = CFAbsoluteTimeGetCurrent() < pausedUntil ? 0 : budgetBytes
        guard limit > 0, actualBytes <= limit else {
            publishStatsLocked()
            return false
        }

        let accounted = accountedBytesLocked()
        let reclaimable = reclaimableResidentBytesLocked()
        guard (accounted - reclaimable) + actualBytes <= limit else {
            publishStatsLocked()
            return false
        }

        if let existing = entries[reservation.key], checkedOut[existing.id] == nil {
            entries.removeValue(forKey: reservation.key)
            residentEntryIDs.remove(existing.id)
            residentBytes = max(0, residentBytes - existing.payload.byteCount)
        }
        if accountedBytesLocked() + actualBytes > limit {
            evictUnpinnedToFitLocked(incomingBytes: actualBytes, limit: limit)
        }
        guard accountedBytesLocked() + actualBytes <= limit else {
            publishStatsLocked()
            return false
        }

        // If a pinned entry still occupies `reservation.key`, removing it shifts its bytes from
        // `residentBytes` to `evictedInFlightBytesLocked()` without increasing `accountedBytesLocked()`.
        if let pinnedExisting = entries.removeValue(forKey: reservation.key) {
            residentEntryIDs.remove(pinnedExisting.id)
            residentBytes = max(0, residentBytes - pinnedExisting.payload.byteCount)
        }

        tick &+= 1
        let id = nextEntryID
        nextEntryID &+= 1
        entries[reservation.key] = Entry(id: id, key: reservation.key, payload: payload, lastUsed: tick)
        residentEntryIDs.insert(id)
        residentBytes += actualBytes
        updatePeakLocked()
        publishStatsLocked()
        return true
    }

    /// Convenience single-call store for already-allocated payloads (uses `reserve` + `commit`).
    @discardableResult
    func store(key: StageCacheKey, payload: StagePayload, expectedEpoch: UInt64) -> Bool {
        guard let reservation = reserve(key: key, byteCount: payload.byteCount, expectedEpoch: expectedEpoch) else {
            return false
        }
        return commit(reservation, payload: payload)
    }

    /// Invalidates all cached stage checkpoints and bumps `epoch` so in-flight stale renders cannot repopulate.
    func invalidateAll() {
        lock.lock()
        epoch &+= 1
        evictionCount += entries.count
        entries.removeAll()
        residentEntryIDs.removeAll()
        residentBytes = 0
        updatePeakLocked()
        publishStatsLocked()
        lock.unlock()
    }

    /// Memory warning handler: immediately drops budget to 0 MiB, purges all entries, bumps `epoch`,
    /// and pauses repopulation for `pauseSeconds` to leave safe Jetsam headroom.
    func handleMemoryWarning(pauseSeconds: TimeInterval = 15.0) {
        lock.lock()
        epoch &+= 1
        evictionCount += entries.count
        entries.removeAll()
        residentEntryIDs.removeAll()
        residentBytes = 0
        pausedUntil = CFAbsoluteTimeGetCurrent() + max(0, pauseSeconds)
        updatePeakLocked()
        publishStatsLocked()
        lock.unlock()
    }

    /// Resets stats and pause state (primarily for regression tests).
    func resetForTesting(budgetBytes: Int? = nil) {
        lock.lock()
        if let budgetBytes { self.budgetBytes = max(0, budgetBytes) }
        epoch &+= 1
        entries.removeAll()
        residentEntryIDs.removeAll()
        checkedOut.removeAll()
        residentBytes = 0
        reservedBytes = 0
        peakBytes = 0
        hitCount = 0
        missCount = 0
        evictionCount = 0
        tick = 0
        pausedUntil = 0
        publishStatsLocked()
        lock.unlock()
    }

    func stats() -> RenderTelemetry.StageCacheStats {
        lock.lock(); defer { lock.unlock() }
        return makeStatsLocked()
    }

    fileprivate func endInFlight(entryID: UInt64) {
        lock.lock()
        if var info = checkedOut[entryID] {
            info.refCount -= 1
            if info.refCount <= 0 {
                checkedOut.removeValue(forKey: entryID)
            } else {
                checkedOut[entryID] = info
            }
        }
        publishStatsLocked()
        lock.unlock()
    }

    fileprivate func cancelReservation(bytes: Int) {
        lock.lock()
        reservedBytes = max(0, reservedBytes - bytes)
        publishStatsLocked()
        lock.unlock()
    }

    private func evictedInFlightBytesLocked() -> Int {
        var total = 0
        for (id, info) in checkedOut where !residentEntryIDs.contains(id) {
            total += info.bytes
        }
        return total
    }

    private func accountedBytesLocked() -> Int {
        residentBytes + evictedInFlightBytesLocked() + reservedBytes
    }

    private func reclaimableResidentBytesLocked() -> Int {
        var total = 0
        for entry in entries.values where checkedOut[entry.id] == nil {
            total += entry.payload.byteCount
        }
        return total
    }

    private func makeStatsLocked() -> RenderTelemetry.StageCacheStats {
        let inFlight = evictedInFlightBytesLocked() + reservedBytes
        return RenderTelemetry.StageCacheStats(
            bytes: residentBytes,
            inFlightBytes: inFlight,
            peakBytes: peakBytes,
            hitCount: hitCount,
            missCount: missCount,
            evictionCount: evictionCount
        )
    }

    private func evictUnpinnedToFitLocked(incomingBytes: Int, limit: Int) {
        while accountedBytesLocked() + incomingBytes > limit,
              let oldest = entries.values
                .filter({ checkedOut[$0.id] == nil })
                .min(by: { $0.lastUsed < $1.lastUsed }) {
            entries.removeValue(forKey: oldest.key)
            residentEntryIDs.remove(oldest.id)
            residentBytes = max(0, residentBytes - oldest.payload.byteCount)
            evictionCount += 1
        }
    }

    private func evictToFitLocked(targetBytes: Int) {
        while residentBytes > targetBytes {
            let candidate = entries.values
                .filter { checkedOut[$0.id] == nil }
                .min(by: { $0.lastUsed < $1.lastUsed })
                ?? entries.values.min(by: { $0.lastUsed < $1.lastUsed })
            guard let oldest = candidate else { break }
            entries.removeValue(forKey: oldest.key)
            residentEntryIDs.remove(oldest.id)
            residentBytes = max(0, residentBytes - oldest.payload.byteCount)
            evictionCount += 1
        }
    }

    private func updatePeakLocked() {
        let total = accountedBytesLocked()
        if total > peakBytes { peakBytes = total }
    }

    private func publishStatsLocked() {
        RenderTelemetry.shared.updateStageCacheStats(makeStatsLocked())
    }
}
