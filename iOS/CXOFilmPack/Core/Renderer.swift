import Foundation
import Metal
import os.signpost
import CxoShared
#if canImport(UIKit)
import UIKit
#endif

// Instruments records only stage names and pixel counts. No image identifiers.
private let rawTrace = OSLog(subsystem: "dev.cxo.filmpack", category: .pointsOfInterest)

enum Renderer {
    /// Resolves grain ID using the same rule as Kotlin `Renderer.prepare` (used by Phase 4 cache keys).
    static func resolvedGrainID(runtime: FilmRuntime, film: FilmEntry?, look: Look) -> String {
        var grainID = look.grainID
        if look.grainOn, grainID.isEmpty, let film, !runtime.grainIdentifiers.contains(film.token) {
            grainID = runtime.grainIdentifiers.first ?? ""
        }
        return grainID
    }

    /// Builds the (immutable) Kotlin render plan for one photograph. Must run on the render worker.
    static func prepare(runtime: FilmRuntime, source: PixelBuffer, film: FilmEntry?, look rawLook: Look, preview: Bool = false, ticket: RenderTicket? = nil) throws -> RenderJob {
        var look = rawLook
        if !look.lightOn { look.resetLight() }
        if !look.colorOn { look.resetColor() }
        if !look.edgeOn { look.edgeID = "" }
        let grainID = resolvedGrainID(runtime: runtime, film: film, look: look)
        let grain = try IosBridgeKt.makeGrainSettings(
            enabled: film != nil && look.grainOn && runtime.grainAvailable, identifier: grainID,
            intensity: Int32(look.grainIntensity), format: Int32(look.grainFormat),
            manualSize: look.grainSize, seed: look.grainSeed)
        let post = try IosBridgeKt.makePostSettings(
            exposureEv: look.exposure, brightness: Int32(look.brightness), contrast: Int32(look.contrast),
            temperature: Int32(look.temperature), tint: Int32(look.tint), hue: Int32(look.hue),
            saturation: Int32(look.saturation), vibrance: Int32(look.vibrance),
            highlights: Int32(look.highlights), shadows: Int32(look.shadows),
            whites: Int32(look.whites), blacks: Int32(look.blacks), curve: Int32(look.curve),
            edgeId: look.edgeID, edgeIntensity: Int32(look.edgeIntensity),
            edgePosition: Int32(look.edgePosition), edgeSeed: look.edgeSeed)
        if ticket?.isCancelled == true { throw HookError.cancelled }
        if preview && (source.cameraRaw != nil || source.linearRaw != nil) {
            IosBridgeKt.prepareRawPreviewLut(post: post)
            if ticket?.isCancelled == true { throw HookError.cancelled }
        }
        let root = runtime.assetsRoot
        return try runtime.engineLock.withLock {
            switch source.engineInputRoute {
            case .cameraRaw:
                guard let raw = source.cameraRaw else { throw AppError.message("缺少相机 RAW 源") }
                return try IosBridgeKt.prepareRawJob(
                    engine: runtime.engine, path: raw.cacheURL.path, fullW: Int32(raw.width), fullH: Int32(raw.height),
                    model: raw.model, make: raw.make, rawBps: raw.rawBps, maximumAfterProcess: raw.maximumAfterProcess,
                    camMul0: raw.camMul[0], camMul1: raw.camMul[1], camMul2: raw.camMul[2], camMul3: raw.camMul[3],
                    width: Int32(source.width), height: Int32(source.height), film: film?.choice,
                    intensity: Int32(look.strength), grain: grain, post: post,
                    preview: preview, cancelled: { KotlinBoolean(bool: ticket?.isCancelled ?? false) },
                    loadTexture: { path in TextureLoader.load(path: path, root: root) })
            case .linearRaw:
                guard let lin = source.linearRaw else { throw AppError.message("缺少线性 RAW 元数据") }
                return try IosBridgeKt.prepareLinearRawJob(
                    engine: runtime.engine, sourceId: lin.sourceId,
                    width: Int32(source.width), height: Int32(source.height),
                    temperatureKelvin: lin.temperatureKelvin, exposureBiasEv: lin.exposureBiasEv,
                    decoderRecoveryEv: lin.decoderRecoveryEv, sampleRgbaFloat: lin.sampleRgbaFloat, sampleWidth: Int32(lin.sampleWidth), sampleHeight: Int32(lin.sampleHeight),
                    film: film?.choice, intensity: Int32(look.strength), grain: grain, post: post,
                    loadTexture: { path in TextureLoader.load(path: path, root: root) })
            case .displayRGB:
                guard let film else { throw AppError.message("缺少胶片") }
                return try IosBridgeKt.prepareJob(
                    engine: runtime.engine, width: Int32(source.width), height: Int32(source.height), film: film.choice,
                    intensity: Int32(look.strength), grain: grain, post: post,
                    loadTexture: { path in TextureLoader.load(path: path, root: root) })
            }
        }
    }
}

// MARK: - Render queue
//
// One worker, strictly serial job scheduler: work is cut into bands of rows ("steps"); after every step
// the scheduler picks the most urgent pending job, so a preview can interleave with a long export
// without ever competing for Metal slots.
//
//   priority:  preview (0)  >  strip (1)  >  film thumbnail (2)  >  export (3)
//   key:       a new job with the same key supersedes the older one (latest-wins, e.g. slider drags)
//   cancel:    cancelling the awaiting Task drops the job at the next step boundary after draining GPU slots

enum JobPriority: Int { case preview = 0, strip = 1, thumbnail = 2, export = 3 }

final class RenderTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var prepared = false
    func finishPreparation() { lock.lock(); prepared = true; lock.unlock() }
    func cancelPreparation() {
        lock.lock(); defer { lock.unlock() }
        if !prepared { flag = true }
    }
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

final class QueuedJob: @unchecked Sendable {
    let priority: JobPriority
    let key: String?
    let ticket: RenderTicket
    var seq = 0
    var options: PhotoOptions?

    private let runtime: FilmRuntime
    private let film: FilmEntry?
    private let look: Look
    private let stageContext: StageSourceContext?
    private let input: () throws -> PixelBuffer
    private let completion: (Result<PixelBuffer?, Error>) -> Void

    // Worker-thread state
    private(set) var hasStarted = false
    private var source: PixelBuffer?
    private var plan: RenderJob?
    private var out = Data()
    private var nextRow = 0
    private var chunk = 16
    private var packed: Data?
    private var gpu: MetalOutput?
    private var parameters: MTLBuffer?
    private var parametersPooled = false
    private var grainBuffer: MTLBuffer?
    private var grainPooled = false

    // PR 3: Preview-only Stage 0 (`preFilm` 6-byte/px RGB16) cache state.
    private var preFilmHitData: FrozenPixelData?
    private var preFilmHitLease: StageInFlightLease?
    private var preFilmReservation: StageStoreReservation?
    private var preFilmStaging: Data?
    private var preFilmNextCaptureRow = 0

    // Phase 1 execution mode tracking (exactly 1 outcome recorded per rendered job).
    private var startedOnGPU = false
    private var fellBackToCPU = false
    private var recordedExecutionMode = false
    private var verifiedFirstTile = false

    // Phase 6 cross-step continuous pipeline state
    private var activeSlot: Int? = nil

    private var jobID: ObjectIdentifier { ObjectIdentifier(self) }

    init(priority: JobPriority, key: String?, ticket: RenderTicket, runtime: FilmRuntime, film: FilmEntry?, look: Look,
         stageContext: StageSourceContext? = nil,
         input: @escaping () throws -> PixelBuffer, completion: @escaping (Result<PixelBuffer?, Error>) -> Void) {
        self.priority = priority; self.key = key; self.ticket = ticket
        self.runtime = runtime; self.film = film; self.look = look
        self.stageContext = stageContext
        self.input = input; self.completion = completion
    }

    func start() throws {
        hasStarted = true
        let traceID = OSSignpostID(log: rawTrace, object: self)
        let src: PixelBuffer
        do {
            os_signpost(.begin, log: rawTrace, name: "Load pixels", signpostID: traceID)
            defer { os_signpost(.end, log: rawTrace, name: "Load pixels", signpostID: traceID) }
            src = try input()
        }
        if let options, options.enabled(camera: src.supportsAIDenoise, interactive: priority != .export) {
            source = try PhotoBackend.render(src, runtime, film, look, options, priority != .export, ticket)
            return
        }
        source = src
        if film == nil && src.cameraRaw == nil && src.linearRaw == nil { return }
        os_signpost(.begin, log: rawTrace, name: "Prepare render", signpostID: traceID)
        defer { os_signpost(.end, log: rawTrace, name: "Prepare render", signpostID: traceID) }
        plan = try Renderer.prepare(runtime: runtime, source: src, film: film, look: look, preview: priority != .export, ticket: ticket)
        ticket.finishPreparation()
        if src.cacheBacked, let raw = src.cameraRaw {
            let data = try Data(contentsOf: raw.cacheURL, options: .alwaysMapped)
            guard data.count == src.width * src.height * 6 else { throw AppError.message("RAW 缓存尺寸不符") }
            packed = data
        }
        let rawInput = src.cameraRaw != nil || src.linearRaw != nil
        if let plan {
            attemptMetalSetup(src: src, rawInput: rawInput, plan: plan, traceID: traceID)
        }
        setupPreFilmStageCache(src: src)
        if rawInput || gpu != nil { chunk = max(1, min(128, MetalOutput.limit / src.width)) }
        let outputBytes = src.width * src.height * 4
        if priority == .export, let bitmap = PixelBuffer.fileBackedBitmap(count: outputBytes) {
            out = bitmap
        } else {
            out = Data(count: outputBytes)
        }
    }

    private func setupPreFilmStageCache(src: PixelBuffer) {
        guard priority == .preview,
              RenderPerfConfig.enableStageCache,
              let ctx = stageContext,
              gpu != nil,
              parameters != nil,
              src.width > 0,
              src.height > 0
        else { return }
        let (pixelCount, pxOverflow) = src.width.multipliedReportingOverflow(by: src.height)
        guard !pxOverflow else { return }
        let (expectedBytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 6)
        guard !byteOverflow, expectedBytes > 0 else { return }

        let pipelineID: String
        let inputToken: String
        switch src.engineInputRoute {
        case .cameraRaw:
            pipelineID = "cameraRaw"
            inputToken = src.cameraRaw?.cacheURL.lastPathComponent ?? ""
        case .linearRaw:
            pipelineID = "linearRaw"
            inputToken = src.linearRaw?.sourceId ?? ""
        case .displayRGB:
            pipelineID = "displayRGB"
            inputToken = ""
        }
        let key = PreFilmKey(
            source: ctx,
            width: src.width,
            height: src.height,
            pipelineID: pipelineID,
            inputToken: inputToken,
            isFloat: src.isFloat,
            is16: src.is16,
            bytesPerPixel: src.bytesPerPixel,
            cacheBacked: src.cacheBacked,
            filmID: film?.id ?? "",
            strength: look.strength,
            lightOn: look.lightOn,
            exposure: Double(look.exposure),
            brightness: look.brightness,
            contrast: look.contrast,
            highlights: look.highlights,
            shadows: look.shadows,
            whites: look.whites,
            blacks: look.blacks,
            curve: look.curve,
            colorOn: look.colorOn,
            temperature: look.temperature,
            tint: look.tint,
            hue: look.hue,
            saturation: look.saturation,
            vibrance: look.vibrance
        ).cacheKey

        if let hit = PipelineStageCache.shared.checkout(key: key) {
            if case .preFilmRgb16(let frozen) = hit.payload,
               frozen.width == src.width,
               frozen.height == src.height,
               frozen.bytesPerPixel == 6,
               frozen.data.count == expectedBytes {
                preFilmHitData = frozen
                preFilmHitLease = hit.lease
                return
            }
            hit.lease.release()
        }

        let epoch = PipelineStageCache.shared.currentEpoch
        if let reservation = PipelineStageCache.shared.reserve(key: key, byteCount: expectedBytes, expectedEpoch: epoch) {
            preFilmReservation = reservation
            preFilmStaging = Data(count: expectedBytes)
            preFilmNextCaptureRow = 0
        }
    }

    private func fillMetalPreFilmTile(
        plan: RenderJob, src: PixelBuffer, inputBase: UnsafeRawPointer, stride: Int,
        dest: UnsafeMutableRawPointer, top: Int, lines: Int
    ) throws {
        let rowBytes = src.width * 6
        let byteOffset = top * rowBytes
        let byteCount = lines * rowBytes
        if let cached = preFilmHitData, byteOffset + byteCount <= cached.data.count {
            cached.data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(dest, base.advanced(by: byteOffset), byteCount)
                }
            }
            return
        }
        try renderRawTileCPU(
            plan: plan, src: src, inputBase: inputBase, stride: stride,
            dest: dest, top: top, lines: lines, wide: false, film: true
        )
        if preFilmReservation != nil, preFilmStaging != nil {
            if top == preFilmNextCaptureRow {
                preFilmStaging?.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress, byteOffset + byteCount <= raw.count else { return }
                    memcpy(base.advanced(by: byteOffset), dest, byteCount)
                }
                preFilmNextCaptureRow = top + lines
            } else {
                cancelPreFilmStaging()
            }
        }
    }

    private func commitPreFilmCacheIfComplete() {
        guard !fellBackToCPU,
              !ticket.isCancelled,
              let src = source,
              let reservation = preFilmReservation,
              let staging = preFilmStaging,
              preFilmNextCaptureRow == src.height,
              staging.count == src.width * src.height * 6 else {
            cancelPreFilmStaging()
            return
        }
        preFilmReservation = nil
        preFilmStaging = nil
        preFilmNextCaptureRow = 0
        let payload = FrozenPixelData(width: src.width, height: src.height, is16: true, bytesPerPixel: 6, data: staging)
        PipelineStageCache.shared.commit(reservation, payload: .preFilmRgb16(payload))
    }

    private func cancelPreFilmStaging() {
        preFilmReservation?.cancel()
        preFilmReservation = nil
        preFilmStaging = nil
        preFilmNextCaptureRow = 0
    }

    private func releasePreFilmCache() {
        cancelPreFilmStaging()
        preFilmHitLease?.release()
        preFilmHitLease = nil
        preFilmHitData = nil
    }

    /// Phase 1: Full-coverage eligibility + initialization classification (zero silent returns).
    private func attemptMetalSetup(src: PixelBuffer, rawInput: Bool, plan: RenderJob, traceID: OSSignpostID) {
        if RenderPerfConfig.forceCPUOnly {
            RenderTelemetry.shared.recordIneligible(.forcedCPU)
            return
        }
        if src.width * src.height < 250_000 {
            RenderTelemetry.shared.recordIneligible(.smallImage)
            return
        }
        if !rawInput && src.isFloat {
            RenderTelemetry.shared.recordIneligible(.floatNonRaw)
            return
        }
        if !IosBridgeKt.canUseMetal(job: plan) {
            if look.edgeOn && !look.edgeID.isEmpty && look.edgeIntensity > 0 {
                RenderTelemetry.shared.recordIneligible(.edgeDefect)
            } else if !rawInput && look.strength == 0 {
                RenderTelemetry.shared.recordIneligible(.bypassCmm)
            } else if !rawInput {
                RenderTelemetry.shared.recordIneligible(.displayNoGpuTable)
            } else {
                RenderTelemetry.shared.recordIneligible(.canUseMetalFalse)
            }
            return
        }
        guard let device = MetalOutput.shared, device.available else {
            RenderTelemetry.shared.recordInitFailure(.metalUnavailable)
            return
        }
        do {
            try prepareMetal(device, plan, src: src)
        } catch {
            RenderTelemetry.shared.recordInitFailure(.prepareThrew)
            os_signpost(.event, log: rawTrace, name: "Metal setup fallback", signpostID: traceID)
        }
    }

    // Publish only a complete set of buffers. Any failure leaves the original
    // CPU plan intact, including its calibrated grain and film transform.
    private func prepareMetal(_ device: MetalOutput, _ job: RenderJob, src: PixelBuffer) throws {
        let width = src.width
        var filmTable: MTLBuffer?
        var filmPooled = false
        let size = try IosBridgeKt.rgbMetalSize(job: job)
        if size > 0 {
            let key = MetalBufferCache.rgbKey(source: src, filmID: film?.id, strength: look.strength, byteSize: size)
            if let cached = MetalBufferCache.shared.get(layer: .rgbLut, key: key) {
                filmTable = cached
                filmPooled = true
            } else {
                // Evict stale entries BEFORE allocating the new MTLBuffer to prevent transient 2x peaks.
                MetalBufferCache.shared.reserveQuotaBeforeAllocate(layer: .rgbLut, key: key, bytes: Int(size))
                guard let table = device.storage(size) else {
                    RenderTelemetry.shared.recordInitFailure(.rgbStorageAlloc)
                    return
                }
                try IosBridgeKt.doCopyRgbMetal(job: job, dest: table.contents(), capacity: size)
                guard device.acceptsRGB(table) else {
                    RenderTelemetry.shared.recordInitFailure(.rgbAcceptsFailed)
                    return
                }
                filmPooled = MetalBufferCache.shared.insert(layer: .rgbLut, key: key, buffer: table)
                filmTable = table
            }
        } else {
            let key = MetalBufferCache.hsvKey(source: src, filmID: film?.id, look: look)
            if let cached = MetalBufferCache.shared.get(layer: .hsvParams, key: key) {
                filmTable = cached
                filmPooled = true
            } else if let bytes = try IosBridgeKt.filmMetalParameters(job: job) {
                MetalBufferCache.shared.reserveQuotaBeforeAllocate(layer: .hsvParams, key: key, bytes: bytes.count)
                guard let table = device.parameters(bytes) else {
                    RenderTelemetry.shared.recordInitFailure(.hsvParamsFailed)
                    return
                }
                filmPooled = MetalBufferCache.shared.insert(layer: .hsvParams, key: key, buffer: table)
                filmTable = table
            }
        }

        let count = IosBridgeKt.grainMetalSize(job: job)
        var texture: MTLBuffer?
        var texPooled = false
        if count != 0 {
            let header = 260 * 4
            guard Int(count) > header else {
                RenderTelemetry.shared.recordInitFailure(.grainHeaderInvalid)
                return
            }
            let resolvedID = Renderer.resolvedGrainID(runtime: runtime, film: film, look: look)
            let grainKey = MetalBufferCache.grainKey(
                resolvedGrainID: resolvedID,
                intensity: look.grainIntensity,
                format: look.grainFormat,
                manualSize: look.grainSize,
                seed: look.grainSeed,
                width: width,
                height: src.height,
                filmToken: film?.token ?? "",
                byteSize: count
            )
            if let cached = MetalBufferCache.shared.get(layer: .grain, key: grainKey) {
                texture = cached
                texPooled = true
            } else {
                MetalBufferCache.shared.reserveQuotaBeforeAllocate(layer: .grain, key: grainKey, bytes: Int(count))
                guard let buffer = device.storage(count) else {
                    RenderTelemetry.shared.recordInitFailure(.grainStorageAlloc)
                    return
                }
                try IosBridgeKt.doCopyGrainMetal(job: job, dest: buffer.contents(), capacity: count)
                let g = buffer.contents().assumingMemoryBound(to: UInt32.self)
                guard g[1] > 0, g[1] <= g[0], Int(g[3]) == width,
                      Int(g[0]) <= (Int(count) - header) / 3 / Int(g[1]) else {
                    RenderTelemetry.shared.recordInitFailure(.grainHeaderInvalid)
                    return
                }
                // Single grain buffer > 16 MiB skips pool automatically inside MetalBufferCache.insert.
                texPooled = MetalBufferCache.shared.insert(layer: .grain, key: grainKey, buffer: buffer)
                texture = buffer
            }
        }

        if let filmTable {
            RenderTelemetry.shared.trackJobRetain(filmTable, isPooled: filmPooled)
        }
        if let texture {
            RenderTelemetry.shared.trackJobRetain(texture, isPooled: texPooled)
        }
        parameters = filmTable
        parametersPooled = filmPooled
        grainBuffer = texture
        grainPooled = texPooled
        gpu = device
        startedOnGPU = true
    }

    private func renderRawTileCPU(
        plan: RenderJob, src: PixelBuffer, inputBase: UnsafeRawPointer, stride: Int,
        dest: UnsafeMutableRawPointer, top: Int, lines: Int, wide: Bool = false, film: Bool = false
    ) throws {
        let pixels = src.width * lines
        try IosBridgeKt.rawTile(
            job: plan,
            input: UnsafeMutableRawPointer(mutating: inputBase.advanced(by: top * src.width * stride)),
            inputBytes: Int32(pixels * stride),
            channels: stride == 6 ? 3 : 4,
            linear: src.isFloat,
            top: Int32(top),
            rows: Int32(lines),
            wide: wide,
            preFilm: film,
            dest: dest,
            capacity: Int32(pixels * (film ? 6 : wide ? 12 : 4))
        )
    }

    private func verifyFirstTile(plan: RenderJob, src: PixelBuffer, bytes: Data, stride: Int, rows: Int) throws -> Bool {
        if verifiedFirstTile || (parameters == nil && grainBuffer == nil) {
            verifiedFirstTile = true
            return true
        }
        let w = src.width
        let lines = min(rows, max(1, 8192 / w))
        var cpu = Data(count: lines * w * 4)
        let matches = try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Bool in
            try out.withUnsafeBytes { (actualBuf: UnsafeRawBufferPointer) -> Bool in
                try cpu.withUnsafeMutableBytes { (ref: UnsafeMutableRawBufferPointer) -> Bool in
                    try renderRawTileCPU(plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                                         dest: ref.baseAddress!, top: 0, lines: lines)
                    let actual = actualBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<ref.count where abs(Int(ref[i]) - Int(actual[i])) > 1 {
                        return false
                    }
                    return true
                }
            }
        }
        if matches {
            verifiedFirstTile = true
        } else {
            RenderTelemetry.shared.recordFirstTileMismatch()
        }
        return matches
    }

    /// Fallback helper: safely drains all in-flight GPU slots for this job (discarding unverified/failed work),
    /// releases GPU buffers, and re-renders any uncopied rows cleanly on CPU with zero gaps or duplicates.
    private func fallbackToCPU(
        plan: RenderJob, src: PixelBuffer, bytes: Data, stride: Int,
        pendingRows: [(startRow: Int, rowCount: Int)], traceID: OSSignpostID
    ) throws {
        if let gpu {
            _ = gpu.drainAllDiscarding(for: jobID)
        }
        activeSlot = nil
        fellBackToCPU = true
        cancelPreFilmStaging()
        os_signpost(.event, log: rawTrace, name: "Metal CPU fallback", signpostID: traceID)
        releaseMetalBuffersOnly()
        let w = src.width
        try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            try out.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                for range in pendingRows where range.rowCount > 0 {
                    let dest = output.baseAddress!.advanced(by: range.startRow * w * 4)
                    try renderRawTileCPU(plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                                         dest: dest, top: range.startRow, lines: range.rowCount)
                }
            }
        }
    }

    /// Phase 6B Exit Path #3: High-priority preemption.
    /// Drains any in-flight GPU slot and copies its completed pixels directly into `self.out` (zero CoW!)
    /// BEFORE handing Metal to the preempting higher-priority job. Progress is preserved 100% seamlessly.
    func pauseForPreemption() {
        guard let gpu, let slot = activeSlot else { return }
        let result = gpu.drainSlot(slot, copyTo: &out)
        activeSlot = nil
        if !result.ok, let flight = result.flight {
            // Rewind nextRow to the failed flight's startRow and drop to CPU on resume.
            nextRow = min(nextRow, flight.startRow)
            fellBackToCPU = true
            cancelPreFilmStaging()
            releaseMetalBuffersOnly()
        }
    }

    /// Phase 6A Exit Paths #2 & #4: Cancellation or error teardown.
    /// Always waits for any in-flight GPU command belonging to this job BEFORE releasing buffers.
    func drainAndRelease() {
        if let gpu {
            _ = gpu.drainAllDiscarding(for: jobID)
        }
        activeSlot = nil
        releaseBuffers()
    }

    private func recordFinalExecutionModeIfNeeded() {
        guard !recordedExecutionMode, plan != nil else { return }
        recordedExecutionMode = true
        if startedOnGPU {
            RenderTelemetry.shared.recordExecutionMode(fellBackToCPU ? .gpuFallbackToCPU : .fullGPU)
        } else {
            RenderTelemetry.shared.recordExecutionMode(.fullCPU)
        }
    }

    /// Renders the next band of rows; returns true once the whole image is done.
    func step() throws -> Bool {
        guard let src = source, let plan else { return true }
        let w = src.width, h = src.height
        if activeSlot == nil && nextRow >= h {
            recordFinalExecutionModeIfNeeded()
            return true
        }
        if let gpu, !gpu.available {
            // Another job triggered a driver-level GPU failure while we were preempted.
            fellBackToCPU = true
            cancelPreFilmStaging()
            releaseMetalBuffersOnly()
        }
        if src.cameraRaw != nil || src.linearRaw != nil || gpu != nil {
            let bytes = packed ?? src.data
            let stride = packed == nil ? src.bytesPerPixel : 6
            let traceID = OSSignpostID(log: rawTrace, object: self)

            // Phase 6B: Cross-step continuous 2-slot Metal pipeline (for both .preview and .export).
            if let gpu, gpu.available, RenderPerfConfig.enableContinuousPipeline {
                return try stepContinuousMetal(gpu: gpu, plan: plan, src: src, bytes: bytes, stride: stride, traceID: traceID)
            }

            // Serial / single-step Metal path (also serves as permanent serial baseline when continuous pipeline is disabled).
            guard nextRow < h else {
                recordFinalExecutionModeIfNeeded()
                return true
            }
            let rows = min(chunk, h - nextRow)
            let n = w * rows
            let first = nextRow * w
            // Phase 2: lift priority == .export restriction so preview also benefits from double buffering when active.
            let allowDouble = (priority == .export || priority == .preview) && RenderPerfConfig.enableContinuousPipeline
            let extra = parameters != nil && allowDouble ? min(chunk, h - nextRow - rows) : 0
            guard bytes.count >= (first + n + w * extra) * stride else { throw AppError.message("RAW 数据不完整") }
            try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                try out.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    let dest = output.baseAddress!.advanced(by: first * 4)
                    func render(_ ptr: UnsafeMutableRawPointer, _ top: Int, _ lines: Int,
                                wide: Bool = false, film: Bool = false) throws {
                        try renderRawTileCPU(plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                                             dest: ptr, top: top, lines: lines, wide: wide, film: film)
                    }
                    if let gpu, gpu.available, n <= MetalOutput.limit {
                        os_signpost(.begin, log: rawTrace, name: "Metal render tile", signpostID: traceID,
                                    "pixels %d film %d grain %d", Int32(n + w * extra),
                                    Int32(parameters == nil ? 0 : 1), Int32(grainBuffer == nil ? 0 : 1))
                        defer { os_signpost(.end, log: rawTrace, name: "Metal render tile", signpostID: traceID) }
                        let ok: Bool
                        if let parameters {
                            ok = try gpu.shade(parameters, first: n, second: w * extra,
                                               grain: grainBuffer, origin: first, to: dest) { slot, ptr in
                                try fillMetalPreFilmTile(plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                                                         dest: ptr, top: nextRow + slot * rows, lines: slot == 0 ? rows : extra)
                            }
                        } else {
                            let tPrep = CFAbsoluteTimeGetCurrent()
                            try render(gpu.input.contents(), nextRow, rows, wide: true)
                            let prepSec = CFAbsoluteTimeGetCurrent() - tPrep
                            ok = gpu.convert(count: n, grain: grainBuffer, origin: first, to: dest, cpuPrepareSec: prepSec)
                        }
                        if ok {
                            if nextRow != 0 || (parameters == nil && grainBuffer == nil) { return }
                            let lines = min(rows, max(1, 8192 / w))
                            var cpu = Data(count: lines * w * 4)
                            let matches = try cpu.withUnsafeMutableBytes { (ref: UnsafeMutableRawBufferPointer) in
                                try render(ref.baseAddress!, 0, lines)
                                let actual = dest.assumingMemoryBound(to: UInt8.self)
                                for i in 0..<ref.count where abs(Int(ref[i]) - Int(actual[i])) > 1 { return false }
                                return true
                            }
                            if matches { return }
                            RenderTelemetry.shared.recordFirstTileMismatch()
                        }
                        fellBackToCPU = true
                        cancelPreFilmStaging()
                        os_signpost(.event, log: rawTrace, name: "Metal CPU fallback", signpostID: traceID)
                        releaseMetalBuffersOnly()
                    }
                    try render(dest, nextRow, rows)
                    if extra > 0 { try render(dest.advanced(by: n * 4), nextRow + rows, extra) }
                }
            }
            nextRow += rows + extra
            let done = nextRow >= h
            if done { recordFinalExecutionModeIfNeeded() }
            return done
        }

        // Phase 7: Display RGB CPU path (audited 100% thread-safe in Kotlin: FixedSrgbFilmPipeline /
        // FixedSrgbRgbFilmPipeline / PostProcessTransform.applyRgb16InPlace / NativeGrain8Patch /
        // FixedWideGamutToSrgb / EdgeDefects).
        let workers = auditedDisplayCpuWorkers(width: w, remainingRows: h - nextRow, src: src)
        if workers > 1 {
            try stepDisplayCPUParallel(plan: plan, src: src, workers: workers)
            let done = nextRow >= h
            if done { recordFinalExecutionModeIfNeeded() }
            return done
        }

        let rows = min(chunk, h - nextRow)
        let band = try renderDisplayBandCPU(plan: plan, src: src, top: nextRow, rows: rows)
        out.replaceSubrange((nextRow * w * 4)..<((nextRow + rows) * w * 4), with: band)
        nextRow += rows
        let done = nextRow >= h
        if done { recordFinalExecutionModeIfNeeded() }
        return done
    }

    /// Phase 6B: Cross-`step()` continuous 2-slot pipelining.
    /// Overlaps CPU tile preparation of slot (1 - active) with GPU execution of slot `active`
    /// across `step()` boundaries, eliminating per-2-tile GPU idle bubbles while preserving instant
    /// preemption at every `step()` boundary.
    private func stepContinuousMetal(
        gpu: MetalOutput, plan: RenderJob, src: PixelBuffer, bytes: Data, stride: Int, traceID: OSSignpostID
    ) throws -> Bool {
        let w = src.width, h = src.height
        let useFilm = parameters != nil

        func submitTile(into slot: Int, top: Int, rows: Int) throws -> Bool {
            let n = w * rows
            let first = top * w
            guard n <= MetalOutput.limit, bytes.count >= (first + n) * stride else {
                throw AppError.message("RAW 数据不完整")
            }
            guard let ptr = gpu.beginFilling(slot: slot, jobID: jobID) else { return false }
            let tPrep = CFAbsoluteTimeGetCurrent()
            do {
                try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                    if useFilm {
                        try fillMetalPreFilmTile(
                            plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                            dest: ptr, top: top, lines: rows
                        )
                    } else {
                        try renderRawTileCPU(
                            plan: plan, src: src, inputBase: input.baseAddress!, stride: stride,
                            dest: ptr, top: top, lines: rows, wide: true, film: false
                        )
                    }
                }
            } catch {
                gpu.abortFilling(slot: slot)
                throw error
            }
            let prepSec = CFAbsoluteTimeGetCurrent() - tPrep
            return gpu.commitSlot(
                slot: slot,
                jobID: jobID,
                params: parameters,
                grain: grainBuffer,
                startRow: top,
                rowCount: rows,
                pixelOrigin: first,
                pixelCount: n,
                destByteOffset: first * 4,
                cpuPrepareSec: prepSec,
                isFirstTile: top == 0
            )
        }

        // Case 1: Nothing in flight yet (first step or resuming after preemption).
        if activeSlot == nil {
            guard nextRow < h else {
                recordFinalExecutionModeIfNeeded()
                return true
            }
            let r0 = min(chunk, h - nextRow)
            let start0 = nextRow
            os_signpost(.begin, log: rawTrace, name: "Metal render tile", signpostID: traceID,
                        "pixels %d film %d grain %d", Int32(w * r0),
                        Int32(parameters == nil ? 0 : 1), Int32(grainBuffer == nil ? 0 : 1))
            defer { os_signpost(.end, log: rawTrace, name: "Metal render tile", signpostID: traceID) }

            guard try submitTile(into: 0, top: start0, rows: r0) else {
                try fallbackToCPU(plan: plan, src: src, bytes: bytes, stride: stride,
                                  pendingRows: [(start0, r0)], traceID: traceID)
                nextRow = start0 + r0
                let done = nextRow >= h
                if done { recordFinalExecutionModeIfNeeded() }
                return done
            }
            nextRow = start0 + r0

            // Immediately fill & submit slot 1 while GPU shades slot 0 (zero bubble!).
            var slot1Range: (Int, Int)? = nil
            if nextRow < h {
                let r1 = min(chunk, h - nextRow)
                let start1 = nextRow
                if try submitTile(into: 1, top: start1, rows: r1) {
                    nextRow = start1 + r1
                    slot1Range = (start1, r1)
                    activeSlot = 1
                } else {
                    // Drain slot 0 first (zero CoW), verify tile 0 if applicable, then fall back cleanly.
                    let res0 = gpu.drainSlot(0, copyTo: &out)
                    var slot0OK = res0.ok
                    if slot0OK && start0 == 0 {
                        slot0OK = try verifyFirstTile(plan: plan, src: src, bytes: bytes, stride: stride, rows: r0)
                    }
                    var toRedo: [(Int, Int)] = []
                    if !slot0OK { toRedo.append((start0, r0)) }
                    toRedo.append((start1, r1))
                    try fallbackToCPU(plan: plan, src: src, bytes: bytes, stride: stride,
                                      pendingRows: toRedo, traceID: traceID)
                    nextRow = start1 + r1
                    let done = nextRow >= h
                    if done { recordFinalExecutionModeIfNeeded() }
                    return done
                }
            }

            // Wait for slot 0 and copy its rows directly into `self.out` (zero CoW!).
            let res0 = gpu.drainSlot(0, copyTo: &out)
            var firstOK = res0.ok
            if firstOK && start0 == 0 {
                firstOK = try verifyFirstTile(plan: plan, src: src, bytes: bytes, stride: stride, rows: r0)
            }
            if !firstOK {
                var toRedo: [(Int, Int)] = [(start0, r0)]
                if let s1 = slot1Range { toRedo.append(s1) }
                try fallbackToCPU(plan: plan, src: src, bytes: bytes, stride: stride,
                                  pendingRows: toRedo, traceID: traceID)
                let done = nextRow >= h
                if done { recordFinalExecutionModeIfNeeded() }
                return done
            }
            let done = activeSlot == nil && nextRow >= h
            if done { recordFinalExecutionModeIfNeeded() }
            return done
        }

        // Case 2: Steady-state — `currentSlot` is already in flight on GPU.
        // Prepare & submit the next band into `otherSlot` while GPU finishes `currentSlot`!
        let currentSlot = activeSlot!
        let otherSlot = 1 - currentSlot
        var nextSubmittedRange: (Int, Int)? = nil
        if nextRow < h {
            let rNext = min(chunk, h - nextRow)
            let startNext = nextRow
            if try submitTile(into: otherSlot, top: startNext, rows: rNext) {
                nextRow = startNext + rNext
                nextSubmittedRange = (startNext, rNext)
            } else {
                let resCur = gpu.drainSlot(currentSlot, copyTo: &out)
                var toRedo: [(Int, Int)] = []
                if !resCur.ok, let fl = resCur.flight { toRedo.append((fl.startRow, fl.rowCount)) }
                toRedo.append((startNext, rNext))
                try fallbackToCPU(plan: plan, src: src, bytes: bytes, stride: stride,
                                  pendingRows: toRedo, traceID: traceID)
                nextRow = startNext + rNext
                let done = nextRow >= h
                if done { recordFinalExecutionModeIfNeeded() }
                return done
            }
        }

        // Now wait for `currentSlot` and copy its pixels directly into `self.out` (zero CoW!).
        let resCur = gpu.drainSlot(currentSlot, copyTo: &out)
        if !resCur.ok {
            var toRedo: [(Int, Int)] = []
            if let fl = resCur.flight { toRedo.append((fl.startRow, fl.rowCount)) }
            if let nxt = nextSubmittedRange { toRedo.append(nxt) }
            try fallbackToCPU(plan: plan, src: src, bytes: bytes, stride: stride,
                              pendingRows: toRedo, traceID: traceID)
            let done = nextRow >= h
            if done { recordFinalExecutionModeIfNeeded() }
            return done
        }

        activeSlot = nextSubmittedRange != nil ? otherSlot : nil
        let done = activeSlot == nil && nextRow >= h
        if done { recordFinalExecutionModeIfNeeded() }
        return done
    }

    // MARK: - Phase 7 Audited Display-RGB Bounded Multi-Tile CPU Path

    // Conservative per-pixel transient footprint across Swift slice + Kotlin renderBand intermediates (~60 B/px).
    private static let displayCpuBytesPerPixel = 60

    private func auditedDisplayCpuWorkers(width: Int, remainingRows: Int, src: PixelBuffer) -> Int {
        let configured = min(max(1, RenderPerfConfig.cpuParallelWorkers), 3)
        guard configured > 1, src.cameraRaw == nil, src.linearRaw == nil, !src.isFloat else { return 1 }
        let bandCount = (remainingRows + chunk - 1) / chunk
        guard bandCount >= 2 else { return 1 }
        let perWorkerBytes = width * chunk * Self.displayCpuBytesPerPixel
        var allowed = min(configured, bandCount)
        while allowed > 1 && !RenderTelemetry.shared.canAllocateWithinPeakBudget(additionalBytes: perWorkerBytes * allowed) {
            allowed -= 1
        }
        return allowed
    }

    private func renderDisplayBandCPU(plan: RenderJob, src: PixelBuffer, top: Int, rows: Int) throws -> Data {
        var slice = try src.bandData(top: top, rows: rows)
        let top32 = Int32(top), count32 = Int32(rows)
        let band: Data
        if src.isFloat {
            band = try IosBridgeKt.renderBandFloat(job: plan, rgbaFloat: slice, top: top32, rows: count32)
        } else if src.is16 {
            band = try IosBridgeKt.renderBand16(job: plan, rgba16: slice, top: top32, rows: count32)
        } else {
            // RGBX contexts leave the fourth byte undefined. The bridge expects real alpha.
            slice.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
            }
            band = try IosBridgeKt.renderBand(job: plan, rgba: slice, top: top32, rows: count32)
        }
        guard band.count == rows * src.width * 4 else { throw AppError.message("渲染结果大小不符") }
        return band
    }

    private func stepDisplayCPUParallel(plan: RenderJob, src: PixelBuffer, workers: Int) throws {
        let w = src.width, h = src.height
        var ranges: [(top: Int, rows: Int)] = []
        var cursor = nextRow
        for _ in 0..<workers where cursor < h {
            let r = min(chunk, h - cursor)
            ranges.append((cursor, r))
            cursor += r
        }
        let workspaceBytes = ranges.reduce(0) { $0 + $1.rows * w * Self.displayCpuBytesPerPixel }
        RenderTelemetry.shared.adjustCpuWorkspace(delta: workspaceBytes)
        defer { RenderTelemetry.shared.adjustCpuWorkspace(delta: -workspaceBytes) }

        var results = [Result<Data, Error>?](repeating: nil, count: ranges.count)
        let resultLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ranges.count) { idx in
            let range = ranges[idx]
            let res: Result<Data, Error>
            do {
                res = .success(try autoreleasepool {
                    try renderDisplayBandCPU(plan: plan, src: src, top: range.top, rows: range.rows)
                })
            } catch {
                res = .failure(error)
            }
            resultLock.lock()
            results[idx] = res
            resultLock.unlock()
        }
        for idx in 0..<ranges.count {
            let range = ranges[idx]
            switch results[idx] {
            case .success(let band)?:
                out.replaceSubrange((range.top * w * 4)..<((range.top + range.rows) * w * 4), with: band)
            case .failure(let err)?:
                throw err
            case nil:
                throw AppError.message("并行渲染结果缺失")
            }
        }
        nextRow = cursor
    }

    func takeResult() -> PixelBuffer {
        recordFinalExecutionModeIfNeeded()
        commitPreFilmCacheIfComplete()
        let result: PixelBuffer
        if plan == nil, let source {
            result = source
        } else {
            result = PixelBuffer(width: source?.width ?? 0, height: source?.height ?? 0, data: out, is16: false)
        }
        drainAndRelease()
        return result
    }

    private func releaseMetalBuffersOnly() {
        if let parameters {
            RenderTelemetry.shared.trackJobRelease(parameters, isPooled: parametersPooled)
        }
        if let grainBuffer {
            RenderTelemetry.shared.trackJobRelease(grainBuffer, isPooled: grainPooled)
        }
        parameters = nil
        parametersPooled = false
        grainBuffer = nil
        grainPooled = false
        gpu = nil
    }

    func releaseBuffers() {
        releasePreFilmCache()
        releaseMetalBuffersOnly()
        packed = nil
        source = nil
        plan = nil
        out = Data()
    }

    /// Always called exactly once, on the worker thread.
    func finish(_ r: Result<PixelBuffer?, Error>) { completion(r) }
}

final class RenderQueue: @unchecked Sendable {
    private let worker: DispatchQueue
    private let lock = NSLock()
    private var pending: [QueuedJob] = []
    private var running = false
    private var counter = 0
    private var memoryReclaimRequested = false
    private var memoryWarningObserver: NSObjectProtocol?

    init(label: String = "cxo.render", qos: DispatchQoS = .userInitiated, handlesMemoryReclaim: Bool = true) {
        self.worker = DispatchQueue(label: label, qos: qos)
        #if canImport(UIKit)
        if handlesMemoryReclaim {
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.requestMemoryReclaim()
            }
        }
        #endif
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Requests memory reclamation at the very next `step()` boundary on the serial worker
    /// (or immediately wakes the worker if idle). Safe to call from any thread.
    func requestMemoryReclaim() {
        lock.lock()
        memoryReclaimRequested = true
        let shouldWake = !running
        if shouldWake { running = true }
        lock.unlock()
        if shouldWake {
            worker.async { self.loop() }
        }
    }

    private func consumeMemoryReclaimRequested() -> Bool {
        lock.lock()
        let requested = memoryReclaimRequested
        memoryReclaimRequested = false
        lock.unlock()
        return requested
    }

    /// Renders `film`+`look` over `input()` and hands the result to `finish`, all on the single worker.
    /// Returns .success(nil) when cancelled or superseded.
    func run<T>(priority: JobPriority, key: String? = nil, runtime: FilmRuntime, film: FilmEntry?, look: Look,
                options: PhotoOptions? = nil, stageContext: StageSourceContext? = nil, input: @escaping () throws -> PixelBuffer,
                finish: @escaping (PixelBuffer) throws -> T) async -> Result<T?, Error> {
        let ticket = RenderTicket()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<T?, Error>, Never>) in
                let job = QueuedJob(priority: priority, key: key, ticket: ticket, runtime: runtime, film: film, look: look, stageContext: stageContext, input: input) { result in
                    switch result {
                    case .success(let buffer?):
                        do { continuation.resume(returning: .success(try finish(buffer))) }
                        catch { continuation.resume(returning: .failure(error)) }
                    case .success(nil): continuation.resume(returning: .success(nil))
                    case .failure(let error): continuation.resume(returning: .failure(error))
                    }
                }
                job.options = options
                submit(job)
            }
        } onCancel: { ticket.cancel() }
    }

    // Supersede slow preparation only. Once tiles are rendering, let the
    // current frame publish so sustained drags cannot starve the display.
    func cancelPreparation(key: String) {
        lock.lock(); defer { lock.unlock() }
        for job in pending where job.key == key { job.ticket.cancelPreparation() }
    }

    /// Drops every queued job whose key matches (e.g. when the photo changes).
    func cancel(keyPrefix: String) {
        lock.lock(); defer { lock.unlock() }
        for job in pending { if let k = job.key, k.hasPrefix(keyPrefix) { job.ticket.cancel() } }
    }

    /// Drops every queued job whose key satisfies `predicate`.
    func cancel(where predicate: (String) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        for job in pending { if let k = job.key, predicate(k) { job.ticket.cancel() } }
    }

    private func submit(_ job: QueuedJob) {
        lock.lock()
        if let key = job.key { for old in pending where old.key == key { old.ticket.cancel() } }
        counter += 1; job.seq = counter
        pending.append(job)
        let start = !running
        running = true
        lock.unlock()
        if start { worker.async { self.loop() } }
    }

    /// Cancelled jobs are retired first; otherwise the most urgent job (then oldest) gets the next step.
    private func next() -> (job: QueuedJob?, dead: [QueuedJob]) {
        lock.lock(); defer { lock.unlock() }
        // Sample cancellation once: a second read can remove a newly cancelled job
        // without including it in `dead`, leaking its continuation forever.
        var dead: [QueuedJob] = []
        pending.removeAll { job in
            guard job.ticket.isCancelled else { return false }
            dead.append(job)
            return true
        }
        guard let best = pending.min(by: { ($0.priority.rawValue, $0.seq) < ($1.priority.rawValue, $1.seq) }) else {
            running = false
            return (nil, dead)
        }
        return (best, dead)
    }

    private func remove(_ job: QueuedJob) {
        lock.lock(); pending.removeAll { $0 === job }; lock.unlock()
    }

    private func loop() {
        var lastJob: QueuedJob? = nil
        while true {
            if consumeMemoryReclaimRequested() {
                autoreleasepool {
                    SourceImageBufferPool.shared.reclaimAllForMemoryWarning()
                    PipelineStageCache.shared.handleMemoryWarning()
                }
            }
            let (job, dead) = next()
            for cancelled in dead {
                if lastJob === cancelled { lastJob = nil }
                cancelled.drainAndRelease()
                cancelled.finish(.success(nil))
            }
            guard let job else {
                lastJob?.pauseForPreemption()
                // Handle any memory reclaim requested right as the last job drained.
                if consumeMemoryReclaimRequested() {
                    autoreleasepool {
                        SourceImageBufferPool.shared.reclaimAllForMemoryWarning()
                        PipelineStageCache.shared.handleMemoryWarning()
                    }
                }
                return
            }
            // Phase 6B Exit Path #3: High-priority preemption drains the previous job's
            // in-flight Metal slot and preserves its completed rows before switching.
            if let prev = lastJob, prev !== job {
                prev.pauseForPreemption()
            }
            lastJob = job
            do {
                if !job.hasStarted { try autoreleasepool { try job.start() } }
                // The worker can stay active across many jobs. Drain bridge temporaries per band.
                if try autoreleasepool(invoking: job.step) {
                    remove(job)
                    lastJob = nil
                    let result = job.takeResult()
                    autoreleasepool {
                        job.finish(job.ticket.isCancelled ? .success(nil) : .success(result))
                    }
                }
            } catch {
                remove(job)
                lastJob = nil
                job.drainAndRelease()
                job.finish(job.ticket.isCancelled ? .success(nil) : .failure(error))
            }
        }
    }
}
