import Foundation
import Metal
import CryptoKit

// Used only on RenderQueue's serial worker. Share two bounded tile slots across jobs,
// supporting both single-step double buffering and Phase 6 cross-step continuous pipelining.
// The CPU path handles edge overlays and errors.
final class MetalOutput: @unchecked Sendable {
    static let shared = MetalOutput()
    static let limit = 262144

    /// Phase 6A: Explicit slot state machine (`idle -> filling -> inFlight -> completed -> copying -> idle`).
    struct SlotFlight {
        let jobID: ObjectIdentifier
        let slot: Int
        let startRow: Int
        let rowCount: Int
        let pixelOrigin: Int
        let pixelCount: Int
        let destByteOffset: Int
        let command: MTLCommandBuffer
        let cpuPrepareSec: Double
        let isFirstTile: Bool
        let usesFilmParams: Bool
    }

    enum SlotState {
        case idle
        case filling(jobID: ObjectIdentifier)
        case inFlight(SlotFlight)
        case completed(SlotFlight)
        case copying(SlotFlight)

        var jobID: ObjectIdentifier? {
            switch self {
            case .idle: return nil
            case .filling(let id): return id
            case .inFlight(let f), .completed(let f), .copying(let f): return f.jobID
            }
        }

        var flight: SlotFlight? {
            switch self {
            case .inFlight(let f), .completed(let f), .copying(let f): return f
            default: return nil
            }
        }
    }

    struct DrainResult {
        let ok: Bool
        let flight: SlotFlight?
    }

    private let pipeline: MTLComputePipelineState
    private let filmPipeline: MTLComputePipelineState?
    private let queue: MTLCommandQueue
    private let table: MTLBuffer
    // Phase 6 prerequisite fix: allocate BOTH slot inputs at Self.limit * 12 bytes
    // so both preFilm (6B/px ushort3) and wide (12B/px float3) fit safely in either slot.
    private let slotInputs: [MTLBuffer]
    private let slotOutputs: [MTLBuffer]
    private var slotStates: [SlotState] = [.idle, .idle]
    private var consecutiveExecutionFailures = 0
    private var cooldownUntil: CFAbsoluteTime = 0
    private var submittedTileCounter = 0
    private var executedTileCounter = 0

    static let maxConsecutiveFailures = 3
    nonisolated(unsafe) static var failureCooldownSeconds: TimeInterval = 30.0

    var input: MTLBuffer { slotInputs[0] }

    private static let prewarmQueue = DispatchQueue(label: "cxo.metal.prewarm", qos: .utility)
    private static let prewarmLock = NSLock()
    private static var prewarmRequested = false

    /// Phase 5: Lightweight background Metal prewarm (caller verifies app is idle and not decoding RAW).
    static func prewarmBackground() {
        prewarmLock.lock()
        guard !prewarmRequested else { prewarmLock.unlock(); return }
        prewarmRequested = true
        prewarmLock.unlock()

        prewarmQueue.async {
            guard !RenderPerfConfig.forceCPUOnly,
                  !MetalBufferCache.shared.isUnderMemoryPressure,
                  ProcessInfo.processInfo.thermalState != .critical else {
                prewarmLock.lock()
                prewarmRequested = false
                prewarmLock.unlock()
                return
            }
            _ = MetalOutput.shared
        }
    }

    init?(root: URL = Bundle.main.bundleURL.appendingPathComponent("Assets"),
          library: MTLLibrary? = nil) {
        let url = root.appendingPathComponent("films/output-cmm/widegamut-to-srgb.lcmsbin")
        guard let device = MTLCreateSystemDefaultDevice(),
              let resolvedLibrary = library ?? (try? device.makeDefaultLibrary(bundle: .main)) ?? device.makeDefaultLibrary(),
              let function = resolvedLibrary.makeFunction(name: "cxoOutput"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let queue = device.makeCommandQueue(),
              let bytes = try? Data(contentsOf: url), bytes.count == 44 + 33*33*33*6,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() ==
                "5fd87a9b8e7788aa5036343eef70281121c543ad0c030b3b13178a0c3497b21c",
              let table = bytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!.advanced(by: 44), length: bytes.count-44, options: .storageModeShared) }),
              let in0 = device.makeBuffer(length: Self.limit*12, options: .storageModeShared),
              let in1 = device.makeBuffer(length: Self.limit*12, options: .storageModeShared),
              let out0 = device.makeBuffer(length: Self.limit*4, options: .storageModeShared),
              let out1 = device.makeBuffer(length: Self.limit*4, options: .storageModeShared)
        else { return nil }
        filmPipeline = resolvedLibrary.makeFunction(name: "cxoFilm").flatMap {
            try? device.makeComputePipelineState(function: $0)
        }
        self.pipeline = pipeline
        self.queue = queue
        self.table = table
        self.slotInputs = [in0, in1]
        self.slotOutputs = [out0, out1]
        guard verifyKernel() else { return nil }
    }

    // Once per process, compare corners and deterministic Q15 vectors against
    // the bundled LCMS table. A driver mismatch leaves all jobs on the CPU.
    private func verifyKernel() -> Bool {
        var state: UInt32 = 1
        let src = slotInputs[0].contents().bindMemory(to: Float.self, capacity: Self.limit*3)
        for i in 0..<4096 {
            for c in 0..<3 {
                if i < 8 { src[i*3+c] = (i & (1 << c)) == 0 ? 0 : 1 }
                else {
                    state = state &* 1664525 &+ 1013904223
                    src[i*3+c] = Float(state >> 17) / 32767
                }
            }
        }
        var data = Data(count: 4096*4)
        guard data.withUnsafeMutableBytes({ convert(count: 4096, to: $0.baseAddress!, recordMetrics: false) }) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() ==
            "bcdf99ea65087b2a378ee033c24dafe4e449b121459fbc8c3d219b90cac62b33"
    }

    var available: Bool {
        guard !RenderPerfConfig.forceCPUOnly else { return false }
        return CFAbsoluteTimeGetCurrent() >= cooldownUntil
    }

    var consecutiveFailureCount: Int { consecutiveExecutionFailures }
    var isInCooldown: Bool { CFAbsoluteTimeGetCurrent() < cooldownUntil }

    /// Test-only helper to clear injected failure state between separate test cases.
    func resetFailureForTesting() {
        consecutiveExecutionFailures = 0
        cooldownUntil = 0
        submittedTileCounter = 0
        executedTileCounter = 0
    }

    func parameters(_ bytes: Data) -> MTLBuffer? {
        let header = 16 + 17*91*12*3
        guard filmPipeline != nil, bytes.count == (header+32769)*4 || bytes.count == (header+3*32769)*4 else { return nil }
        return bytes.withUnsafeBytes { data in
            let channels = data.loadUnaligned(fromByteOffset: 8, as: Float.self)
            guard channels == (bytes.count == (header+32769)*4 ? 1 : 3) else { return nil }
            return queue.device.makeBuffer(bytes: data.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
    }

    func storage(_ size: Int32) -> MTLBuffer? {
        guard size > 0, Int(size) <= queue.device.maxBufferLength else { return nil }
        return queue.device.makeBuffer(length: Int(size), options: .storageModeShared)
    }

    func acceptsRGB(_ buffer: MTLBuffer) -> Bool {
        let base = (4 + 65*65*65*4)*4
        guard filmPipeline != nil, buffer.length >= base else { return false }
        let p = buffer.contents().assumingMemoryBound(to: Float.self)
        return p[2] == 0 && ((p[3] == 0 || p[3] == 1) && buffer.length == base ||
                            p[3] == 2 && buffer.length == base + 2*32769*4)
    }

    // MARK: - Low-level Submission

    private func submit(_ count: Int, _ params: MTLBuffer?, _ slot: Int,
                        _ grain: MTLBuffer?, _ origin: Int, allowFailureInjection: Bool = true) -> MTLCommandBuffer? {
        let now = CFAbsoluteTimeGetCurrent()
        guard slot == 0 || slot == 1,
              count > 0, count <= Self.limit, !RenderPerfConfig.forceCPUOnly,
              now >= cooldownUntil,
              origin >= 0, origin <= Int(UInt32.max) - count,
              let pipe = params == nil ? pipeline : filmPipeline
        else { return nil }
        if cooldownUntil > 0 {
            // Cooldown window expired: open a fresh retry window.
            cooldownUntil = 0
            consecutiveExecutionFailures = 0
        }
        if allowFailureInjection {
            if let failAt = RenderPerfConfig.injectGPUFailureAfterTile, submittedTileCounter >= failAt {
                submittedTileCounter += 1
                return nil
            }
            submittedTileCounter += 1
        }
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { return nil }
        encoder.setComputePipelineState(pipe)
        encoder.setBuffer(slotInputs[slot], offset: 0, index: 0)
        encoder.setBuffer(table, offset: 0, index: 1)
        encoder.setBuffer(slotOutputs[slot], offset: 0, index: 2)
        if let params { encoder.setBuffer(params, offset: 0, index: 3) }
        if let grain { encoder.setBuffer(grain, offset: 0, index: 4) }
        else {
            var disabled: UInt32 = 0
            encoder.setBytes(&disabled, length: 4, index: 4)
        }
        var start = UInt32(origin)
        encoder.setBytes(&start, length: 4, index: 5)
        var pixelCount = UInt32(count)
        encoder.setBytes(&pixelCount, length: 4, index: 6)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(256, pipe.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        return command
    }

    private func waitAndMeasure(_ command: MTLCommandBuffer,
                                allowFailureInjection: Bool = true,
                                isDiscardTeardown: Bool = false) -> (ok: Bool, gpuSec: Double, waitSec: Double) {
        let t0 = CFAbsoluteTimeGetCurrent()
        command.waitUntilCompleted()
        let waitSec = CFAbsoluteTimeGetCurrent() - t0
        let gpuSec: Double
        if command.gpuEndTime > command.gpuStartTime && command.gpuStartTime > 0 {
            gpuSec = command.gpuEndTime - command.gpuStartTime
        } else {
            gpuSec = 0
        }

        var injectedFailure = false
        if allowFailureInjection && !isDiscardTeardown {
            if let failAt = RenderPerfConfig.injectGPUExecutionFailureAfterTile, executedTileCounter >= failAt {
                injectedFailure = true
            }
            executedTileCounter += 1
        }

        if command.status != .completed || injectedFailure {
            let isNotPermitted: Bool
            let notPermittedCode = Int(MTLCommandBufferError.notPermitted.rawValue)
            if injectedFailure {
                isNotPermitted = RenderPerfConfig.injectGPUExecutionErrorCode == notPermittedCode
            } else if let nsErr = command.error as NSError? {
                isNotPermitted = nsErr.domain == MTLCommandBufferErrorDomain &&
                    nsErr.code == notPermittedCode
            } else {
                isNotPermitted = false
            }

            if !isNotPermitted && !isDiscardTeardown {
                consecutiveExecutionFailures += 1
                if consecutiveExecutionFailures >= Self.maxConsecutiveFailures {
                    cooldownUntil = CFAbsoluteTimeGetCurrent() + Self.failureCooldownSeconds
                }
            }
            RenderTelemetry.shared.recordRuntimeFailure()
            return (false, gpuSec, waitSec)
        }

        if !isDiscardTeardown {
            consecutiveExecutionFailures = 0
            cooldownUntil = 0
        }
        return (true, gpuSec, waitSec)
    }

    // MARK: - Phase 6 Cross-Step Slot State Machine

    func firstIdleSlot() -> Int? {
        for i in 0..<2 {
            if case .idle = slotStates[i] { return i }
        }
        return nil
    }

    func inFlightSlot(for jobID: ObjectIdentifier) -> Int? {
        for i in 0..<2 {
            if case .inFlight(let flight) = slotStates[i], flight.jobID == jobID {
                return i
            }
        }
        return nil
    }

    func hasAnyFlight(for jobID: ObjectIdentifier) -> Bool {
        slotStates.contains { $0.jobID == jobID }
    }

    /// Transitions slot `idle -> filling` and returns its shared input pointer for synchronous CPU fill.
    func beginFilling(slot: Int, jobID: ObjectIdentifier) -> UnsafeMutableRawPointer? {
        guard slot == 0 || slot == 1, case .idle = slotStates[slot] else { return nil }
        slotStates[slot] = .filling(jobID: jobID)
        return slotInputs[slot].contents()
    }

    /// Reverts `filling -> idle` if CPU preparation throws before submission.
    func abortFilling(slot: Int) {
        guard slot == 0 || slot == 1, case .filling = slotStates[slot] else { return }
        slotStates[slot] = .idle
    }

    /// Transitions slot `filling -> inFlight` by encoding and committing GPU work.
    func commitSlot(
        slot: Int,
        jobID: ObjectIdentifier,
        params: MTLBuffer?,
        grain: MTLBuffer?,
        startRow: Int,
        rowCount: Int,
        pixelOrigin: Int,
        pixelCount: Int,
        destByteOffset: Int,
        cpuPrepareSec: Double,
        isFirstTile: Bool
    ) -> Bool {
        guard slot == 0 || slot == 1, case .filling(let owner) = slotStates[slot], owner == jobID else {
            return false
        }
        guard let command = submit(pixelCount, params, slot, grain, pixelOrigin) else {
            slotStates[slot] = .idle
            RenderTelemetry.shared.recordRuntimeFailure()
            return false
        }
        let flight = SlotFlight(
            jobID: jobID,
            slot: slot,
            startRow: startRow,
            rowCount: rowCount,
            pixelOrigin: pixelOrigin,
            pixelCount: pixelCount,
            destByteOffset: destByteOffset,
            command: command,
            cpuPrepareSec: cpuPrepareSec,
            isFirstTile: isFirstTile,
            usesFilmParams: params != nil
        )
        slotStates[slot] = .inFlight(flight)
        return true
    }

    /// Transitions slot `inFlight -> completed -> copying -> idle`.
    /// Takes `out: inout Data` directly (never wrapped in a temporary Optional) so Swift refcount stays 1
    /// and zero Copy-on-Write occurs on large 61MP file-backed `mmap` export bitmaps!
    func drainSlot(_ slot: Int, copyTo out: inout Data) -> DrainResult {
        guard slot == 0 || slot == 1 else { return DrainResult(ok: true, flight: nil) }
        guard case .inFlight(let flight) = slotStates[slot] else {
            if case .filling = slotStates[slot] { slotStates[slot] = .idle }
            return DrainResult(ok: true, flight: nil)
        }
        let (ok, gpuSec, waitSec) = waitAndMeasure(flight.command)
        slotStates[slot] = .completed(flight)
        var copySec: Double = 0
        if ok {
            slotStates[slot] = .copying(flight)
            let byteCount = flight.pixelCount * 4
            let offset = flight.destByteOffset
            let copyStart = CFAbsoluteTimeGetCurrent()
            if offset >= 0, offset + byteCount <= out.count {
                out.withUnsafeMutableBytes { dst in
                    guard let base = dst.baseAddress else { return }
                    memcpy(base.advanced(by: offset), slotOutputs[slot].contents(), byteCount)
                }
            }
            copySec = CFAbsoluteTimeGetCurrent() - copyStart
        }
        slotStates[slot] = .idle
        RenderTelemetry.shared.recordTileTiming(
            cpuPrepare: flight.cpuPrepareSec,
            gpuExecution: gpuSec,
            cpuWait: waitSec,
            outputCopy: copySec
        )
        return DrainResult(ok: ok, flight: flight)
    }

    /// Waits for `slot` to finish on GPU and discards its output (used on cancellation / error teardown).
    func drainSlotDiscarding(_ slot: Int) -> DrainResult {
        guard slot == 0 || slot == 1 else { return DrainResult(ok: true, flight: nil) }
        guard case .inFlight(let flight) = slotStates[slot] else {
            if case .filling = slotStates[slot] { slotStates[slot] = .idle }
            return DrainResult(ok: true, flight: nil)
        }
        let (ok, gpuSec, waitSec) = waitAndMeasure(flight.command, isDiscardTeardown: true)
        slotStates[slot] = .idle
        RenderTelemetry.shared.recordTileTiming(
            cpuPrepare: flight.cpuPrepareSec,
            gpuExecution: gpuSec,
            cpuWait: waitSec,
            outputCopy: 0
        )
        return DrainResult(ok: ok, flight: flight)
    }

    /// Drains and discards every slot belonging to `jobID` safely before buffer release.
    func drainAllDiscarding(for jobID: ObjectIdentifier) -> [DrainResult] {
        var results: [DrainResult] = []
        for slot in 0..<2 where slotStates[slot].jobID == jobID {
            results.append(drainSlotDiscarding(slot))
        }
        return results
    }

    // MARK: - Legacy Synchronous Helpers (used by verifyKernel and single-tile fallback)

    func convert(count: Int, grain: MTLBuffer? = nil, origin: Int = 0,
                 to dest: UnsafeMutableRawPointer, cpuPrepareSec: Double = 0, recordMetrics: Bool = true) -> Bool {
        guard let command = submit(count, nil, 0, grain, origin, allowFailureInjection: recordMetrics) else {
            if recordMetrics { RenderTelemetry.shared.recordRuntimeFailure() }
            return false
        }
        let (ok, gpuSec, waitSec) = waitAndMeasure(command, allowFailureInjection: recordMetrics)
        guard ok else { return false }
        let t0 = CFAbsoluteTimeGetCurrent()
        memcpy(dest, slotOutputs[0].contents(), count * 4)
        let copySec = CFAbsoluteTimeGetCurrent() - t0
        if recordMetrics {
            RenderTelemetry.shared.recordTileTiming(cpuPrepare: cpuPrepareSec, gpuExecution: gpuSec, cpuWait: waitSec, outputCopy: copySec)
        }
        return true
    }

    // CPU fills slot 1 while Metal shades slot 0. No borrowed Swift pointer escapes.
    // Always drain submitted work before the serial worker reuses either slot.
    func shade(_ params: MTLBuffer, first: Int, second: Int, grain: MTLBuffer?, origin: Int,
               to dest: UnsafeMutableRawPointer,
               prepare: (Int, UnsafeMutableRawPointer) throws -> Void) rethrows -> Bool {
        guard (1...Self.limit).contains(first), (0...Self.limit).contains(second) else { return false }
        let tPrep0 = CFAbsoluteTimeGetCurrent()
        try prepare(0, slotInputs[0].contents())
        let prep0 = CFAbsoluteTimeGetCurrent() - tPrep0
        guard let a = submit(first, params, 0, grain, origin) else {
            RenderTelemetry.shared.recordRuntimeFailure()
            return false
        }
        if second > 0 {
            let prep1: Double
            do {
                let tPrep1 = CFAbsoluteTimeGetCurrent()
                try prepare(1, slotInputs[1].contents())
                prep1 = CFAbsoluteTimeGetCurrent() - tPrep1
            } catch {
                _ = waitAndMeasure(a)
                throw error
            }
            guard let b = submit(second, params, 1, grain, origin + first) else {
                _ = waitAndMeasure(a)
                RenderTelemetry.shared.recordRuntimeFailure()
                return false
            }
            let rA = waitAndMeasure(a)
            var copy0: Double = 0
            if rA.ok {
                let tc0 = CFAbsoluteTimeGetCurrent()
                memcpy(dest, slotOutputs[0].contents(), first * 4)
                copy0 = CFAbsoluteTimeGetCurrent() - tc0
            }
            RenderTelemetry.shared.recordTileTiming(cpuPrepare: prep0, gpuExecution: rA.gpuSec, cpuWait: rA.waitSec, outputCopy: copy0)
            let rB = waitAndMeasure(b)
            var copy1: Double = 0
            if rB.ok && rA.ok {
                let tc1 = CFAbsoluteTimeGetCurrent()
                memcpy(dest.advanced(by: first * 4), slotOutputs[1].contents(), second * 4)
                copy1 = CFAbsoluteTimeGetCurrent() - tc1
            }
            RenderTelemetry.shared.recordTileTiming(cpuPrepare: prep1, gpuExecution: rB.gpuSec, cpuWait: rB.waitSec, outputCopy: copy1)
            return rA.ok && rB.ok
        } else {
            let rA = waitAndMeasure(a)
            var copy0: Double = 0
            if rA.ok {
                let tc0 = CFAbsoluteTimeGetCurrent()
                memcpy(dest, slotOutputs[0].contents(), first * 4)
                copy0 = CFAbsoluteTimeGetCurrent() - tc0
            }
            RenderTelemetry.shared.recordTileTiming(cpuPrepare: prep0, gpuExecution: rA.gpuSec, cpuWait: rA.waitSec, outputCopy: copy0)
            return rA.ok
        }
    }
}
