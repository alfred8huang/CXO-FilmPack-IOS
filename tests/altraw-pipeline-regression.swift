import Foundation

@main
struct AltRawPipelineRegression {
    private static var failures = 0

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            fputs("FAIL [line \(line)]: \(message)\n", stderr)
            failures += 1
        }
    }

    static func main() {
        // 1. PreviewTierConfig tiers (LiveContainer / <=8GB / >=12GB)
        do {
            let lc = PreviewTierConfig.current(isLiveContainer: true, physicalMemoryBytes: 16 * 1024 * 1024 * 1024)
            check(lc.draftEdge == 640 && lc.settledEdge == 1280, "LiveContainer tier should be 640/1280, got \(lc)")

            let std8 = PreviewTierConfig.current(isLiveContainer: false, physicalMemoryBytes: 8 * 1024 * 1024 * 1024)
            check(std8.draftEdge == 768 && std8.settledEdge == 1600, "8GB tier should be 768/1600, got \(std8)")

            let high16 = PreviewTierConfig.current(isLiveContainer: false, physicalMemoryBytes: 16 * 1024 * 1024 * 1024)
            check(high16.draftEdge == 768 && high16.settledEdge == 2048, "16GB tier should be 768/2048, got \(high16)")
        }

        // 2. RenderTelemetry PR 0 stage timing + PR 1 preview & stale-drop counters + stageCache stats
        do {
            let t = RenderTelemetry.shared
            t.reset()

            t.recordPhotoStage(.capture, durationSec: 0.012)
            t.recordPhotoStage(.film, durationSec: 0.030)
            t.recordPhotoStage(.film, durationSec: 0.050)
            t.recordPhotoStage(.output, durationSec: 0.008)

            t.recordPreviewCompletion(quality: .draft, durationSec: 0.045)
            t.recordPreviewCompletion(quality: .settled, durationSec: 0.190)
            t.recordStaleDrop()
            t.recordStaleDrop()

            let cacheStats = RenderTelemetry.StageCacheStats(
                bytes: 12 * 1024 * 1024,
                inFlightBytes: 4 * 1024 * 1024,
                peakBytes: 16 * 1024 * 1024,
                hitCount: 5,
                missCount: 2,
                evictionCount: 1
            )
            t.updateStageCacheStats(cacheStats)

            let snap = t.snapshot()
            check(snap.photoStages[.capture]?.count == 1, "capture count should be 1")
            check(snap.photoStages[.film]?.count == 2, "film count should be 2")
            check(abs((snap.photoStages[.film]?.totalMs ?? 0) - 80.0) < 0.001, "film totalMs should be 80")
            check(abs((snap.photoStages[.film]?.maxMs ?? 0) - 50.0) < 0.001, "film maxMs should be 50")
            check(snap.preview.draftFrames == 1, "draftFrames should be 1")
            check(snap.preview.settledFrames == 1, "settledFrames should be 1")
            check(snap.preview.staleDrops == 2, "staleDrops should be 2")
            check(snap.stageCache == cacheStats, "stageCache stats mismatch")

            // Verify reset clears all new PR 0/PR 1 telemetry fields
            t.reset()
            let cleared = t.snapshot()
            check(cleared.photoStages.isEmpty, "photoStages should be empty after reset")
            check(cleared.preview == RenderTelemetry.PreviewStats(), "preview stats should be zeroed after reset")
            check(cleared.stageCache == RenderTelemetry.StageCacheStats(), "stageCache stats should be zeroed after reset")
        }

        // 3. RenderPerfConfig defaults
        do {
            check(RenderPerfConfig.enableDraftSettle == true, "enableDraftSettle should default to true")
            check(RenderPerfConfig.settledDebounceMs == 180, "settledDebounceMs should default to 180")
            check(RenderPerfConfig.enableStageCache == true, "enableStageCache should default to true")
        }

        // 4. PR 2: LinearFrame / FrozenLinearFrame ownership & mutation isolation
        do {
            let src = try! LinearFrame(32, 24)
            check(src.byteCount == 32 * 24 * 12, "LinearFrame byteCount mismatch: \(src.byteCount)")
            src[0] = RGB(0.25, 0.5, 0.75)
            src[10] = RGB(0.9, 0.1, 0.3)

            let frozen = try! src.snapshot()
            // Mutate original frame in place (simulating downstream hook.filmBand)
            src[0] = RGB(1.0, 0.0, 0.0)
            src[10] = RGB(0.0, 1.0, 0.0)
            check(frozen[0] == RGB(0.25, 0.5, 0.75), "FrozenLinearFrame must remain immutable after source mutation")
            check(frozen[10] == RGB(0.9, 0.1, 0.3), "FrozenLinearFrame pixel 10 mutated unexpectedly")

            // Checkout mutable copy and mutate it; frozen snapshot must still be untouched
            let copy = try! frozen.makeMutableCopy()
            check(copy[0] == RGB(0.25, 0.5, 0.75), "makeMutableCopy should preserve exact pixel values")
            copy[0] = RGB(0.0, 0.0, 1.0)
            check(frozen[0] == RGB(0.25, 0.5, 0.75), "Mutating copy must not affect FrozenLinearFrame")
        }

        // 5. PR 2: PipelineStageCache default budgets, RAW vs DisplayRGB domain separation, LRU eviction & oversized skip
        do {
            check(PipelineStageCache.defaultBudgetBytes(isLiveContainer: true) == 24 * 1024 * 1024, "LiveContainer budget should be 24 MiB")
            check(PipelineStageCache.defaultBudgetBytes(isLiveContainer: false) == 48 * 1024 * 1024, "Standard budget should be 48 MiB")

            // Use a tight 20 KiB budget to exercise evict-before-insert and oversized rejection deterministically.
            let cache = PipelineStageCache.shared
            cache.resetForTesting(budgetBytes: 20_000)
            let epoch = cache.currentEpoch

            // 32 x 32 x 12 = 12,288 bytes (fits once, two entries exceed 20,000 bytes)
            let f1 = try! LinearFrame(32, 32)
            f1[0] = RGB(0.2, 0.4, 0.6)
            let keyRaw = StageCacheKey(stage: .stage1PreFilm, signature: "photoA|raw1")
            check(cache.store(key: keyRaw, payload: .rawLinear(try! f1.snapshot()), expectedEpoch: epoch), "RAW Stage 1 should store")

            // DisplayRGB encoded payload (16 x 16 x 4 = 1,024 bytes) coexists within 20 KiB
            let dispBytes = Data(repeating: 0xAB, count: 16 * 16 * 4)
            let dispPayload = FrozenPixelData(width: 16, height: 16, is16: false, bytesPerPixel: 4, data: dispBytes)
            let keyDisp = StageCacheKey(stage: .stage1PreFilm, signature: "photoA|raw0")
            check(cache.store(key: keyDisp, payload: .displayEncoded(dispPayload), expectedEpoch: epoch), "DisplayRGB Stage 1 should store")

            // Verify domain-tagged checkouts
            if let hit = cache.checkout(key: keyRaw) {
                if case .rawLinear(let snap) = hit.payload {
                    check(snap[0] == RGB(0.2, 0.4, 0.6), "RAW payload pixel mismatch")
                } else {
                    check(false, "Expected .rawLinear payload")
                }
                hit.lease.release()
            } else {
                check(false, "Expected RAW Stage 1 hit")
            }

            if let hit = cache.checkout(key: keyDisp) {
                if case .displayEncoded(let px) = hit.payload {
                    check(px.data.count == 1024 && px.data[0] == 0xAB && !px.is16, "DisplayRGB payload mismatch")
                } else {
                    check(false, "Expected .displayEncoded payload")
                }
                hit.lease.release()
            } else {
                check(false, "Expected DisplayRGB Stage 1 hit")
            }

            // Insert a second 12,288-byte frame: must evict LRU (keyRaw) before inserting so resident <= 20,000
            let f2 = try! LinearFrame(32, 32)
            f2[0] = RGB(0.8, 0.7, 0.6)
            let keyS3 = StageCacheKey(stage: .stage3PreOutput, signature: "photoA|s3")
            check(cache.store(key: keyS3, payload: .postFilmEncoded(try! f2.snapshot()), expectedEpoch: epoch), "Stage 3 should evict LRU and store")
            let st = cache.stats()
            check(st.bytes == 12_288 + 1_024, "Resident bytes after LRU eviction should be 13312, got \(st.bytes)")
            check(st.evictionCount >= 1, "Expected at least 1 LRU eviction")
            check(cache.checkout(key: keyRaw) == nil, "LRU entry keyRaw should have been evicted")

            // Oversized frame (64 x 64 x 12 = 49,152 > 20,000) must be rejected without evicting existing entries
            let big = try! LinearFrame(64, 64)
            let keyBig = StageCacheKey(stage: .stage3PreOutput, signature: "photoA|big")
            check(!cache.store(key: keyBig, payload: .postFilmEncoded(try! big.snapshot()), expectedEpoch: epoch), "Oversized frame must be rejected")
            check(cache.stats().bytes == 12_288 + 1_024, "Oversized rejection must not evict resident entries")
        }

        // 6. PR 2: StageInFlightLease tracking across concurrent eviction + epoch stale-write guard + memory warning
        do {
            let cache = PipelineStageCache.shared
            cache.resetForTesting(budgetBytes: 32_000)
            let epoch1 = cache.currentEpoch

            let f = try! LinearFrame(32, 32) // 12,288 bytes
            let key = StageCacheKey(stage: .stage2PostFilm, signature: "photoB|s2")
            check(cache.store(key: key, payload: .postFilmEncoded(try! f.snapshot()), expectedEpoch: epoch1), "Store should succeed")

            let checkedOut = cache.checkout(key: key)
            check(checkedOut != nil, "Checkout should hit")
            // P1-5: resident checked-out entry must NOT be double-counted in inFlightBytes / peakBytes
            check(cache.stats().inFlightBytes == 0, "Resident checked-out entry should not double-count inFlightBytes, got \(cache.stats().inFlightBytes)")
            check(cache.stats().peakBytes == 12_288, "peakBytes should stay 12,288 while entry is resident, got \(cache.stats().peakBytes)")

            // Invalidate while lease is still held: resident drops to 0, evicted-in-flight becomes 12,288
            cache.invalidateAll()
            check(cache.stats().bytes == 0, "invalidateAll should drop resident bytes to 0")
            check(cache.stats().inFlightBytes == 12_288, "Evicted-in-flight lease must remain tracked after eviction, got \(cache.stats().inFlightBytes)")
            check(cache.stats().peakBytes == 12_288, "peakBytes should remain 12,288 across eviction, got \(cache.stats().peakBytes)")

            // Stale write with old epoch1 must be rejected
            check(!cache.store(key: key, payload: .postFilmEncoded(try! f.snapshot()), expectedEpoch: epoch1), "Stale epoch write must be rejected")

            // Releasing lease drops inFlightBytes back to 0
            checkedOut?.lease.release()
            check(cache.stats().inFlightBytes == 0, "Releasing lease should clear inFlightBytes")

            // Memory warning: immediate 0 MiB purge + pause rejecting new writes even with current epoch
            let epoch2 = cache.currentEpoch
            check(cache.store(key: key, payload: .postFilmEncoded(try! f.snapshot()), expectedEpoch: epoch2), "Store with fresh epoch should succeed")
            cache.handleMemoryWarning(pauseSeconds: 10.0)
            check(cache.activeBudgetBytes == 0, "activeBudgetBytes should be 0 during memory warning pause")
            check(cache.stats().bytes == 0, "handleMemoryWarning must immediately clear resident entries")
            let epoch3 = cache.currentEpoch
            check(!cache.store(key: key, payload: .postFilmEncoded(try! f.snapshot()), expectedEpoch: epoch3), "Writes during memory warning pause must be rejected")

            // Telemetry mirror must match cache stats
            check(RenderTelemetry.shared.snapshot().stageCache == cache.stats(), "RenderTelemetry stageCache mirror mismatch")
        }

        // 7. PR 2.1 (P0-3): Three-phase reserve -> allocate -> commit, RAII cancel/deinit, and mid-reservation memory warning
        do {
            let cache = PipelineStageCache.shared
            cache.resetForTesting(budgetBytes: 20_000)
            let epoch = cache.currentEpoch

            // Seed one 12,288-byte entry
            let f1 = try! LinearFrame(32, 32)
            let key1 = StageCacheKey(stage: .stage1PreFilm, signature: "photoC|s1")
            check(cache.store(key: key1, payload: .rawLinear(try! f1.snapshot()), expectedEpoch: epoch), "Seed entry should store")
            check(cache.stats().bytes == 12_288, "Seed bytes should be 12,288")

            // Reserve 12,288 bytes for key2: must evict key1 DURING reserve() BEFORE allocating f2.snapshot()
            let key2 = StageCacheKey(stage: .stage3PreOutput, signature: "photoC|s3")
            let res2 = cache.reserve(key: key2, byteCount: 12_288, expectedEpoch: epoch)
            check(res2 != nil, "reserve() should succeed after evicting LRU")
            check(cache.stats().bytes == 0, "LRU entry key1 must be evicted during reserve(), got bytes=\(cache.stats().bytes)")
            check(cache.stats().inFlightBytes == 12_288, "reservedBytes must appear in inFlightBytes during reservation, got \(cache.stats().inFlightBytes)")
            check(cache.checkout(key: key1) == nil, "key1 must already be gone before snapshot allocation")

            let f2 = try! LinearFrame(32, 32)
            check(cache.commit(res2!, payload: .postFilmEncoded(try! f2.snapshot())), "commit() should succeed")
            check(cache.stats().bytes == 12_288, "Committed entry should move to residentBytes")
            check(cache.stats().inFlightBytes == 0, "reservedBytes should drop to 0 after commit")

            // RAII cancellation: explicit cancel() and deinit without commit() must both release reservedBytes
            let key3 = StageCacheKey(stage: .stage2PostFilm, signature: "photoC|s2-cancel")
            if let res3 = cache.reserve(key: key3, byteCount: 4_096, expectedEpoch: epoch) {
                check(cache.stats().inFlightBytes == 4_096, "Explicit cancel test should show 4,096 reserved")
                res3.cancel()
                check(cache.stats().inFlightBytes == 0, "Explicit cancel() must release reservedBytes")
            } else {
                check(false, "Expected 4,096-byte reservation to succeed")
            }

            do {
                let key4 = StageCacheKey(stage: .stage2PostFilm, signature: "photoC|s2-deinit")
                let res4 = cache.reserve(key: key4, byteCount: 4_096, expectedEpoch: epoch)
                check(res4 != nil, "Expected RAII deinit reservation to succeed")
                check(cache.stats().inFlightBytes == 4_096, "RAII deinit test should show 4,096 reserved")
                _ = res4
            }
            check(cache.stats().inFlightBytes == 0, "RAII deinit must release reservedBytes cleanly")

            // Memory warning between reserve() and commit(): commit() must return false and leave 0 bytes
            let key5 = StageCacheKey(stage: .stage3PreOutput, signature: "photoC|s3-mw")
            let res5 = cache.reserve(key: key5, byteCount: 4_096, expectedEpoch: epoch)
            check(res5 != nil, "Expected pre-warning reservation to succeed")
            cache.handleMemoryWarning(pauseSeconds: 10.0)
            let f5 = try! LinearFrame(16, 16)
            check(!cache.commit(res5!, payload: .postFilmEncoded(try! f5.snapshot())), "commit() after memory warning must return false")
            check(cache.stats().bytes == 0, "Resident bytes must remain 0 after memory warning")
            check(cache.stats().inFlightBytes == 0, "inFlightBytes must return to 0 after rejected commit")
        }

        // 8. PR 2.1.1 (B1 + B2): Strict accounted budget with pinned leases, payload size guard, cross-cache guard & multi-reservation
        do {
            let cache = PipelineStageCache(budgetBytes: 12_288)
            let epoch = cache.currentEpoch

            // 8a. One-frame budget (12,288 B): store one frame, checkout twice, attempt second full-frame reserve -> MUST reject
            let f1 = try! LinearFrame(32, 32) // 12,288 bytes
            let k1 = StageCacheKey(stage: .stage1PreFilm, signature: "b1|k1")
            let k2 = StageCacheKey(stage: .stage3PreOutput, signature: "b1|k2")
            check(cache.store(key: k1, payload: .rawLinear(try! f1.snapshot()), expectedEpoch: epoch), "Initial 1-frame store should succeed")

            let lease1 = cache.checkout(key: k1)
            let lease2 = cache.checkout(key: k1)
            check(lease1 != nil && lease2 != nil, "Double checkout on resident entry should succeed")
            check(cache.stats().bytes == 12_288 && cache.stats().inFlightBytes == 0 && cache.stats().peakBytes == 12_288,
                  "Double checkout must not double-count resident entry")

            // While leases hold k1, a second full-frame reservation must be rejected AND k1 must stay resident
            check(cache.reserve(key: k2, byteCount: 12_288, expectedEpoch: epoch) == nil,
                  "Must reject full-frame reservation when pinned leases exhaust budget")
            check(cache.stats().bytes == 12_288 && cache.stats().inFlightBytes == 0 && cache.stats().peakBytes == 12_288,
                  "Rejected reservation must not evict pinned entry or exceed budget peak")

            // Evict k1 via invalidateAll while both leases are held: bytes=0, inFlight=12,288
            cache.invalidateAll()
            let epoch2 = cache.currentEpoch
            check(cache.stats().bytes == 0 && cache.stats().inFlightBytes == 12_288 && cache.stats().peakBytes == 12_288,
                  "Evicted double-leased entry should count once in inFlightBytes")

            // Releasing first lease leaves second lease still pinning 12,288 bytes -> still reject
            lease1?.lease.release()
            check(cache.stats().inFlightBytes == 12_288, "Releasing 1 of 2 leases must keep inFlightBytes at 12,288")
            check(cache.reserve(key: k2, byteCount: 12_288, expectedEpoch: epoch2) == nil,
                  "Must still reject reservation while evicted-in-flight lease holds budget")

            // Releasing last lease frees budget -> reservation & commit now succeed without exceeding peak 12,288
            lease2?.lease.release()
            check(cache.stats().inFlightBytes == 0, "Releasing final lease must clear inFlightBytes")
            if let res2 = cache.reserve(key: k2, byteCount: 12_288, expectedEpoch: epoch2) {
                let f2 = try! LinearFrame(32, 32)
                check(cache.commit(res2, payload: .postFilmEncoded(try! f2.snapshot())), "Commit after leases released should succeed")
                // Double commit on same reservation must return false
                check(!cache.commit(res2, payload: .postFilmEncoded(try! f2.snapshot())), "Duplicate commit on consumed reservation must fail")
            } else {
                check(false, "Expected reservation to succeed after all leases released")
            }
            check(cache.stats().peakBytes == 12_288, "Peak must never exceed 12,288 budget, got \(cache.stats().peakBytes)")

            // 8b. Undersized reservation (1 byte) committing full 12,288-byte payload -> MUST reject and release reservedBytes
            let cacheSmall = PipelineStageCache(budgetBytes: 20_000)
            let epS = cacheSmall.currentEpoch
            if let tinyRes = cacheSmall.reserve(key: k1, byteCount: 1, expectedEpoch: epS) {
                check(cacheSmall.stats().inFlightBytes == 1, "1-byte reservation should be tracked")
                let fBig = try! LinearFrame(32, 32) // 12,288 bytes
                check(!cacheSmall.commit(tinyRes, payload: .postFilmEncoded(try! fBig.snapshot())),
                      "Oversized payload commit against 1-byte reservation must be rejected")
                check(cacheSmall.stats().bytes == 0 && cacheSmall.stats().inFlightBytes == 0,
                      "Rejected oversized commit must release reservedBytes cleanly")
            } else {
                check(false, "1-byte reservation should succeed")
            }

            // 8c. Cross-cache commit (reservation from cacheA passed to cacheB) -> MUST reject without corrupting either cache
            let cacheA = PipelineStageCache(budgetBytes: 20_000)
            let cacheB = PipelineStageCache(budgetBytes: 20_000)
            let epA = cacheA.currentEpoch
            if let resA = cacheA.reserve(key: k1, byteCount: 12_288, expectedEpoch: epA) {
                let fCross = try! LinearFrame(32, 32)
                check(!cacheB.commit(resA, payload: .postFilmEncoded(try! fCross.snapshot())),
                      "Cross-cache commit must be rejected")
                check(cacheA.stats().bytes == 0 && cacheA.stats().inFlightBytes == 0,
                      "Cross-cache rejection must cleanly cancel reservation on owning cacheA")
                check(cacheB.stats().bytes == 0 && cacheB.stats().inFlightBytes == 0,
                      "Cross-cache rejection must leave cacheB untouched")
            } else {
                check(false, "Expected cacheA reservation to succeed")
            }

            // 8d. Multiple concurrent reservations must never exceed total budget
            let cacheMulti = PipelineStageCache(budgetBytes: 20_000)
            let epM = cacheMulti.currentEpoch
            let r1 = cacheMulti.reserve(key: StageCacheKey(stage: .stage1PreFilm, signature: "m1"), byteCount: 10_000, expectedEpoch: epM)
            let r2 = cacheMulti.reserve(key: StageCacheKey(stage: .stage2PostFilm, signature: "m2"), byteCount: 10_000, expectedEpoch: epM)
            let r3 = cacheMulti.reserve(key: StageCacheKey(stage: .stage3PreOutput, signature: "m3"), byteCount: 1, expectedEpoch: epM)
            check(r1 != nil && r2 != nil, "Two 10,000-byte reservations should fit in 20,000 budget")
            check(r3 == nil, "Third 1-byte reservation must be rejected when budget is full")
            check(cacheMulti.stats().inFlightBytes == 20_000 && cacheMulti.stats().peakBytes == 20_000,
                  "Concurrent reservations must never exceed 20,000 budget")
            r1?.cancel()
            r2?.cancel()
            check(cacheMulti.stats().inFlightBytes == 0, "Cancelling concurrent reservations must clear inFlightBytes")
        }

        // 9. PR 3: Stage 0 PreFilmKey isolation (filmID/strength/lightOn/colorOn/dev/pipeline/indigo) & preFilmRgb16 shared budget
        do {
            let pid = UUID()
            let ctx = StageSourceContext(
                photoID: pid,
                sourceRevision: 3,
                indigoModeVersion: 1,
                indigoModeRaw: "linear",
                quality: .settled
            )
            func makeKey(
                source: StageSourceContext = ctx,
                pipelineID: String = "cameraRaw",
                inputToken: String = "raw.bin",
                filmID: String = "kodak_portra_400",
                strength: Int = 80,
                lightOn: Bool = true,
                exposure: Double = 0.25,
                contrast: Int = 10,
                colorOn: Bool = true,
                temperature: Int = 5
            ) -> PreFilmKey {
                PreFilmKey(
                    source: source,
                    width: 64,
                    height: 32,
                    pipelineID: pipelineID,
                    inputToken: inputToken,
                    isFloat: false,
                    is16: true,
                    bytesPerPixel: 6,
                    cacheBacked: true,
                    filmID: filmID,
                    strength: strength,
                    lightOn: lightOn,
                    exposure: exposure,
                    brightness: 0,
                    contrast: contrast,
                    highlights: 0,
                    shadows: 0,
                    whites: 0,
                    blacks: 0,
                    curve: 0,
                    colorOn: colorOn,
                    temperature: temperature,
                    tint: 0,
                    hue: 0,
                    saturation: 0,
                    vibrance: 0
                )
            }

            let base = makeKey()
            check(base.cacheKey.stage == .stage0PreFilm, "PreFilmKey stage must be .stage0PreFilm")

            // Sensitivity to filmID, strength, development sliders, pipelineID, inputToken, and indigoModeVersion
            check(makeKey(filmID: "fuji_pro400h").cacheKey != base.cacheKey, "Different filmID must produce distinct PreFilmKey")
            check(makeKey(strength: 0).cacheKey != base.cacheKey, "strength == 0 must produce distinct PreFilmKey")
            check(makeKey(exposure: 0.5).cacheKey != base.cacheKey, "Exposure change must invalidate PreFilmKey")
            check(makeKey(temperature: -5).cacheKey != base.cacheKey, "Temperature change must invalidate PreFilmKey")
            check(makeKey(pipelineID: "linearRaw").cacheKey != base.cacheKey, "Pipeline route change must invalidate PreFilmKey")
            check(makeKey(inputToken: "raw2.bin").cacheKey != base.cacheKey, "Input token change must invalidate PreFilmKey")
            let ctxIndigo2 = StageSourceContext(photoID: pid, sourceRevision: 3, indigoModeVersion: 2, indigoModeRaw: "linear", quality: .settled)
            check(makeKey(source: ctxIndigo2).cacheKey != base.cacheKey, "indigoModeVersion bump must invalidate PreFilmKey")

            // Normalization when lightOn/colorOn are disabled (matches Renderer.prepare)
            let lightOffA = makeKey(lightOn: false, exposure: 1.5, contrast: 40)
            let lightOffB = makeKey(lightOn: false, exposure: -0.5, contrast: -20)
            check(lightOffA.cacheKey == lightOffB.cacheKey, "Disabled lightOn must normalize light parameters identically")
            let colorOffA = makeKey(colorOn: false, temperature: 30)
            let colorOffB = makeKey(colorOn: false, temperature: -30)
            check(colorOffA.cacheKey == colorOffB.cacheKey, "Disabled colorOn must normalize color parameters identically")

            // Negative zero exposure normalization
            check(makeKey(exposure: -0.0).cacheKey == makeKey(exposure: 0.0).cacheKey, "-0.0 and +0.0 exposure must normalize identically")

            // Stage 0 preFilmRgb16 payload shares PipelineStageCache strict budget & lease tracking
            let s0Cache = PipelineStageCache(budgetBytes: 20_000)
            let ep = s0Cache.currentEpoch
            let byteCount = 64 * 32 * 6 // 12,288 bytes
            let res = s0Cache.reserve(key: base.cacheKey, byteCount: byteCount, expectedEpoch: ep)
            check(res != nil, "Stage 0 reserve should succeed within 20,000 budget")
            let s0Data = Data(repeating: 0x5A, count: byteCount)
            let payload = FrozenPixelData(width: 64, height: 32, is16: true, bytesPerPixel: 6, data: s0Data)
            check(s0Cache.commit(res!, payload: .preFilmRgb16(payload)), "Stage 0 preFilmRgb16 commit should succeed")
            if let hit = s0Cache.checkout(key: base.cacheKey) {
                if case .preFilmRgb16(let px) = hit.payload {
                    check(px.width == 64 && px.height == 32 && px.bytesPerPixel == 6 && px.data.count == byteCount && px.data[0] == 0x5A,
                          "Stage 0 preFilmRgb16 checkout payload mismatch")
                } else {
                    check(false, "Expected .preFilmRgb16 payload")
                }
                // While Stage 0 lease is held, a 12,288-byte Stage 1 reservation cannot exceed 20,000 budget
                let s1Key = StageCacheKey(stage: .stage1PreFilm, signature: "s0-budget-guard")
                check(s0Cache.reserve(key: s1Key, byteCount: 12_288, expectedEpoch: ep) == nil,
                      "Pinned Stage 0 lease must enforce shared budget against Stage 1")
                hit.lease.release()
                // After releasing Stage 0 lease, Stage 1 reservation evicts Stage 0 and succeeds
                let s1Res = s0Cache.reserve(key: s1Key, byteCount: 12_288, expectedEpoch: ep)
                check(s1Res != nil, "Stage 1 reservation should succeed after Stage 0 lease release")
                check(s0Cache.checkout(key: base.cacheKey) == nil, "Stage 0 entry should be evicted by LRU on Stage 1 reserve")
                s1Res?.cancel()
            } else {
                check(false, "Expected Stage 0 hit")
            }
        }

        if failures > 0 {
            fputs("AltRaw pipeline regression FAILED (\(failures) failures)\n", stderr)
            exit(1)
        }
        print("AltRaw pipeline regression PASSED (PR 0 + PR 1 + PR 2 + PR 2.1.1 + PR 3 checks)")
    }
}
