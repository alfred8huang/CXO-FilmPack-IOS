import Foundation
import Darwin
import Metal
#if canImport(UIKit)
import UIKit
#endif

/// Snapshot of process physical memory footprint from `task_info(TASK_VM_INFO)`.
struct ProcessMemoryFootprint: Equatable, Sendable {
    let physFootprintBytes: UInt64
    let peakFootprintBytes: UInt64

    var physFootprintMiB: Double { Double(physFootprintBytes) / 1_048_576.0 }
    var peakFootprintMiB: Double { Double(peakFootprintBytes) / 1_048_576.0 }

    static func current() -> ProcessMemoryFootprint {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return ProcessMemoryFootprint(physFootprintBytes: 0, peakFootprintBytes: 0) }
        return ProcessMemoryFootprint(
            physFootprintBytes: info.phys_footprint,
            peakFootprintBytes: UInt64(max(0, info.ledger_phys_footprint_peak))
        )
    }
}

/// Runtime configuration switches (serial baseline preserved permanently for A/B 0-bit verification).
enum RenderPerfConfig {
    /// Phase 2/6: allow double-buffered / continuous cross-step Metal pipelining for preview & export.
    nonisolated(unsafe) static var enableContinuousPipeline: Bool = true
    /// Phase 4: enable tiered read-only Metal LRU cache (RGB LUT / HSV params / Grain).
    nonisolated(unsafe) static var enableMetalCache: Bool = true
    /// Phase 7: bounded CPU tile parallelism (1 = serial baseline; 2..3 = bounded parallel workers).
    /// Only enabled for jobs whose Kotlin call chain has been audited and isolated.
    nonisolated(unsafe) static var cpuParallelWorkers: Int = 2
    /// Phase 8: zero-copy GPU output for page-aligned file-backed export bitmaps.
    /// Kept off by default unless verified >= 5% end-to-end gain on target device.
    nonisolated(unsafe) static var enableExportZeroCopy: Bool = false
    /// Test hook: inject GPU submit() failure after N tiles to verify CPU fallback completeness.
    nonisolated(unsafe) static var injectGPUFailureAfterTile: Int? = nil
    /// Test hook: inject GPU command execution failure (waitAndMeasure) after N tiles.
    nonisolated(unsafe) static var injectGPUExecutionFailureAfterTile: Int? = nil
    /// Test hook: optional MTLCommandBufferError.Code rawValue for injected execution failure (e.g. .notPermitted).
    nonisolated(unsafe) static var injectGPUExecutionErrorCode: Int? = nil
    /// Test hook: force Metal unavailable (serial CPU baseline comparison).
    nonisolated(unsafe) static var forceCPUOnly: Bool = false
}

/// Phase 1: Full-coverage read-only telemetry for Metal execution, fallback classification,
/// cache hit rates, and deduplicated GPU/CPU buffer memory budgets.
final class RenderTelemetry: @unchecked Sendable {
    static let shared = RenderTelemetry()

    enum ExecutionMode: String {
        case fullCPU
        case fullGPU
        case gpuFallbackToCPU
    }

    enum IneligibleReason: String, Hashable {
        case forcedCPU
        case smallImage
        case floatNonRaw
        case edgeDefect
        case bypassCmm
        case grainOrientation
        case displayNoGpuTable
        case canUseMetalFalse
    }

    enum InitFailureReason: String, Hashable {
        case metalUnavailable
        case rgbStorageAlloc
        case rgbAcceptsFailed
        case hsvParamsFailed
        case grainStorageAlloc
        case grainHeaderInvalid
        case prepareThrew
    }

    enum CacheLayer: String, CaseIterable {
        case rgbLut
        case hsvParams
        case grain
    }

    struct LayerStats {
        var hits: Int = 0
        var misses: Int = 0
        var evictions: Int = 0
        var savedUploadBytes: Int64 = 0
    }

    struct MemorySnapshot {
        var residentCacheBytes: Int = 0
        var evictedButRetainedBytes: Int = 0
        var temporaryBufferBytes: Int = 0
        var cpuWorkspaceBytes: Int = 0

        var totalBytes: Int {
            residentCacheBytes + evictedButRetainedBytes + temporaryBufferBytes + cpuWorkspaceBytes
        }
    }

    struct Snapshot {
        var modeCounts: [ExecutionMode: Int]
        var ineligibleCounts: [IneligibleReason: Int]
        var initFailureCounts: [InitFailureReason: Int]
        var runtimeFailures: Int
        var firstTileMismatches: Int
        var totalCpuPrepareMs: Double
        var totalGpuExecutionMs: Double
        var totalCpuWaitMs: Double
        var totalOutputCopyMs: Double
        var tileCount: Int
        var cache: [CacheLayer: LayerStats]
        var memory: MemorySnapshot
        var peakTotalBytes: Int
        var memoryWarnings: Int
    }

    private let lock = NSLock()
    private var modeCounts: [ExecutionMode: Int] = [:]
    private var ineligibleCounts: [IneligibleReason: Int] = [:]
    private var initFailureCounts: [InitFailureReason: Int] = [:]
    private var runtimeFailures = 0
    private var firstTileMismatches = 0
    private var totalCpuPrepareSec: Double = 0
    private var totalGpuExecutionSec: Double = 0
    private var totalCpuWaitSec: Double = 0
    private var totalOutputCopySec: Double = 0
    private var tileCount = 0
    private var cacheStats: [CacheLayer: LayerStats] = [
        .rgbLut: LayerStats(),
        .hsvParams: LayerStats(),
        .grain: LayerStats()
    ]

    // Deduplicated MTLBuffer tracking by ObjectIdentifier.
    private var cacheBuffers: [ObjectIdentifier: Int] = [:]
    private var retainedBuffers: [ObjectIdentifier: (bytes: Int, refCount: Int)] = [:]
    private var tempBuffers: [ObjectIdentifier: (bytes: Int, refCount: Int)] = [:]
    private var cpuWorkspaceBytes = 0
    private var peakTotalBytes = 0
    private var memoryWarnings = 0

    static let totalPeakBudgetBytes = 64 * 1024 * 1024

    func reset() {
        lock.lock(); defer { lock.unlock() }
        modeCounts = [:]
        ineligibleCounts = [:]
        initFailureCounts = [:]
        runtimeFailures = 0
        firstTileMismatches = 0
        totalCpuPrepareSec = 0
        totalGpuExecutionSec = 0
        totalCpuWaitSec = 0
        totalOutputCopySec = 0
        tileCount = 0
        cacheStats = [.rgbLut: LayerStats(), .hsvParams: LayerStats(), .grain: LayerStats()]
        peakTotalBytes = currentMemoryLocked().totalBytes
        memoryWarnings = 0
    }

    func recordExecutionMode(_ mode: ExecutionMode) {
        lock.lock(); defer { lock.unlock() }
        modeCounts[mode, default: 0] += 1
    }

    func recordIneligible(_ reason: IneligibleReason) {
        lock.lock(); defer { lock.unlock() }
        ineligibleCounts[reason, default: 0] += 1
    }

    func recordInitFailure(_ reason: InitFailureReason) {
        lock.lock(); defer { lock.unlock() }
        initFailureCounts[reason, default: 0] += 1
    }

    func recordRuntimeFailure() {
        lock.lock(); defer { lock.unlock() }
        runtimeFailures += 1
    }

    func recordFirstTileMismatch() {
        lock.lock(); defer { lock.unlock() }
        firstTileMismatches += 1
    }

    func recordTileTiming(cpuPrepare: Double, gpuExecution: Double, cpuWait: Double, outputCopy: Double) {
        lock.lock(); defer { lock.unlock() }
        tileCount += 1
        totalCpuPrepareSec += max(0, cpuPrepare)
        totalGpuExecutionSec += max(0, gpuExecution)
        totalCpuWaitSec += max(0, cpuWait)
        totalOutputCopySec += max(0, outputCopy)
    }

    func recordCacheHit(_ layer: CacheLayer, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        var s = cacheStats[layer] ?? LayerStats()
        s.hits += 1
        s.savedUploadBytes += Int64(bytes)
        cacheStats[layer] = s
    }

    func recordCacheMiss(_ layer: CacheLayer) {
        lock.lock(); defer { lock.unlock() }
        var s = cacheStats[layer] ?? LayerStats()
        s.misses += 1
        cacheStats[layer] = s
    }

    func recordCacheEviction(_ layer: CacheLayer) {
        lock.lock(); defer { lock.unlock() }
        var s = cacheStats[layer] ?? LayerStats()
        s.evictions += 1
        cacheStats[layer] = s
    }

    func recordMemoryWarning() {
        lock.lock(); defer { lock.unlock() }
        memoryWarnings += 1
    }

    // MARK: - Deduplicated Memory Budget Tracking

    func trackCacheInsert(_ buffer: MTLBuffer) {
        lock.lock(); defer { lock.unlock() }
        cacheBuffers[ObjectIdentifier(buffer)] = buffer.length
        updatePeakLocked()
    }

    func trackCacheRemove(_ buffer: MTLBuffer) {
        lock.lock(); defer { lock.unlock() }
        cacheBuffers.removeValue(forKey: ObjectIdentifier(buffer))
    }

    func trackJobRetain(_ buffer: MTLBuffer, isPooled: Bool) {
        lock.lock(); defer { lock.unlock() }
        let id = ObjectIdentifier(buffer)
        if isPooled {
            let cur = retainedBuffers[id]
            retainedBuffers[id] = (buffer.length, (cur?.refCount ?? 0) + 1)
        } else {
            let cur = tempBuffers[id]
            tempBuffers[id] = (buffer.length, (cur?.refCount ?? 0) + 1)
        }
        updatePeakLocked()
    }

    func trackJobRelease(_ buffer: MTLBuffer, isPooled: Bool) {
        lock.lock(); defer { lock.unlock() }
        let id = ObjectIdentifier(buffer)
        if isPooled {
            if let cur = retainedBuffers[id] {
                if cur.refCount <= 1 { retainedBuffers.removeValue(forKey: id) }
                else { retainedBuffers[id] = (cur.bytes, cur.refCount - 1) }
            }
        } else {
            if let cur = tempBuffers[id] {
                if cur.refCount <= 1 { tempBuffers.removeValue(forKey: id) }
                else { tempBuffers[id] = (cur.bytes, cur.refCount - 1) }
            }
        }
    }

    func adjustCpuWorkspace(delta: Int) {
        lock.lock(); defer { lock.unlock() }
        cpuWorkspaceBytes = max(0, cpuWorkspaceBytes + delta)
        updatePeakLocked()
    }

    func canAllocateWithinPeakBudget(additionalBytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return currentMemoryLocked().totalBytes + additionalBytes <= Self.totalPeakBudgetBytes
    }

    func currentMemory() -> MemorySnapshot {
        lock.lock(); defer { lock.unlock() }
        return currentMemoryLocked()
    }

    private func currentMemoryLocked() -> MemorySnapshot {
        var resident = 0
        for (_, bytes) in cacheBuffers { resident += bytes }
        var evictedRetained = 0
        for (id, entry) in retainedBuffers where cacheBuffers[id] == nil {
            evictedRetained += entry.bytes
        }
        var temporary = 0
        for (id, entry) in tempBuffers where cacheBuffers[id] == nil && retainedBuffers[id] == nil {
            temporary += entry.bytes
        }
        return MemorySnapshot(
            residentCacheBytes: resident,
            evictedButRetainedBytes: evictedRetained,
            temporaryBufferBytes: temporary,
            cpuWorkspaceBytes: cpuWorkspaceBytes
        )
    }

    private func updatePeakLocked() {
        let total = currentMemoryLocked().totalBytes
        if total > peakTotalBytes { peakTotalBytes = total }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(
            modeCounts: modeCounts,
            ineligibleCounts: ineligibleCounts,
            initFailureCounts: initFailureCounts,
            runtimeFailures: runtimeFailures,
            firstTileMismatches: firstTileMismatches,
            totalCpuPrepareMs: totalCpuPrepareSec * 1000,
            totalGpuExecutionMs: totalGpuExecutionSec * 1000,
            totalCpuWaitMs: totalCpuWaitSec * 1000,
            totalOutputCopyMs: totalOutputCopySec * 1000,
            tileCount: tileCount,
            cache: cacheStats,
            memory: currentMemoryLocked(),
            peakTotalBytes: peakTotalBytes,
            memoryWarnings: memoryWarnings
        )
    }
}
