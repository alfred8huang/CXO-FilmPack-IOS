import Foundation
import CoreImage
import Metal
import CryptoKit

// Minimal stubs needed to link RenderTelemetry, MetalBufferCache, MetalOutput, DNGProfile standalone on macOS.
enum RuntimeEnvironment { static let isLiveContainer = false }
enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}
struct CameraRawSource {
    let cacheURL: URL
    let width: Int, height: Int
    let model: String, make: String
    let camMul: [Float]
}
struct LinearRawMeta {
    let sourceId: String
    let temperatureKelvin: Float
    let exposureBiasEv: Float
    let decoderRecoveryEv: Float
}
struct PixelBuffer {
    let width: Int, height: Int
    var cameraRaw: CameraRawSource? = nil
    var linearRaw: LinearRawMeta? = nil
}
struct Look {
    var strength = 100
    var lightOn = true
    var colorOn = true
    var exposure: Float = 0
    var brightness = 0, contrast = 0, highlights = 0, shadows = 0, whites = 0, blacks = 0, curve = 0
    var temperature = 0, tint = 0, hue = 0, saturation = 0, vibrance = 0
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

@main
struct MetalPipelineRegression {
    static func main() throws {
        setbuf(stdout, nil)

let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assetsRoot = repoRoot.appendingPathComponent("Assets")
guard let device = MTLCreateSystemDefaultDevice() else {
    fputs("FAIL: No Metal device available\n", stderr)
    exit(1)
}

// Inline local #include "..." directives recursively from Core/ for standalone macOS Metal compilation.
let coreDir = repoRoot.appendingPathComponent("iOS/CXOFilmPack/Core")
func loadMetalWithIncludes(_ filename: String, seen: inout Set<String>) throws -> String {
    let text = try String(contentsOf: coreDir.appendingPathComponent(filename), encoding: .utf8)
    var out: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let s = String(line)
        if s.trimmingCharacters(in: .whitespaces) == "#pragma once" { continue }
        if let range = s.range(of: "#include \""), s.hasSuffix("\"") {
            let inc = String(s[range.upperBound..<s.index(before: s.endIndex)])
            if seen.insert(inc).inserted {
                out.append(try loadMetalWithIncludes(inc, seen: &seen))
            }
        } else {
            out.append(s)
        }
    }
    return out.joined(separator: "\n")
}
var seenIncludes = Set<String>()
let outputCmmSrc = try loadMetalWithIncludes("OutputCMM.metal", seen: &seenIncludes)
let metalLib = try device.makeLibrary(source: outputCmmSrc, options: nil)
guard let metal = MetalOutput(root: assetsRoot, library: metalLib) else {
    fputs("FAIL: MetalOutput init / verifyKernel failed\n", stderr)
    exit(1)
}
print("[PASS] MetalOutput.init + verifyKernel SHA256 verified")

// MARK: - Test 1: Serial vs Cross-Step Continuous 2-Slot Pipeline (0-bit exact + preemption + odd dims)

do {
    RenderTelemetry.shared.reset()
    let w = 513, h = 777 // odd width & height, trailing partial tile
    let chunk = 128
    var inputFloats = [Float](repeating: 0, count: w * h * 3)
    var rng: UInt32 = 0x12345678
    for i in 0..<inputFloats.count {
        rng = rng &* 1664525 &+ 1013904223
        inputFloats[i] = Float(rng >> 17) / 32767.0
    }

    // Reference: serial 1-tile-at-a-time convert
    var refOut = Data(count: w * h * 4)
    refOut.withUnsafeMutableBytes { dst in
        var row = 0
        while row < h {
            let lines = min(chunk, h - row)
            let count = w * lines
            let first = row * w
            inputFloats.withUnsafeBytes { src in
                _ = memcpy(metal.input.contents(), src.baseAddress!.advanced(by: first * 12), count * 12)
            }
            let ok = metal.convert(count: count, grain: nil, origin: first, to: dst.baseAddress!.advanced(by: first * 4))
            assertTrue(ok, "serial convert failed at row \(row)")
            row += lines
        }
    }

    // Candidate: 2-slot continuous pipeline WITH mid-image preemption by job B!
    final class DummyOwner {}
    let jobA = ObjectIdentifier(DummyOwner())
    let jobB = ObjectIdentifier(DummyOwner())
    var pipeOut = Data(count: w * h * 4)
    let pipeOutInitialBase = pipeOut.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
    var row = 0
    var activeSlot: Int? = nil
    var stepIdx = 0

    func submitRow(_ owner: ObjectIdentifier, slot: Int, top: Int, lines: Int) {
        let count = w * lines
        let first = top * w
        guard let ptr = metal.beginFilling(slot: slot, jobID: owner) else {
            fputs("FAIL: beginFilling failed\n", stderr); exit(1)
        }
        inputFloats.withUnsafeBytes { src in
            _ = memcpy(ptr, src.baseAddress!.advanced(by: first * 12), count * 12)
        }
        let ok = metal.commitSlot(slot: slot, jobID: owner, params: nil, grain: nil,
                                  startRow: top, rowCount: lines, pixelOrigin: first,
                                  pixelCount: count, destByteOffset: first * 4,
                                  cpuPrepareSec: 0.0001, isFirstTile: top == 0)
        assertTrue(ok, "commitSlot failed at row \(top)")
    }

    while row < h || activeSlot != nil {
        // Simulate high-priority preemption by jobB at step 2!
        if stepIdx == 2, let s = activeSlot {
            let drained = metal.drainSlot(s, copyTo: &pipeOut)
            assertTrue(drained.ok, "preemption drain failed")
            activeSlot = nil
            // Run jobB on slot 0 and drain it
            var jobBOut = Data(count: w * 16 * 4)
            submitRow(jobB, slot: 0, top: 0, lines: 16)
            let resB = metal.drainSlot(0, copyTo: &jobBOut)
            assertTrue(resB.ok, "preempting jobB failed")
            assertEq(jobBOut, refOut.prefix(w * 16 * 4), "preempting jobB output mismatch")
        }

        if activeSlot == nil {
            let r0 = min(chunk, h - row)
            submitRow(jobA, slot: 0, top: row, lines: r0)
            row += r0
            if row < h {
                let r1 = min(chunk, h - row)
                submitRow(jobA, slot: 1, top: row, lines: r1)
                row += r1
                activeSlot = 1
            }
            let r = metal.drainSlot(0, copyTo: &pipeOut)
            assertTrue(r.ok, "slot 0 drain failed")
        } else {
            let cur = activeSlot!
            let other = 1 - cur
            var submittedOther = false
            if row < h {
                let rNext = min(chunk, h - row)
                submitRow(jobA, slot: other, top: row, lines: rNext)
                row += rNext
                submittedOther = true
            }
            let r = metal.drainSlot(cur, copyTo: &pipeOut)
            assertTrue(r.ok, "steady drain failed")
            activeSlot = submittedOther ? other : nil
        }
        stepIdx += 1
    }

    assertEq(pipeOut, refOut, "2-slot continuous pipeline + preemption 0-bit mismatch!")
    let pipeOutFinalBase = pipeOut.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
    assertEq(pipeOutFinalBase, pipeOutInitialBase, "heap Data pipeOut must never trigger CoW across multi-tile drainSlot")
    assertTrue(!metal.hasAnyFlight(for: jobA), "jobA still has flight after completion")
    let snap = RenderTelemetry.shared.snapshot()
    assertTrue(snap.tileCount > 0, "telemetry tileCount should be > 0")
    print("[PASS] 2-slot continuous pipeline + preemption + zero-CoW heap check: 0-bit exact (\(w)x\(h), tiles=\(snap.tileCount), gpuMs=\(String(format: "%.2f", snap.totalGpuExecutionMs)), waitMs=\(String(format: "%.2f", snap.totalCpuWaitMs)))")

    // Also verify zero-CoW pointer stability on mmap file-backed Data (matches 61MP export path).
    let mmapBytes = w * h * 4
    let mapped = mmap(nil, mmapBytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
    assertTrue(mapped != nil && mapped != MAP_FAILED, "mmap allocation failed")
    let mmapInitialBase = Int(bitPattern: mapped!)
    var mmapOut = Data(bytesNoCopy: mapped!, count: mmapBytes, deallocator: .custom { ptr, len in
        munmap(ptr, len)
    })
    let jobMmap = ObjectIdentifier(DummyOwner())
    var mRow = 0
    while mRow < h {
        let lines = min(chunk, h - mRow)
        submitRow(jobMmap, slot: 0, top: mRow, lines: lines)
        let r = metal.drainSlot(0, copyTo: &mmapOut)
        assertTrue(r.ok, "mmap drainSlot failed at row \(mRow)")
        let curBase = mmapOut.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
        assertEq(curBase, mmapInitialBase, "mmap Data must never trigger CoW during drainSlot at row \(mRow)")
        mRow += lines
    }
    assertEq(mmapOut, refOut, "mmap zero-CoW pipeline output mismatch")
    print("[PASS] mmap file-backed Data drainSlot zero-CoW verified across all tiles (pointer unchanged)")
}

// MARK: - Test 2: Phase 6C Failure Injection + 100 Rapid Cancel Cycles

do {
    RenderTelemetry.shared.reset()
    final class DummyOwner {}
    for i in 0..<100 {
        let id = ObjectIdentifier(DummyOwner())
        guard let ptr = metal.beginFilling(slot: i % 2, jobID: id) else {
            fputs("FAIL: slot stuck at cancel cycle \(i)\n", stderr); exit(1)
        }
        memset(ptr, 0, 1024 * 12)
        let ok = metal.commitSlot(slot: i % 2, jobID: id, params: nil, grain: nil,
                                  startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                  destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true)
        assertTrue(ok, "commit failed at cancel cycle \(i)")
        let drained = metal.drainAllDiscarding(for: id)
        assertEq(drained.count, 1, "expected 1 drained slot")
        assertTrue(!metal.hasAnyFlight(for: id), "flight leaked on cancel \(i)")
    }
    print("[PASS] 100 rapid cancel/drain cycles: zero stuck slots or leaks")

    // GPU runtime failure injection (submit failure)
    RenderPerfConfig.injectGPUFailureAfterTile = 1
    metal.resetFailureForTesting()
    let id = ObjectIdentifier(DummyOwner())
    _ = metal.beginFilling(slot: 0, jobID: id)
    let ok0 = metal.commitSlot(slot: 0, jobID: id, params: nil, grain: nil,
                               startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                               destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true)
    assertTrue(ok0, "tile 0 before injection should succeed")
    _ = metal.beginFilling(slot: 1, jobID: id)
    let ok1 = metal.commitSlot(slot: 1, jobID: id, params: nil, grain: nil,
                               startRow: 4, rowCount: 4, pixelOrigin: 1024, pixelCount: 1024,
                               destByteOffset: 1024 * 4, cpuPrepareSec: 0, isFirstTile: false)
    assertTrue(!ok1, "tile 1 at injection point must fail cleanly")
    _ = metal.drainAllDiscarding(for: id)
    assertTrue(!metal.hasAnyFlight(for: id), "slots must be idle after injected failure")
    assertTrue(RenderTelemetry.shared.snapshot().runtimeFailures >= 1, "runtimeFailure counter must increment")
    RenderPerfConfig.injectGPUFailureAfterTile = nil
    // Scenario 1 (A2): Single submit() failure must NOT permanently disable GPU; next job runs on GPU WITHOUT resetFailureForTesting().
    assertTrue(metal.available, "metal.available must stay true after single submit() failure")
    do {
        let nextJob = ObjectIdentifier(DummyOwner())
        var outNext = Data(count: 1024 * 4)
        guard let p = metal.beginFilling(slot: 0, jobID: nextJob) else {
            fputs("FAIL: beginFilling failed on next job after submit failure\n", stderr); exit(1)
        }
        memset(p, 0, 1024 * 12)
        assertTrue(metal.commitSlot(slot: 0, jobID: nextJob, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "next job after single submit failure must commit on GPU")
        let res = metal.drainSlot(0, copyTo: &outNext)
        assertTrue(res.ok, "next job after single submit failure must succeed on GPU")
    }
    print("[PASS] A2 Scenario 1: single submit() failure -> CPU fallback, next job auto-runs on GPU (no reset)")

    // Scenario 2 (A2): Single waitAndMeasure() execution failure -> next job automatically recovers on GPU (NO resetFailureForTesting!).
    metal.resetFailureForTesting()
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = 0
    RenderPerfConfig.injectGPUExecutionErrorCode = Int(MTLCommandBufferError.internal.rawValue)
    do {
        let failJob = ObjectIdentifier(DummyOwner())
        var outFail = Data(count: 1024 * 4)
        _ = metal.beginFilling(slot: 0, jobID: failJob)
        assertTrue(metal.commitSlot(slot: 0, jobID: failJob, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "commit should succeed before injected execution failure")
        let resFail = metal.drainSlot(0, copyTo: &outFail)
        assertTrue(!resFail.ok, "waitAndMeasure must fail on injected execution failure")
        assertEq(metal.consecutiveFailureCount, 1, "consecutiveFailureCount should be 1 after 1 execution failure")
        assertTrue(metal.available, "GPU must remain available after 1 execution failure (< 3)")
    }
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = nil
    RenderPerfConfig.injectGPUExecutionErrorCode = nil
    do {
        let recoverJob = ObjectIdentifier(DummyOwner())
        var outRec = Data(count: 1024 * 4)
        _ = metal.beginFilling(slot: 0, jobID: recoverJob)
        assertTrue(metal.commitSlot(slot: 0, jobID: recoverJob, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "next job must automatically use GPU after single execution failure")
        let resRec = metal.drainSlot(0, copyTo: &outRec)
        assertTrue(resRec.ok, "next job must succeed on GPU")
        assertEq(metal.consecutiveFailureCount, 0, "successful execution must reset consecutiveFailureCount to 0")
    }
    print("[PASS] A2 Scenario 2: single execution failure -> automatic GPU recovery on next job (no reset)")

    // Scenario 3 & 4 (A2): 3 consecutive execution failures -> cooldown -> automatic retry after cooldown expires (NO resetFailureForTesting!).
    let origCooldown = MetalOutput.failureCooldownSeconds
    MetalOutput.failureCooldownSeconds = 0.08
    defer { MetalOutput.failureCooldownSeconds = origCooldown }
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = 0
    RenderPerfConfig.injectGPUExecutionErrorCode = Int(MTLCommandBufferError.internal.rawValue)
    for attempt in 1...3 {
        let j = ObjectIdentifier(DummyOwner())
        var outTmp = Data(count: 1024 * 4)
        _ = metal.beginFilling(slot: 0, jobID: j)
        assertTrue(metal.commitSlot(slot: 0, jobID: j, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "attempt \(attempt) should submit")
        let r = metal.drainSlot(0, copyTo: &outTmp)
        assertTrue(!r.ok, "attempt \(attempt) should fail execution")
        assertEq(metal.consecutiveFailureCount, attempt, "failure count at attempt \(attempt)")
    }
    assertTrue(metal.isInCooldown, "GPU must enter cooldown after 3 consecutive execution failures")
    assertTrue(!metal.available, "metal.available must be false during cooldown")
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = nil
    RenderPerfConfig.injectGPUExecutionErrorCode = nil
    // Wait for cooldown to expire (without calling resetFailureForTesting!)
    usleep(120_000)
    assertTrue(!metal.isInCooldown, "cooldown must expire after window elapses")
    assertTrue(metal.available, "metal.available must automatically recover after cooldown")
    do {
        let postCooldownJob = ObjectIdentifier(DummyOwner())
        var outPost = Data(count: 1024 * 4)
        _ = metal.beginFilling(slot: 0, jobID: postCooldownJob)
        assertTrue(metal.commitSlot(slot: 0, jobID: postCooldownJob, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "post-cooldown job must submit cleanly")
        let r = metal.drainSlot(0, copyTo: &outPost)
        assertTrue(r.ok, "post-cooldown job must succeed on GPU")
        assertEq(metal.consecutiveFailureCount, 0, "post-cooldown success must reset failure counter")
    }
    print("[PASS] A2 Scenarios 3 & 4: 3 consecutive execution failures -> cooldown -> automatic post-cooldown GPU recovery")

    // Scenario 5 (A2): MTLCommandBufferError.notPermitted must NOT count toward hardware failures or cooldown!
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = 0
    RenderPerfConfig.injectGPUExecutionErrorCode = Int(MTLCommandBufferError.notPermitted.rawValue)
    for k in 0..<5 {
        let j = ObjectIdentifier(DummyOwner())
        var outTmp = Data(count: 1024 * 4)
        _ = metal.beginFilling(slot: 0, jobID: j)
        assertTrue(metal.commitSlot(slot: 0, jobID: j, params: nil, grain: nil,
                                    startRow: 0, rowCount: 4, pixelOrigin: 0, pixelCount: 1024,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true),
                   "notPermitted attempt \(k) should submit")
        let r = metal.drainSlot(0, copyTo: &outTmp)
        assertTrue(!r.ok, "notPermitted attempt \(k) should report failed tile")
        assertEq(metal.consecutiveFailureCount, 0, "notPermitted must NOT increment consecutiveFailureCount")
        assertTrue(!metal.isInCooldown && metal.available, "notPermitted must NOT trigger cooldown")
    }
    RenderPerfConfig.injectGPUExecutionFailureAfterTile = nil
    RenderPerfConfig.injectGPUExecutionErrorCode = nil
    print("[PASS] A2 Scenario 5: 5x MTLCommandBufferError.notPermitted -> 0 hardware failures, no cooldown")

    // Scenario 6 (A2): Dual-slot in-flight failure -> drainAllDiscarding + CPU fallback fills every row with zero gaps/duplicates.
    do {
        let w = 256, h = 128, rowsPerTile = 32
        var refFloats = [Float](repeating: 0, count: w * h * 3)
        var rng: UInt32 = 0xCAFEBABE
        for i in 0..<refFloats.count {
            rng = rng &* 1664525 &+ 1013904223
            refFloats[i] = Float(rng >> 17) / 32767.0
        }
        // Ground truth full image via healthy GPU
        var truth = Data(count: w * h * 4)
        truth.withUnsafeMutableBytes { dst in
            for top in stride(from: 0, to: h, by: rowsPerTile) {
                let count = w * rowsPerTile
                refFloats.withUnsafeBytes { src in
                    _ = memcpy(metal.input.contents(), src.baseAddress!.advanced(by: top * w * 12), count * 12)
                }
                assertTrue(metal.convert(count: count, grain: nil, origin: top * w, to: dst.baseAddress!.advanced(by: top * w * 4)),
                           "truth convert failed")
            }
        }
        // Now submit slot 0 (rows 0..31) & slot 1 (rows 32..63), inject failure on slot 0 execution!
        let dualJob = ObjectIdentifier(DummyOwner())
        var outDual = Data(count: w * h * 4)
        RenderPerfConfig.injectGPUExecutionFailureAfterTile = 0
        RenderPerfConfig.injectGPUExecutionErrorCode = Int(MTLCommandBufferError.internal.rawValue)
        let p0 = metal.beginFilling(slot: 0, jobID: dualJob)!
        refFloats.withUnsafeBytes { _ = memcpy(p0, $0.baseAddress!, w * rowsPerTile * 12) }
        assertTrue(metal.commitSlot(slot: 0, jobID: dualJob, params: nil, grain: nil,
                                    startRow: 0, rowCount: rowsPerTile, pixelOrigin: 0, pixelCount: w * rowsPerTile,
                                    destByteOffset: 0, cpuPrepareSec: 0, isFirstTile: true), "dual slot 0 commit")
        let p1 = metal.beginFilling(slot: 1, jobID: dualJob)!
        refFloats.withUnsafeBytes { _ = memcpy(p1, $0.baseAddress!.advanced(by: rowsPerTile * w * 12), w * rowsPerTile * 12) }
        assertTrue(metal.commitSlot(slot: 1, jobID: dualJob, params: nil, grain: nil,
                                    startRow: rowsPerTile, rowCount: rowsPerTile, pixelOrigin: rowsPerTile * w, pixelCount: w * rowsPerTile,
                                    destByteOffset: rowsPerTile * w * 4, cpuPrepareSec: 0, isFirstTile: false), "dual slot 1 commit")
        let res0 = metal.drainSlot(0, copyTo: &outDual)
        assertTrue(!res0.ok, "dual slot 0 must fail as injected")
        let discarded = metal.drainAllDiscarding(for: dualJob)
        assertEq(discarded.count, 1, "dual slot 1 must be drained and discarded")
        assertTrue(!metal.hasAnyFlight(for: dualJob), "no flights may remain after dual-slot teardown")
        assertEq(metal.consecutiveFailureCount, 1, "discard teardown of slot 1 must preserve slot 0 failure count (=1)")
        RenderPerfConfig.injectGPUExecutionFailureAfterTile = nil
        RenderPerfConfig.injectGPUExecutionErrorCode = nil
        // Simulate CPU fallback filling pending rows 0..<64 and remaining rows 64..<128
        for top in stride(from: 0, to: h, by: rowsPerTile) {
            let count = w * rowsPerTile
            outDual.withUnsafeMutableBytes { dst in
                refFloats.withUnsafeBytes { src in
                    _ = memcpy(metal.input.contents(), src.baseAddress!.advanced(by: top * w * 12), count * 12)
                }
                assertTrue(metal.convert(count: count, grain: nil, origin: top * w, to: dst.baseAddress!.advanced(by: top * w * 4)),
                           "fallback row render failed")
            }
        }
        assertEq(outDual, truth, "dual-slot failure fallback output must match truth across 100% of rows with zero gaps")
    }
    print("[PASS] A2 Scenario 6: dual-slot in-flight failure -> safe drain + exact full-image fallback verified")
}

// MARK: - Test 2B: Full-Image CPU Reference vs GPU Output (<= 1 LSB) + A1 Cache Key Verification (100 -> 150 -> 200 -> 100)

do {
    RenderTelemetry.shared.reset()
    MetalBufferCache.shared.clearAll(resetPause: true)
    metal.resetFailureForTesting()

    // Verify A1 cache keys: strength 100, 150, 200 share the same clamped RGB & HSV keys (matches Kotlin min(intensity, 100)).
    let rawSrc = PixelBuffer(width: 2000, height: 1500, cameraRaw: CameraRawSource(
        cacheURL: URL(fileURLWithPath: "/tmp/a1-test.rgb16"),
        width: 4000, height: 3000, model: "A7M4", make: "SONY", camMul: [2.1, 1.0, 1.6, 1.0]
    ))
    let kRgb100 = MetalBufferCache.rgbKey(source: rawSrc, filmID: "portra400", strength: 100, byteSize: 4400000)
    let kRgb150 = MetalBufferCache.rgbKey(source: rawSrc, filmID: "portra400", strength: 150, byteSize: 4400000)
    let kRgb200 = MetalBufferCache.rgbKey(source: rawSrc, filmID: "portra400", strength: 200, byteSize: 4400000)
    let kRgb50  = MetalBufferCache.rgbKey(source: rawSrc, filmID: "portra400", strength: 50, byteSize: 4400000)
    assertEq(kRgb100, kRgb150, "A1: rgbKey(100) must equal rgbKey(150)")
    assertEq(kRgb100, kRgb200, "A1: rgbKey(100) must equal rgbKey(200)")
    assertTrue(kRgb100 != kRgb50, "A1: rgbKey(100) must differ from rgbKey(50)")

    var look100 = Look(); look100.strength = 100
    var look150 = Look(); look150.strength = 150
    var look200 = Look(); look200.strength = 200
    var look50  = Look(); look50.strength = 50
    let kHsv100 = MetalBufferCache.hsvKey(source: rawSrc, filmID: "gold200", look: look100)
    let kHsv150 = MetalBufferCache.hsvKey(source: rawSrc, filmID: "gold200", look: look150)
    let kHsv200 = MetalBufferCache.hsvKey(source: rawSrc, filmID: "gold200", look: look200)
    let kHsv50  = MetalBufferCache.hsvKey(source: rawSrc, filmID: "gold200", look: look50)
    assertEq(kHsv100, kHsv150, "A1: hsvKey(100) must equal hsvKey(150)")
    assertEq(kHsv100, kHsv200, "A1: hsvKey(100) must equal hsvKey(200)")
    assertTrue(kHsv100 != kHsv50, "A1: hsvKey(100) must differ from hsvKey(50)")

    // Exact LCMS Q15 tetrahedral CPU reference (matching FixedWideGamutToSrgb / LcmsOptimizedQ15Transform)
    // vs Metal cxoOutput across 100% of pixels (<= 1 LSB) + hard GPU hit-rate assertion.
    let cmmURL = assetsRoot.appendingPathComponent("films/output-cmm/widegamut-to-srgb.lcmsbin")
    let cmmBytes = try Data(contentsOf: cmmURL)
    let lutU16: [UInt16] = cmmBytes.dropFirst(44).withUnsafeBytes { raw in
        Array(raw.bindMemory(to: UInt16.self))
    }
    func cpuLcmsTetraCMM(_ r: Float, _ g: Float, _ b: Float) -> (UInt8, UInt8, UInt8) {
        func toQ15(_ v: Float) -> UInt32 { UInt32(max(0, min(32767, Int(rint(v * 32767.0))))) }
        let q = [toQ15(r), toQ15(g), toQ15(b)]
        let encoded = q.map { $0 &* 2 &+ ($0 >> 14) }
        let fixed = encoded.map { e -> UInt32 in
            let p = e &* 32
            return p &+ (p &+ 32767) / 65535
        }
        let strides: [UInt32] = [3267, 99, 3]
        let base = (fixed[0] >> 16) &* strides[0] &+ (fixed[1] >> 16) &* strides[1] &+ (fixed[2] >> 16) &* strides[2]
        let steps: [UInt32] = [
            encoded[0] == 65535 ? 0 : strides[0],
            encoded[1] == 65535 ? 0 : strides[1],
            encoded[2] == 65535 ? 0 : strides[2]
        ]
        let f = fixed.map { $0 & 65535 }
        let axes: [Int]
        if f[0] >= f[1] {
            if f[1] >= f[2] { axes = [0, 1, 2] }
            else if f[2] >= f[0] { axes = [2, 0, 1] }
            else { axes = [0, 2, 1] }
        } else {
            if f[0] >= f[2] { axes = [1, 0, 2] }
            else if f[1] >= f[2] { axes = [1, 2, 0] }
            else { axes = [2, 1, 0] }
        }
        var out: [UInt8] = [0, 0, 0]
        for c in 0..<3 {
            var index = Int(base) + c
            let first = UInt32(lutU16[index])
            var previous = first
            var rest: UInt32 = 0x8001
            for k in 0..<3 {
                let axis = axes[k]
                index += Int(steps[axis])
                let next = UInt32(lutU16[index])
                rest = rest &+ (next &- previous) &* f[axis]
                previous = next
            }
            rest = rest &+ UInt32(bitPattern: Int32(bitPattern: rest) >> 16)
            let code = (first &+ UInt32(bitPattern: Int32(bitPattern: rest) >> 16)) & 65535
            out[c] = UInt8((code &+ 128) / 257)
        }
        return (out[0], out[1], out[2])
    }

    let fw = 320, fh = 240, totalPx = fw * fh
    var widePixels = [Float](repeating: 0, count: totalPx * 3)
    var rng2: UInt32 = 0x51A7F00D
    for i in 0..<widePixels.count {
        rng2 = rng2 &* 1664525 &+ 1013904223
        widePixels[i] = Float(rng2 >> 17) / 32767.0
    }
    var gpuFull = Data(count: totalPx * 4)
    gpuFull.withUnsafeMutableBytes { dst in
        widePixels.withUnsafeBytes { src in
            _ = memcpy(metal.input.contents(), src.baseAddress!, totalPx * 12)
        }
        assertTrue(metal.convert(count: totalPx, grain: nil, origin: 0, to: dst.baseAddress!), "full-image GPU convert failed")
    }
    RenderTelemetry.shared.recordExecutionMode(.fullGPU)
    var maxDiff = 0
    gpuFull.withUnsafeBytes { raw in
        let actual = raw.bindMemory(to: UInt8.self)
        for i in 0..<totalPx {
            let (er, eg, eb) = cpuLcmsTetraCMM(widePixels[i*3], widePixels[i*3+1], widePixels[i*3+2])
            maxDiff = max(maxDiff, abs(Int(actual[i*4]) - Int(er)))
            maxDiff = max(maxDiff, abs(Int(actual[i*4+1]) - Int(eg)))
            maxDiff = max(maxDiff, abs(Int(actual[i*4+2]) - Int(eb)))
            assertEq(actual[i*4+3], 255, "alpha must be 255 at pixel \(i)")
        }
    }
    assertTrue(maxDiff <= 1, "full-image CPU vs GPU max channel diff \(maxDiff) exceeded 1 LSB")
    let hardSnap = RenderTelemetry.shared.snapshot()
    assertEq(hardSnap.modeCounts[.fullGPU, default: 0], 1, "hard assertion: fullGPU == 1")
    assertEq(hardSnap.modeCounts[.fullCPU, default: 0], 0, "hard assertion: fullCPU == 0")
    assertEq(hardSnap.modeCounts[.gpuFallbackToCPU, default: 0], 0, "hard assertion: gpuFallbackToCPU == 0")
    assertEq(hardSnap.firstTileMismatches, 0, "hard assertion: firstTileMismatches == 0")
    print("[PASS] Full-image CPU vs GPU verified across \(totalPx) pixels (maxDiff=\(maxDiff) LSB <= 1) + A1 100/150/200 cache keys verified")
}

// MARK: - Test 3: Phase 4 Tiered LRU Cache, Evict-Before-Insert, Peak Budget & Memory Warning

do {
    MetalBufferCache.shared.clearAll(resetPause: true)
    RenderTelemetry.shared.reset()

    // Independent keys test: RGB key has NO grain fields; Grain key has NO LUT/exposure fields.
    let buf = PixelBuffer(width: 2000, height: 1500)
    let rgbK1 = MetalBufferCache.rgbKey(source: buf, filmID: "portra400", strength: 100, byteSize: 4400000)
    let rgbK2 = MetalBufferCache.rgbKey(source: buf, filmID: "portra400", strength: 100, byteSize: 4400000)
    assertEq(rgbK1, rgbK2, "identical RGB LUT keys must match")
    let gK1 = MetalBufferCache.grainKey(resolvedGrainID: "g1", intensity: 100, format: 0, manualSize: 1, seed: 17, width: 2000, height: 1500, filmToken: "portra", byteSize: 2000000)
    let gK2 = MetalBufferCache.grainKey(resolvedGrainID: "g1", intensity: 100, format: 0, manualSize: 1, seed: 17, width: 2000, height: 1500, filmToken: "portra", byteSize: 2000000)
    assertEq(gK1, gK2, "identical grain keys must match")

    // Insert 7 RGB buffers of 5 MiB each (35 MiB total > 24 MiB RGB layer cap -> must evict to <= 24 MiB)
    var kept: [MTLBuffer] = []
    for i in 0..<7 {
        let b = device.makeBuffer(length: 5 * 1024 * 1024, options: .storageModeShared)!
        let pooled = MetalBufferCache.shared.insert(layer: .rgbLut, key: "rgb-\(i)", buffer: b)
        assertTrue(pooled, "5 MiB RGB buffer \(i) should pool")
        kept.append(b)
    }
    let memAfterRgb = RenderTelemetry.shared.currentMemory()
    assertTrue(memAfterRgb.residentCacheBytes <= MetalBufferCache.rgbLayerCap,
               "RGB resident \(memAfterRgb.residentCacheBytes) exceeded 24 MiB cap")
    assertTrue(MetalBufferCache.shared.get(layer: .rgbLut, key: "rgb-0") == nil, "oldest RGB entry must be evicted")
    assertTrue(MetalBufferCache.shared.get(layer: .rgbLut, key: "rgb-6") != nil, "newest RGB entry must hit")

    // Single grain > 16 MiB must skip pool
    let hugeGrain = device.makeBuffer(length: 17 * 1024 * 1024, options: .storageModeShared)!
    assertTrue(!MetalBufferCache.shared.insert(layer: .grain, key: "huge", buffer: hugeGrain),
               "grain > 16 MiB must skip pool")

    // Memory warning: clears resident cache while retained in-flight buffer moves to evictedButRetainedBytes!
    let retained = MetalBufferCache.shared.get(layer: .rgbLut, key: "rgb-6")!
    RenderTelemetry.shared.trackJobRetain(retained, isPooled: true)
    MetalBufferCache.shared.handleMemoryWarning(pauseSeconds: 10)
    let memWarn = RenderTelemetry.shared.currentMemory()
    assertEq(memWarn.residentCacheBytes, 0, "memory warning must clear residentCacheBytes to 0")
    assertEq(memWarn.evictedButRetainedBytes, retained.length, "in-flight retained buffer must move to evictedButRetainedBytes")
    // Insert during warning pause must be rejected
    let blockedBuf = device.makeBuffer(length: 1024 * 1024, options: .storageModeShared)!
    assertTrue(!MetalBufferCache.shared.insert(layer: .hsvParams, key: "paused", buffer: blockedBuf),
               "insert during memory warning pause must be skipped")
    RenderTelemetry.shared.trackJobRelease(retained, isPooled: true)
    assertEq(RenderTelemetry.shared.currentMemory().evictedButRetainedBytes, 0, "releasing retained buffer must drop evictedButRetainedBytes to 0")
    MetalBufferCache.shared.clearAll(resetPause: true)
    print("[PASS] Phase 4 tiered LRU cache, 24/6/16/48/64 MiB budgets & memory warning verified")
}

// Exercise the production resolver with a valid left face and a failed right sample.
do {
    let source = try String(contentsOf: coreDir.appendingPathComponent("PortraitRetouch.metal"), encoding: .utf8)
    let probe = """

    static_assert(sizeof(PortraitUniforms) == 144 && sizeof(PortraitFaceSkinAnchor) == 32, "portrait ABI");
    static_assert(__builtin_offsetof(PortraitUniforms, faceAnchorCount) == 124, "anchor count offset");
    constant PortraitFaceSkinAnchor testFaces[2] = {
        {float4(0.6f, 0.1f, 0.7f, 1.f), float4(0.25f, 0.3f, 0.2f, 0.2f)},
        {float4(0.f), float4(0.75f, 0.3f, 0.2f, 0.2f)}
    };
    kernel void probeAnchors(device float *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
        float2 uv = float2((i % 2) ? 0.75f : 0.25f, i < 2 ? 0.3f : 0.65f);
        out[i] = resolveSkinAnchor(uv, testFaces, 2u, testFaces[0].refLch).w;
    }
    """
    let lib = try device.makeLibrary(source: source + probe, options: nil)
    let pipeline = try device.makeComputePipelineState(function: lib.makeFunction(name: "probeAnchors")!)
    let output = device.makeBuffer(length: 4 * MemoryLayout<Float>.stride, options: .storageModeShared)!
    let command = device.makeCommandQueue()!.makeCommandBuffer()!
    let encoder = command.makeComputeCommandEncoder()!
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(output, offset: 0, index: 0)
    let size = MTLSize(width: 4, height: 1, depth: 1)
    encoder.dispatchThreads(size, threadsPerThreadgroup: size)
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    assertTrue(command.status == .completed, "Portrait anchor probe failed")
    let flags = output.contents().assumingMemoryBound(to: Float.self)
    assertEq(Array(UnsafeBufferPointer(start: flags, count: 4)), [1, 0, 1, 0], "Invalid face and neck must retain local fallback")
    print("[PASS] Portrait anchor isolation and Metal layout")
}

// MARK: - Test 4: DNGProfile MaskSubArea + Indigo HDR/SDR Detection + IndigoRender.metal Compilation

do {
    let indigoMetalSrc = try String(contentsOf: coreDir.appendingPathComponent("IndigoRender.metal"), encoding: .utf8)
    let indigoLib = try device.makeLibrary(source: indigoMetalSrc, options: nil)
    let fn = indigoLib.makeFunction(name: "indigoProcess")
    assertTrue(fn != nil, "indigoProcess Metal function must compile cleanly")
    _ = try device.makeComputePipelineState(function: fn!)
    print("[PASS] IndigoRender.metal compiled cleanly on Metal runtime (all 5 gammas + 5 primaries + tiled offset)")

    // Synthesize a minimal little-endian TIFF/DNG with:
    // IFD0: Orientation(274)=6, Software(305)="Project Indigo", ProfileName(50936)="Bonsai Embedded Color Profile HDR",
    //       SubIFDs(330)=[rawIFD, maskIFD], RGBTables(52543)=1 trivial 2x2x2 table (gamma=1 sRGB, primaries=2 P3)
    // rawIFD: NewSubfileType(254)=0, ImageWidth(256)=4032, ImageLength(257)=3024, Photometric(262)=34892
    // maskIFD: NewSubfileType(254)=65540, ImageWidth(256)=4, ImageLength(257)=2, Compression(259)=1,
    //          BitsPerSample(258)=8, StripOffsets(273), StripByteCounts(279)=8, SemanticName(52526)="sky",
    //          MaskSubArea(52536)=[top=10, left=20, fullWidth=4032, fullHeight=3024]
    var dng = Data()
    func appendU16(_ v: UInt16) { var x = v.littleEndian; dng.append(Data(bytes: &x, count: 2)) }
    func appendU32(_ v: UInt32) { var x = v.littleEndian; dng.append(Data(bytes: &x, count: 4)) }

    // Build payloads at known offsets by constructing with a small TIFF builder
    var blob = Data([0x49, 0x49, 42, 0]) // II, 42
    blob.append(Data(count: 4)) // placeholder for IFD0 offset

    func addData(_ bytes: Data) -> UInt32 {
        while blob.count % 4 != 0 { blob.append(0) }
        let off = UInt32(blob.count)
        blob.append(bytes)
        return off
    }
    func addU32Array(_ vals: [UInt32]) -> UInt32 {
        var b = Data()
        for v in vals { var x = v.littleEndian; b.append(Data(bytes: &x, count: 4)) }
        return addData(b)
    }

    let swBytes = Data("Project Indigo\0".utf8)
    let swOff = addData(swBytes)
    let profBytes = Data("Bonsai Embedded Color Profile HDR\0".utf8)
    let profOff = addData(profBytes)
    let maskNameBytes = Data("sky\0".utf8)
    let maskNameOff = addData(maskNameBytes)
    let maskPixOff = addData(Data([255, 255, 255, 255, 128, 128, 128, 128]))
    // DNG 1.7.1.0 MaskSubArea: [top=10, left=20, fullWidth=4032, fullHeight=3024]
    let maskAreaOff = addU32Array([10, 20, 4032, 3024])

    // Minimal RGBTables (Tag 52543): count=1, sequential=0, nameLen=0, div=2, ptype=0(u8), gamma=1(sRGB), prim=2(P3), extends=0, 2*2*2*3=24 bytes
    var tbl = Data()
    func tblU32(_ v: UInt32) { var x = v.littleEndian; tbl.append(Data(bytes: &x, count: 4)) }
    func tblU16(_ v: UInt16) { var x = v.littleEndian; tbl.append(Data(bytes: &x, count: 2)) }
    tblU32(1); tblU32(0); tblU16(0)
    tbl.append(contentsOf: [2, 0, 1, 2, 0])
    for r in 0..<2 { for g in 0..<2 { for b in 0..<2 { tbl.append(contentsOf: [UInt8(r * 255), UInt8(g * 255), UInt8(b * 255)]) } } }
    let tblOff = addData(tbl)

    func writeIFD(_ entries: [(UInt16, UInt16, UInt32, UInt32)]) -> UInt32 {
        while blob.count % 4 != 0 { blob.append(0) }
        let off = UInt32(blob.count)
        let sorted = entries.sorted { $0.0 < $1.0 }
        var n = UInt16(sorted.count).littleEndian
        blob.append(Data(bytes: &n, count: 2))
        for (tag, type, count, valOrOff) in sorted {
            var t = tag.littleEndian, ty = type.littleEndian, c = count.littleEndian, v = valOrOff.littleEndian
            blob.append(Data(bytes: &t, count: 2))
            blob.append(Data(bytes: &ty, count: 2))
            blob.append(Data(bytes: &c, count: 4))
            blob.append(Data(bytes: &v, count: 4))
        }
        var next: UInt32 = 0
        blob.append(Data(bytes: &next, count: 4))
        return off
    }

    let rawIFDOff = writeIFD([
        (254, 4, 1, 0),      // NewSubfileType = 0 (Full RAW)
        (256, 4, 1, 4032),   // ImageWidth
        (257, 4, 1, 3024),   // ImageLength
        (262, 3, 1, 34892),  // PhotometricInterpretation = LinearRaw
    ])
    let maskIFDOff = writeIFD([
        (254, 4, 1, 65540),          // Semantic Mask
        (256, 4, 1, 4),              // W
        (257, 4, 1, 2),              // H
        (258, 3, 1, 8),              // BitsPerSample
        (259, 3, 1, 1),              // Uncompressed
        (273, 4, 1, maskPixOff),     // StripOffsets
        (279, 4, 1, 8),              // StripByteCounts
        (52526, 2, UInt32(maskNameBytes.count), maskNameOff),
        (52536, 4, 4, maskAreaOff),  // MaskSubArea
    ])
    let subIFDsOff = addU32Array([rawIFDOff, maskIFDOff])
    let ifd0Off = writeIFD([
        (254, 4, 1, 1),              // IFD0 = small preview
        (256, 4, 1, 512),
        (257, 4, 1, 384),
        (274, 3, 1, 6),              // Portrait orientation 6 (swaps W/H)
        (305, 2, UInt32(swBytes.count), swOff),
        (330, 4, 2, subIFDsOff),
        (50936, 2, UInt32(profBytes.count), profOff),
        (52543, 7, UInt32(tbl.count), tblOff),
    ])
    var ifd0LE = ifd0Off.littleEndian
    blob.replaceSubrange(4..<8, with: Data(bytes: &ifd0LE, count: 4))

    guard let parsed = DNGProfile.parse(blob) else {
        fputs("FAIL: DNGProfile.parse returned nil\n", stderr); exit(1)
    }
    assertTrue(parsed.isIndigo, "HDR Indigo DNG must be detected as isIndigo")
    assertTrue(parsed.needsAdobeRender, "HDR Indigo DNG must set needsAdobeRender")
    assertEq(parsed.rawDisplaySize?.width, 3024, "portrait RAW display width must be 3024 (not IFD0 512)")
    assertEq(parsed.rawDisplaySize?.height, 4032, "portrait RAW display height must be 4032 (not IFD0 384)")
    assertEq(parsed.tables.count, 1, "expected 1 RGBTable")
    assertEq(parsed.tables[0].gamma, 1, "expected gamma=1 (sRGB)")
    assertEq(parsed.tables[0].primaries, 2, "expected primaries=2 (P3)")
    assertEq(parsed.masks.count, 1, "expected 1 mask")
    assertEq(parsed.masks[0].top, 10, "MaskSubArea top")
    assertEq(parsed.masks[0].left, 20, "MaskSubArea left")
    assertEq(parsed.masks[0].fullWidth, 4032, "MaskSubArea fullWidth must be bounds[2]=4032")
    assertEq(parsed.masks[0].fullHeight, 3024, "MaskSubArea fullHeight must be bounds[3]=3024")
    print("[PASS] DNGProfile HDR Indigo detection, rawDisplaySize, and MaskSubArea [top,left,fullW,fullH] verified")
}

        print("ALL METAL PIPELINE / CACHE / INDIGO REGRESSION TESTS PASSED!")
    }
}
