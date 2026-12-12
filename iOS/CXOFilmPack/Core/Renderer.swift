import Foundation
import Metal
import os.signpost
import CxoShared

// Instruments records only stage names and pixel counts. No image identifiers.
private let rawTrace = OSLog(subsystem: "dev.cxo.filmpack", category: .pointsOfInterest)

enum Renderer {
    /// Builds the (immutable) Kotlin render plan for one photograph. Must run on the render worker.
    static func prepare(runtime: FilmRuntime, source: PixelBuffer, film: FilmEntry?, look rawLook: Look) throws -> RenderJob {
        var look = rawLook
        if !look.lightOn { look.resetLight() }
        if !look.colorOn { look.resetColor() }
        if !look.edgeOn { look.edgeID = "" }
        var grainID = look.grainID
        if look.grainOn, grainID.isEmpty, let film, !runtime.grainIdentifiers.contains(film.token) {
            grainID = runtime.grainIdentifiers.first ?? ""
        }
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
        let root = runtime.assetsRoot
        if let raw = source.cameraRaw {
            return try IosBridgeKt.prepareRawJob(
                engine: runtime.engine, path: raw.cacheURL.path, fullW: Int32(raw.width), fullH: Int32(raw.height),
                model: raw.model, make: raw.make, rawBps: raw.rawBps, maximumAfterProcess: raw.maximumAfterProcess,
                camMul0: raw.camMul[0], camMul1: raw.camMul[1], camMul2: raw.camMul[2], camMul3: raw.camMul[3],
                width: Int32(source.width), height: Int32(source.height), film: film?.choice,
                intensity: Int32(look.strength), grain: grain, post: post,
                loadTexture: { path in TextureLoader.load(path: path, root: root) })
        }
        if let lin = source.linearRaw {
            return try IosBridgeKt.prepareLinearRawJob(
                engine: runtime.engine, sourceId: lin.sourceId,
                width: Int32(source.width), height: Int32(source.height),
                temperatureKelvin: lin.temperatureKelvin, exposureBiasEv: lin.exposureBiasEv,
                decoderRecoveryEv: lin.decoderRecoveryEv, sampleRgbaFloat: lin.sampleRgbaFloat, sampleWidth: Int32(lin.sampleWidth), sampleHeight: Int32(lin.sampleHeight),
                film: film?.choice, intensity: Int32(look.strength), grain: grain, post: post,
                loadTexture: { path in TextureLoader.load(path: path, root: root) })
        }
        guard let film else { throw AppError.message("缺少胶片") }
        return try IosBridgeKt.prepareJob(
            engine: runtime.engine, width: Int32(source.width), height: Int32(source.height), film: film.choice,
            intensity: Int32(look.strength), grain: grain, post: post,
            loadTexture: { path in TextureLoader.load(path: path, root: root) })
    }
}

// MARK: - Render queue
//
// One worker, strictly serial: nothing in the app renders in parallel. Work is cut into bands of
// rows ("steps"); after every step the scheduler picks the most urgent pending job, so a preview
// can interleave with a long export without ever running alongside it.
//
//   priority:  preview (0)  >  strip (1)  >  film thumbnail (2)  >  export (3)
//   key:       a new job with the same key supersedes the older one (latest-wins, e.g. slider drags)
//   cancel:    cancelling the awaiting Task drops the job at the next step boundary

enum JobPriority: Int { case preview = 0, strip = 1, thumbnail = 2, export = 3 }

final class RenderTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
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
    private var grainBuffer: MTLBuffer?

    init(priority: JobPriority, key: String?, ticket: RenderTicket, runtime: FilmRuntime, film: FilmEntry?, look: Look,
         input: @escaping () throws -> PixelBuffer, completion: @escaping (Result<PixelBuffer?, Error>) -> Void) {
        self.priority = priority; self.key = key; self.ticket = ticket
        self.runtime = runtime; self.film = film; self.look = look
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
        if let options, src.cameraRaw != nil || src.linearRaw != nil,
           options.enabled(camera: src.cameraRaw != nil && src.linearRaw == nil, interactive: priority != .export) {
            source = try PhotoBackend.render(src, runtime, film, look, options, priority != .export, ticket)
            return
        }
        source = src
        if film == nil && src.cameraRaw == nil && src.linearRaw == nil { return }
        os_signpost(.begin, log: rawTrace, name: "Prepare render", signpostID: traceID)
        defer { os_signpost(.end, log: rawTrace, name: "Prepare render", signpostID: traceID) }
        plan = try Renderer.prepare(runtime: runtime, source: src, film: film, look: look)
        if src.cacheBacked, let raw = src.cameraRaw {
            let data = try Data(contentsOf: raw.cacheURL, options: .alwaysMapped)
            guard data.count == src.width * src.height * 6 else { throw AppError.message("RAW 缓存尺寸不符") }
            packed = data
        }
        let rawInput = src.cameraRaw != nil || src.linearRaw != nil
        if src.width * src.height >= 250_000, rawInput || !src.isFloat,
           let plan, IosBridgeKt.canUseMetal(job: plan), let device = MetalOutput.shared, device.available {
            do { try prepareMetal(device, plan, width: src.width) }
            catch { os_signpost(.event, log: rawTrace, name: "Metal setup fallback", signpostID: traceID) }
        }
        if rawInput || gpu != nil { chunk = max(1, min(128, MetalOutput.limit / src.width)) }
        let outputBytes = src.width * src.height * 4
        if priority == .export && (src.isFloat || src.cameraRaw != nil), let bitmap = PixelBuffer.fileBackedBitmap(count: outputBytes) {
            out = bitmap
        } else {
            out = Data(count: outputBytes)
        }
    }

    // Publish only a complete set of buffers. Any failure leaves the original
    // CPU plan intact, including its calibrated grain and film transform.
    private func prepareMetal(_ device: MetalOutput, _ job: RenderJob, width: Int) throws {
        var filmTable: MTLBuffer?
        let size = try IosBridgeKt.rgbMetalSize(job: job)
        if size > 0 {
            guard let table = device.storage(size) else { return }
            try IosBridgeKt.doCopyRgbMetal(job: job, dest: table.contents(), capacity: size)
            guard device.acceptsRGB(table) else { return }
            filmTable = table
        } else if let bytes = try IosBridgeKt.filmMetalParameters(job: job) {
            guard let table = device.parameters(bytes) else { return }
            filmTable = table
        }
        let count = IosBridgeKt.grainMetalSize(job: job)
        var texture: MTLBuffer?
        if count != 0 {
            let header = 260 * 4
            guard Int(count) > header, let buffer = device.storage(count) else { return }
            try IosBridgeKt.doCopyGrainMetal(job: job, dest: buffer.contents(), capacity: count)
            let g = buffer.contents().assumingMemoryBound(to: UInt32.self)
            guard g[1] > 0, g[1] <= g[0], Int(g[3]) == width,
                  Int(g[0]) <= (Int(count)-header)/3/Int(g[1]) else { return }
            texture = buffer
        }
        parameters = filmTable
        grainBuffer = texture
        gpu = device
    }

    /// Renders the next band of rows; returns true once the whole image is done.
    func step() throws -> Bool {
        guard let src = source, let plan else { return true }
        let w = src.width, h = src.height
        let rows = min(chunk, h - nextRow)
        if src.cameraRaw != nil || src.linearRaw != nil || gpu != nil {
            let bytes = packed ?? src.data
            let stride = packed == nil ? src.bytesPerPixel : 6
            let n = w * rows
            let first = nextRow * w
            let extra = parameters != nil && priority == .export ? min(chunk, h - nextRow - rows) : 0
            guard bytes.count >= (first+n+w*extra)*stride else { throw AppError.message("RAW 数据不完整") }
            try bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                try out.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    let dest = output.baseAddress!.advanced(by: first*4)
                    func render(_ ptr: UnsafeMutableRawPointer, _ top: Int, _ lines: Int,
                                wide: Bool = false, film: Bool = false) throws {
                        let pixels = w * lines
                        try IosBridgeKt.rawTile(job: plan,
                            input: UnsafeMutableRawPointer(mutating: input.baseAddress!.advanced(by: top*w*stride)),
                            inputBytes: Int32(pixels*stride), channels: stride == 6 ? 3 : 4,
                            linear: src.isFloat, top: Int32(top), rows: Int32(lines),
                            wide: wide, preFilm: film, dest: ptr, capacity: Int32(pixels*(film ? 6 : wide ? 12 : 4)))
                    }
                    if let gpu, gpu.available, n <= MetalOutput.limit {
                        let traceID = OSSignpostID(log: rawTrace, object: self)
                        os_signpost(.begin, log: rawTrace, name: "Metal render tile", signpostID: traceID,
                                    "pixels %d film %d grain %d", Int32(n + w*extra),
                                    Int32(parameters == nil ? 0 : 1), Int32(grainBuffer == nil ? 0 : 1))
                        defer { os_signpost(.end, log: rawTrace, name: "Metal render tile", signpostID: traceID) }
                        let ok: Bool
                        if let parameters {
                            ok = try gpu.shade(parameters, first: n, second: w*extra,
                                               grain: grainBuffer, origin: first, to: dest) { slot, ptr in
                                try render(ptr, nextRow + slot*rows, slot == 0 ? rows : extra, film: true)
                            }
                        } else {
                            try render(gpu.input.contents(), nextRow, rows, wide: true)
                            ok = gpu.convert(count: n, grain: grainBuffer, origin: first, to: dest)
                        }
                        if ok {
                            if nextRow != 0 || (parameters == nil && grainBuffer == nil) { return }
                            // Include film and grain in the per-job comparison.
                            let lines = min(rows, max(1, 8192/w))
                            var cpu = Data(count: lines*w*4)
                            let matches = try cpu.withUnsafeMutableBytes { (ref: UnsafeMutableRawBufferPointer) in
                                try render(ref.baseAddress!, 0, lines)
                                let actual = dest.assumingMemoryBound(to: UInt8.self)
                                for i in 0..<ref.count where abs(Int(ref[i])-Int(actual[i])) > 1 { return false }
                                return true
                            }
                            if matches { return }
                        }
                        os_signpost(.event, log: rawTrace, name: "Metal CPU fallback", signpostID: traceID)
                        self.parameters = nil
                        self.grainBuffer = nil
                        self.gpu = nil
                    }
                    try render(dest, nextRow, rows)
                    if extra > 0 { try render(dest.advanced(by: n*4), nextRow+rows, extra) }
                }
            }
            nextRow += rows + extra
            return nextRow >= h
        }
        var slice = try src.bandData(top: nextRow, rows: rows)
        let top = Int32(nextRow), count = Int32(rows)
        let band: Data
        if src.isFloat {
            band = try IosBridgeKt.renderBandFloat(job: plan, rgbaFloat: slice, top: top, rows: count)
        } else if src.is16 {
            band = try IosBridgeKt.renderBand16(job: plan, rgba16: slice, top: top, rows: count)
        } else {
            // RGBX contexts leave the fourth byte undefined. The bridge expects real alpha.
            slice.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
            }
            band = try IosBridgeKt.renderBand(job: plan, rgba: slice, top: top, rows: count)
        }
        guard band.count == rows * w * 4 else { throw AppError.message("渲染结果大小不符") }
        out.replaceSubrange((nextRow * w * 4)..<((nextRow + rows) * w * 4), with: band)
        nextRow += rows
        return nextRow >= h
    }

    func takeResult() -> PixelBuffer {
        let result: PixelBuffer
        if plan == nil, let source {
            result = source
        } else {
            result = PixelBuffer(width: source?.width ?? 0, height: source?.height ?? 0, data: out, is16: false)
        }
        releaseBuffers()
        return result
    }

    func releaseBuffers() {
        parameters = nil
        grainBuffer = nil
        packed = nil
        gpu = nil
        source = nil
        plan = nil
        out = Data()
    }

    /// Always called exactly once, on the worker thread.
    func finish(_ r: Result<PixelBuffer?, Error>) { completion(r) }
}

final class RenderQueue: @unchecked Sendable {
    private let worker = DispatchQueue(label: "cxo.render", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [QueuedJob] = []
    private var running = false
    private var counter = 0

    /// Renders `film`+`look` over `input()` and hands the result to `finish`, all on the single worker.
    /// Returns .success(nil) when cancelled or superseded.
    func run<T>(priority: JobPriority, key: String? = nil, runtime: FilmRuntime, film: FilmEntry?, look: Look,
                options: PhotoOptions? = nil, input: @escaping () throws -> PixelBuffer,
                finish: @escaping (PixelBuffer) throws -> T) async -> Result<T?, Error> {
        let ticket = RenderTicket()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<T?, Error>, Never>) in
                let job = QueuedJob(priority: priority, key: key, ticket: ticket, runtime: runtime, film: film, look: look, input: input) { result in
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

    /// Drops every queued job whose key matches (e.g. when the photo changes).
    func cancel(keyPrefix: String) {
        lock.lock(); defer { lock.unlock() }
        for job in pending { if let k = job.key, k.hasPrefix(keyPrefix) { job.ticket.cancel() } }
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
        while true {
            let (job, dead) = next()
            for cancelled in dead {
                cancelled.releaseBuffers()
                cancelled.finish(.success(nil))
            }
            guard let job else { return }
            do {
                if !job.hasStarted { try autoreleasepool { try job.start() } }
                // The worker can stay active across many jobs. Drain bridge temporaries per band.
                if try autoreleasepool(invoking: job.step) {
                    remove(job)
                    let result = job.takeResult()
                    autoreleasepool {
                        job.finish(job.ticket.isCancelled ? .success(nil) : .success(result))
                    }
                }
            } catch {
                remove(job)
                job.releaseBuffers()
                job.finish(.failure(error))
            }
        }
    }
}
