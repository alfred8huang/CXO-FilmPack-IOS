import Foundation
import Darwin
import Accelerate
import CoreImage
import ImageIO
#if canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers
#if canImport(CxoShared)
import CxoShared
#endif
#if canImport(CxoRaw)
import CxoRaw
#endif

enum RuntimeEnvironment {
    /// True when running inside LiveContainer (guest binary loaded via `dlopen` into the host process).
    /// Sideloaded LiveContainer hosts share memory with the host app, typically lack
    /// `increased-memory-limit`, and are sensitive to static `libomp` worker threads.
    static let isLiveContainer: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["LC_HOME_PATH"] != nil || env["LIVECONTAINER_RUNNING"] != nil || env["CXO_LIVECONTAINER"] == "1" {
            return true
        }
        let bundlePath = Bundle.main.bundlePath.lowercased()
        let execPath = (Bundle.main.executablePath ?? "").lowercased()
        return bundlePath.contains("livecontainer") || execPath.contains("livecontainer")
    }()
}

struct LinearRawMeta: Sendable {
    let sourceId: String
    let temperatureKelvin: Float
    let exposureBiasEv: Float
    let decoderRecoveryEv: Float
    let sampleRgbaFloat: Data?
    let sampleWidth: Int
    let sampleHeight: Int
}

/// Tightly packed RGBA. Apple linear RAW uses Float32 ROMM RGB. Other paths use RGB8 or RGB16.
struct PixelBuffer: @unchecked Sendable {
    let width: Int
    let height: Int
    let data: Data
    let is16: Bool
    var isFloat = false
    var cameraRaw: CameraRawSource? = nil
    var linearRaw: LinearRawMeta? = nil
    var cacheBacked = false

    /// Large exports use a file-backed bitmap so the OS can reclaim completed pages under memory pressure.
    static func fileBackedBitmap(count: Int) -> Data? {
        if count <= 64 * 1024 * 1024 { return Data(count: count) }
        var template = FileManager.default.temporaryDirectory
            .appendingPathComponent("cxo-export-bitmap-XXXXXX").path.utf8CString
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard template.withUnsafeBufferPointer({ unlink($0.baseAddress!) }) == 0 else { return nil }
        var reservation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                   fst_offset: 0, fst_length: off_t(count), fst_bytesalloc: 0)
        _ = fcntl(fd, F_PREALLOCATE, &reservation)
        guard ftruncate(fd, off_t(count)) == 0,
              let mapped = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else { return nil }
        return Data(bytesNoCopy: mapped, count: count, deallocator: .custom { pointer, length in
            munmap(pointer, length)
        })
    }

    func bandData(top: Int, rows: Int) throws -> Data {
        guard !cacheBacked else { throw AppError.message("RGB16 缓存需要按 RAW 分带读取") }
        return data.subdata(in: (top * width * bytesPerPixel)..<((top + rows) * width * bytesPerPixel))
    }

    /// Engine entry route selected by `Renderer.prepare` for this buffer.
    enum EngineInputRoute: Equatable, Sendable {
        case cameraRaw   // IosBridgeKt.prepareRawJob
        case linearRaw   // IosBridgeKt.prepareLinearRawJob -> RawEngine.transformLinear
        case displayRGB  // IosBridgeKt.prepareJob (8-bit or 16-bit sRGB FilmEngine path)
    }

    var engineInputRoute: EngineInputRoute {
        if cameraRaw != nil { return .cameraRaw }
        if linearRaw != nil { return .linearRaw }
        return .displayRGB
    }

    var supportsAIDenoise: Bool { cameraRaw?.isSingleFrame == true && linearRaw == nil }

    var bytesPerPixel: Int { isFloat ? 16 : (is16 ? 8 : 4) }

    func cgImage() -> CGImage? {
        guard cameraRaw == nil && !isFloat else { return nil }
        guard let provider = CGDataProvider(data: data as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        if is16 {
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                           space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

#if canImport(UIKit)
    func uiImage() -> UIImage? { cgImage().map { UIImage(cgImage: $0) } }
#endif

    /// 8-bit copy whose longest edge is at most `maxEdge`.
    func downscaled(maxEdge: Int) -> PixelBuffer? {
        guard let cg = cgImage(), let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1.0, Double(maxEdge) / Double(max(width, height)))
        let w = max(1, Int((Double(width) * scale).rounded())), h = max(1, Int((Double(height) * scale).rounded()))
        guard var out = PixelBuffer.fileBackedBitmap(count: w * h * 4) else { return nil }
        let ok: Bool = out.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? PixelBuffer(width: w, height: h, data: out, is16: false) : nil
    }

    /// High-quality linear `RGBAf` downscale via vImage (zero Core Image / CIRAWFilter overhead),
    /// preserving unbounded linear ProPhoto floats and `LinearRawMeta`.
    func downscaledLinearFloat(maxEdge: Int) -> PixelBuffer? {
        guard isFloat, width > 0, height > 0 else { return nil }
        let nativeLong = max(width, height)
        guard maxEdge > 0, maxEdge < nativeLong else { return self }
        let scale = Double(maxEdge) / Double(nativeLong)
        let outW = max(1, Int((Double(width) * scale).rounded()))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        let srcRowBytes = width * 16
        let dstRowBytes = outW * 16
        guard data.count >= srcRowBytes * height else { return nil }
        guard var out = PixelBuffer.fileBackedBitmap(count: dstRowBytes * outH) else { return nil }
        let err: vImage_Error = data.withUnsafeBytes { sp in
            out.withUnsafeMutableBytes { dp in
                guard let sBase = sp.baseAddress, let dBase = dp.baseAddress else { return kvImageNullPointerArgument }
                var sBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: srcRowBytes
                )
                var dBuf = vImage_Buffer(
                    data: dBase,
                    height: vImagePixelCount(outH),
                    width: vImagePixelCount(outW),
                    rowBytes: dstRowBytes
                )
                return vImageScale_ARGBFFFF(&sBuf, &dBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard err == kvImageNoError else { return nil }
        return PixelBuffer(
            width: outW,
            height: outH,
            data: out,
            is16: false,
            isFloat: true,
            cameraRaw: cameraRaw,
            linearRaw: linearRaw,
            cacheBacked: false
        )
    }

    /// High-quality 16-bit sRGB `RGBA16` downscale via vImage (used to reuse Indigo Adobe SDR buffers).
    func downscaledSRGB16(maxEdge: Int) -> PixelBuffer? {
        guard is16, !isFloat, cameraRaw == nil, linearRaw == nil, width > 0, height > 0 else { return nil }
        let nativeLong = max(width, height)
        guard maxEdge > 0, maxEdge < nativeLong else { return self }
        let scale = Double(maxEdge) / Double(nativeLong)
        let outW = max(1, Int((Double(width) * scale).rounded()))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        let srcRowBytes = width * 8
        let dstRowBytes = outW * 8
        guard data.count >= srcRowBytes * height else { return nil }
        guard var out = PixelBuffer.fileBackedBitmap(count: dstRowBytes * outH) else { return nil }
        let err: vImage_Error = data.withUnsafeBytes { sp in
            out.withUnsafeMutableBytes { dp in
                guard let sBase = sp.baseAddress, let dBase = dp.baseAddress else { return kvImageNullPointerArgument }
                var sBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: srcRowBytes
                )
                var dBuf = vImage_Buffer(
                    data: dBase,
                    height: vImagePixelCount(outH),
                    width: vImagePixelCount(outW),
                    rowBytes: dstRowBytes
                )
                return vImageScale_ARGB16U(&sBuf, &dBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard err == kvImageNoError else { return nil }
        return PixelBuffer(
            width: outW,
            height: outH,
            data: out,
            is16: true,
            isFloat: false,
            cameraRaw: nil,
            linearRaw: nil,
            cacheBacked: false
        )
    }
}

/// Global LRU pool bounding large (`>= 1024px`) decoded pixel buffers across all open `SourceImage`s.
/// Mutating cache operations (`evictBeforeInsert`, `register`, `touch`, `reclaimAllForMemoryWarning`)
/// run exclusively on `RenderQueue`'s serial worker; diagnostics and deinit bookkeeping are lock-protected.
final class SourceImageBufferPool: @unchecked Sendable {
    static let shared = SourceImageBufferPool()

    enum BufferKind: String, Hashable {
        case raw
        case linear
        case bitmap
    }

    struct EntryKey: Hashable {
        let sourceID: ObjectIdentifier
        let kind: BufferKind
        let edge: Int
    }

    struct Stats: Equatable, Sendable {
        var largeBufferBytes: Int = 0
        var largeBufferCount: Int = 0
        var draftBufferBytes: Int = 0
        var draftBufferCount: Int = 0
        var rawLargeBytes: Int = 0
        var linearLargeBytes: Int = 0
        var bitmapLargeBytes: Int = 0
        var smallBufferBytes: Int = 0
        var linearSampleBytes: Int = 0
        var trackedSourceCount: Int = 0
        var evictions: Int = 0
        var memoryReclaims: Int = 0
    }

    private struct Entry {
        let key: EntryKey
        weak var owner: SourceImage?
        let bytes: Int
        var lastUsed: UInt64
    }

    private struct WeakSource {
        weak var value: SourceImage?
    }

    /// 16 GB devices get 256 MiB / 4 large buffers; <= 8 GB devices (e.g. iPad Pro 11" 3rd gen)
    /// get 128 MiB / 2 large buffers; LiveContainer sideloaded hosts get 64 MiB / 1 buffer
    /// to leave safe Jetsam headroom without the increased-memory-limit entitlement.
    static var defaultBudget: (maxBytes: Int, maxCount: Int) {
        if RuntimeEnvironment.isLiveContainer {
            return (64 * 1024 * 1024, 1)
        }
        if ProcessInfo.processInfo.physicalMemory >= 12 * 1024 * 1024 * 1024 {
            return (256 * 1024 * 1024, 4)
        }
        return (128 * 1024 * 1024, 2)
    }

    /// Bounded LRU budget for Draft preview buffers (`640px` / `768px`) so switching across many
    /// photos cannot accumulate hundreds of MiB of RGBA Float / 16-bit draft buffers.
    static var defaultDraftBudget: (maxBytes: Int, maxCount: Int) {
        if RuntimeEnvironment.isLiveContainer {
            return (12 * 1024 * 1024, 1)
        }
        if ProcessInfo.processInfo.physicalMemory >= 12 * 1024 * 1024 * 1024 {
            return (36 * 1024 * 1024, 3)
        }
        return (24 * 1024 * 1024, 2)
    }

    private let lock = NSLock()
    private var maxBytes: Int
    private var maxCount: Int
    private var draftMaxBytes: Int
    private var draftMaxCount: Int
    private var entries: [EntryKey: Entry] = [:]
    private var draftEntries: [EntryKey: Entry] = [:]
    private var trackedSources: [ObjectIdentifier: WeakSource] = [:]
    private var smallBytesBySource: [ObjectIdentifier: Int] = [:]
    private var sampleBytesBySource: [ObjectIdentifier: Int] = [:]
    private var tick: UInt64 = 0
    private var evictions = 0
    private var memoryReclaims = 0

    init(maxBytes: Int? = nil, maxCount: Int? = nil, draftMaxBytes: Int? = nil, draftMaxCount: Int? = nil) {
        let d = Self.defaultBudget
        let dd = Self.defaultDraftBudget
        self.maxBytes = maxBytes ?? d.maxBytes
        self.maxCount = maxCount ?? d.maxCount
        self.draftMaxBytes = draftMaxBytes ?? dd.maxBytes
        self.draftMaxCount = draftMaxCount ?? dd.maxCount
    }

    func configureBudget(maxBytes: Int, maxCount: Int) {
        lock.lock()
        self.maxBytes = max(0, maxBytes)
        self.maxCount = max(0, maxCount)
        lock.unlock()
    }

    func configureDraftBudget(maxBytes: Int, maxCount: Int) {
        lock.lock()
        self.draftMaxBytes = max(0, maxBytes)
        self.draftMaxCount = max(0, maxCount)
        lock.unlock()
    }

    func resetDefaultBudget() {
        let d = Self.defaultBudget
        let dd = Self.defaultDraftBudget
        configureBudget(maxBytes: d.maxBytes, maxCount: d.maxCount)
        configureDraftBudget(maxBytes: dd.maxBytes, maxCount: dd.maxCount)
    }

    func trackSource(_ source: SourceImage) {
        let id = ObjectIdentifier(source)
        lock.lock()
        trackedSources[id] = WeakSource(value: source)
        lock.unlock()
    }

    /// Safe to call from `SourceImage.deinit` on any thread: only updates pool bookkeeping.
    func noteSourceDeallocated(id: ObjectIdentifier) {
        lock.lock()
        trackedSources.removeValue(forKey: id)
        smallBytesBySource.removeValue(forKey: id)
        sampleBytesBySource.removeValue(forKey: id)
        for key in entries.keys where key.sourceID == id {
            entries.removeValue(forKey: key)
        }
        for key in draftEntries.keys where key.sourceID == id {
            draftEntries.removeValue(forKey: key)
        }
        lock.unlock()
    }

    func updateSmallBytes(for source: SourceImage, bytes: Int) {
        let id = ObjectIdentifier(source)
        lock.lock()
        if bytes > 0 { smallBytesBySource[id] = bytes }
        else { smallBytesBySource.removeValue(forKey: id) }
        lock.unlock()
    }

    func updateLinearSampleBytes(for source: SourceImage, bytes: Int) {
        let id = ObjectIdentifier(source)
        lock.lock()
        if bytes > 0 { sampleBytesBySource[id] = bytes }
        else { sampleBytesBySource.removeValue(forKey: id) }
        lock.unlock()
    }

    func canCacheLarge(bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bytes > 0 && bytes <= maxBytes && maxCount > 0
    }

    func canCacheDraft(bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bytes > 0 && bytes <= draftMaxBytes && draftMaxCount > 0
    }

    func touch(source: SourceImage, kind: BufferKind, edge: Int) {
        let key = EntryKey(sourceID: ObjectIdentifier(source), kind: kind, edge: edge)
        lock.lock()
        if var entry = entries[key] {
            tick &+= 1
            entry.lastUsed = tick
            entries[key] = entry
        }
        lock.unlock()
    }

    func touchDraft(source: SourceImage, kind: BufferKind, edge: Int) {
        let key = EntryKey(sourceID: ObjectIdentifier(source), kind: kind, edge: edge)
        lock.lock()
        if var entry = draftEntries[key] {
            tick &+= 1
            entry.lastUsed = tick
            draftEntries[key] = entry
        }
        lock.unlock()
    }

    /// Evict-on-Insert: evicts LRU entries BEFORE storing a new `>= 1024px` buffer so total
    /// cached large buffers never exceed `maxBytes` or `maxCount`. Must run on `RenderQueue` worker.
    func evictBeforeInsert(incomingBytes: Int, source: SourceImage, kind: BufferKind, edge: Int) {
        let incomingKey = EntryKey(sourceID: ObjectIdentifier(source), kind: kind, edge: edge)
        var victims: [(SourceImage, EntryKey)] = []

        lock.lock()
        // Prune entries whose owner already deallocated.
        for (k, v) in entries where v.owner == nil {
            entries.removeValue(forKey: k)
        }
        // Replacing an existing entry does not add to count/bytes twice.
        if let existing = entries.removeValue(forKey: incomingKey), let owner = existing.owner {
            victims.append((owner, incomingKey))
        }
        var currentBytes = entries.values.reduce(0) { $0 + $1.bytes }
        while (currentBytes + incomingBytes > maxBytes || entries.count >= maxCount),
              let oldest = entries.values.min(by: { $0.lastUsed < $1.lastUsed }) {
            entries.removeValue(forKey: oldest.key)
            currentBytes -= oldest.bytes
            evictions += 1
            if let owner = oldest.owner {
                victims.append((owner, oldest.key))
            }
        }
        lock.unlock()

        for (owner, key) in victims where key != incomingKey {
            owner.evictCachedBufferFromPool(kind: key.kind, edge: key.edge)
        }
    }

    /// Bounded LRU eviction for Draft (`640px` / `768px`) buffers across all open `SourceImage`s.
    func evictDraftBeforeInsert(incomingBytes: Int, source: SourceImage, kind: BufferKind, edge: Int) {
        let sourceID = ObjectIdentifier(source)
        let incomingKey = EntryKey(sourceID: sourceID, kind: kind, edge: edge)
        var victims: [(SourceImage, EntryKey)] = []

        lock.lock()
        for (k, v) in draftEntries where v.owner == nil {
            draftEntries.removeValue(forKey: k)
        }
        // Keep at most one draft edge per (source, kind) and avoid double-counting replacement.
        for (k, v) in draftEntries where k.sourceID == sourceID && k.kind == kind {
            draftEntries.removeValue(forKey: k)
            if k != incomingKey, let owner = v.owner {
                victims.append((owner, k))
            }
        }
        var currentBytes = draftEntries.values.reduce(0) { $0 + $1.bytes }
        while (currentBytes + incomingBytes > draftMaxBytes || draftEntries.count >= draftMaxCount),
              let oldest = draftEntries.values.min(by: { $0.lastUsed < $1.lastUsed }) {
            draftEntries.removeValue(forKey: oldest.key)
            currentBytes -= oldest.bytes
            evictions += 1
            if let owner = oldest.owner {
                victims.append((owner, oldest.key))
            }
        }
        lock.unlock()

        for (owner, key) in victims {
            owner.evictCachedBufferFromPool(kind: key.kind, edge: key.edge)
        }
    }

    func register(source: SourceImage, kind: BufferKind, edge: Int, bytes: Int) {
        let id = ObjectIdentifier(source)
        let key = EntryKey(sourceID: id, kind: kind, edge: edge)
        lock.lock()
        trackedSources[id] = WeakSource(value: source)
        tick &+= 1
        entries[key] = Entry(key: key, owner: source, bytes: bytes, lastUsed: tick)
        lock.unlock()
    }

    func registerDraft(source: SourceImage, kind: BufferKind, edge: Int, bytes: Int) {
        let id = ObjectIdentifier(source)
        let key = EntryKey(sourceID: id, kind: kind, edge: edge)
        lock.lock()
        trackedSources[id] = WeakSource(value: source)
        tick &+= 1
        draftEntries[key] = Entry(key: key, owner: source, bytes: bytes, lastUsed: tick)
        lock.unlock()
    }

    /// Removes all cached `.linear` large & draft buffers and resets linear sample bookkeeping for one source
    /// (e.g. when `IndigoColorMode` switches). Must run on `RenderQueue` worker.
    func removeLinearEntries(for source: SourceImage) {
        let id = ObjectIdentifier(source)
        lock.lock()
        for key in entries.keys where key.sourceID == id && key.kind == .linear {
            entries.removeValue(forKey: key)
        }
        for key in draftEntries.keys where key.sourceID == id && key.kind == .linear {
            draftEntries.removeValue(forKey: key)
        }
        sampleBytesBySource.removeValue(forKey: id)
        lock.unlock()
    }

    /// Reclaims all cached pixel buffers (including current photo's redundant cached copies) and
    /// clears Core Image caches. Must run on `RenderQueue` worker at a `step()` boundary.
    func reclaimAllForMemoryWarning() {
        var liveSources: [SourceImage] = []
        lock.lock()
        for (id, weakRef) in trackedSources {
            if let s = weakRef.value {
                liveSources.append(s)
            } else {
                trackedSources.removeValue(forKey: id)
                smallBytesBySource.removeValue(forKey: id)
                sampleBytesBySource.removeValue(forKey: id)
            }
        }
        evictions += entries.count + draftEntries.count
        entries.removeAll()
        draftEntries.removeAll()
        smallBytesBySource.removeAll()
        memoryReclaims += 1
        lock.unlock()

        for source in liveSources {
            source.purgeCachesForMemoryWarning()
        }
        SourceImage.clearCoreImageCaches()
    }

    func stats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        var s = Stats()
        for entry in entries.values where entry.owner != nil {
            s.largeBufferBytes += entry.bytes
            s.largeBufferCount += 1
            switch entry.key.kind {
            case .raw: s.rawLargeBytes += entry.bytes
            case .linear: s.linearLargeBytes += entry.bytes
            case .bitmap: s.bitmapLargeBytes += entry.bytes
            }
        }
        for entry in draftEntries.values where entry.owner != nil {
            s.draftBufferBytes += entry.bytes
            s.draftBufferCount += 1
        }
        for (id, bytes) in smallBytesBySource where trackedSources[id]?.value != nil {
            s.smallBufferBytes += bytes
        }
        for (id, bytes) in sampleBytesBySource where trackedSources[id]?.value != nil {
            s.linearSampleBytes += bytes
        }
        s.trackedSourceCount = trackedSources.values.filter { $0.value != nil }.count
        s.evictions = evictions
        s.memoryReclaims = memoryReclaims
        return s
    }
}

/// Shared ownership keeps the cache alive until the last queued band has finished.
final class CameraRawSource: @unchecked Sendable {
    let cacheURL: URL
    let width: Int, height: Int
    let model: String, make: String
    let rawBps: Int32, maximumAfterProcess: Int32
    let camMul: [Float]
    let isSingleFrame: Bool

#if canImport(CxoRaw)
    init(cacheURL: URL, info: cxo_raw_info, modelOverride: String? = nil, makeOverride: String? = nil) {
        self.cacheURL = cacheURL
        width = Int(info.width); height = Int(info.height)
        isSingleFrame = info.raw_count == 1
        var modelBytes = info.model, makeBytes = info.make
        let rawModel = withUnsafeBytes(of: &modelBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        let rawMake = withUnsafeBytes(of: &makeBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        model = modelOverride ?? rawModel
        make = makeOverride ?? rawMake
        rawBps = info.raw_bps; maximumAfterProcess = Int32(info.maximum_after_process)
        camMul = [info.cam_mul.0, info.cam_mul.1, info.cam_mul.2, info.cam_mul.3]
    }
#else
    private init() {
        cacheURL = URL(fileURLWithPath: "/dev/null")
        width = 0; height = 0; model = ""; make = ""
        rawBps = 0; maximumAfterProcess = 0; camMul = [1, 1, 1, 1]
        isSingleFrame = false
    }
#endif

    deinit { try? FileManager.default.removeItem(at: cacheURL) }
}

/// An opened photograph, kept on disk (memory-mapped on demand) so many photos can be open at once.
/// Camera RAW uses LibRaw + body calibration; ProRAW/linear DNG always use Core Image.
/// Mutable decode state is accessed exclusively on RenderQueue.
final class SourceImage: @unchecked Sendable {
    let url: URL
    let isRaw: Bool
    /// True only for Project Indigo DNGs with Adobe render tables/gain maps (`profile.isIndigo && profile.needsAdobeRender`).
    /// Ordinary Apple ProRAW has `isIndigoDNG == false` and is never affected by `IndigoColorMode`.
    let isIndigoDNG: Bool
    let properties: [String: Any]
    let pixelSize: (width: Int, height: Int)
    /// Optional test-only hook invoked on each `CIRAWFilter` version attempt; returning `false` simulates `outputImage == nil`, throwing simulates a render failure.
    nonisolated(unsafe) static var testDecoderAttemptHook: ((CIRAWDecoderVersion) throws -> Bool)? = nil
    /// Allowed preview/thumbnail edge tiers for `SourceImage` decoded buffer caching
    /// (180/360 strips, 640/768 Draft tiers, 1024/1280/1600/2000/2048 Settled tiers).
    static let cacheablePreviewEdges: Set<Int> = [180, 360, 640, 768, 1024, 1280, 1600, 2000, 2048]
    private static let draftPreviewEdges: Set<Int> = [640, 768]

    private let stateLock = NSRecursiveLock()
    private var bitmapBuffers: [Int: PixelBuffer] = [:]
    private var cameraCache: CameraRawSource?
    private var rawBuffers: [Int: PixelBuffer] = [:]
    private var linearBuffers: [Int: PixelBuffer] = [:]
    private var linearSample: (data: Data, width: Int, height: Int, temperature: Float)?
    private var indigoChecked = false
    private var indigoProfile: DNGProfile?
    private var lastIndigoMode: IndigoColorMode?

    private let ownsCopy: Bool

    deinit {
        SourceImageBufferPool.shared.noteSourceDeallocated(id: ObjectIdentifier(self))
        if ownsCopy { try? FileManager.default.removeItem(at: url) }
    }

    /// Evicts a single cached buffer chosen by `SourceImageBufferPool`.
    func evictCachedBufferFromPool(kind: SourceImageBufferPool.BufferKind, edge: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        switch kind {
        case .raw:
            rawBuffers.removeValue(forKey: edge)
        case .linear:
            linearBuffers.removeValue(forKey: edge)
        case .bitmap:
            bitmapBuffers.removeValue(forKey: edge)
        }
    }

    /// Drops all cached buffers when iOS reports memory pressure.
    func purgeCachesForMemoryWarning() {
        stateLock.lock(); defer { stateLock.unlock() }
        rawBuffers.removeAll()
        linearBuffers.removeAll()
        bitmapBuffers.removeAll()
    }

    /// Clears cached linear buffers when `IndigoColorMode` changes.
    func invalidateLinearCachesForModeSwitch() {
        stateLock.lock(); defer { stateLock.unlock() }
        linearBuffers.removeAll()
        linearSample = nil
        SourceImageBufferPool.shared.removeLinearEntries(for: self)
        reportSmallBufferBytes()
    }

    static func clearCoreImageCaches() {
        linearRawContext.clearCaches()
        IndigoRender.clearCaches()
    }

    private func reportSmallBufferBytes() {
        var total = 0
        for (edge, buf) in rawBuffers where edge < 640 { total += buf.data.count }
        for (edge, buf) in linearBuffers where edge < 640 { total += buf.data.count }
        for (edge, buf) in bitmapBuffers where edge < 640 { total += buf.data.count }
        SourceImageBufferPool.shared.updateSmallBytes(for: self, bytes: total)
    }

    private func storeRawBuffer(_ buffer: PixelBuffer, edge: Int) {
        guard Self.cacheablePreviewEdges.contains(edge) else { return }
        let bytes = buffer.data.count
        if edge >= 1024 {
            guard SourceImageBufferPool.shared.canCacheLarge(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictBeforeInsert(incomingBytes: bytes, source: self, kind: .raw, edge: edge)
            rawBuffers[edge] = buffer
            SourceImageBufferPool.shared.register(source: self, kind: .raw, edge: edge, bytes: bytes)
        } else if Self.draftPreviewEdges.contains(edge) {
            guard SourceImageBufferPool.shared.canCacheDraft(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictDraftBeforeInsert(incomingBytes: bytes, source: self, kind: .raw, edge: edge)
            rawBuffers[edge] = buffer
            SourceImageBufferPool.shared.registerDraft(source: self, kind: .raw, edge: edge, bytes: bytes)
        } else {
            rawBuffers[edge] = buffer
            reportSmallBufferBytes()
        }
    }

    private func storeLinearBuffer(_ buffer: PixelBuffer, edge: Int) {
        guard Self.cacheablePreviewEdges.contains(edge) else { return }
        let bytes = buffer.data.count
        if edge >= 1024 {
            guard SourceImageBufferPool.shared.canCacheLarge(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictBeforeInsert(incomingBytes: bytes, source: self, kind: .linear, edge: edge)
            linearBuffers[edge] = buffer
            SourceImageBufferPool.shared.register(source: self, kind: .linear, edge: edge, bytes: bytes)
        } else if Self.draftPreviewEdges.contains(edge) {
            guard SourceImageBufferPool.shared.canCacheDraft(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictDraftBeforeInsert(incomingBytes: bytes, source: self, kind: .linear, edge: edge)
            linearBuffers[edge] = buffer
            SourceImageBufferPool.shared.registerDraft(source: self, kind: .linear, edge: edge, bytes: bytes)
        } else {
            linearBuffers[edge] = buffer
            reportSmallBufferBytes()
        }
    }

    private func storeBitmapBuffer(_ buffer: PixelBuffer, edge: Int) {
        guard Self.cacheablePreviewEdges.contains(edge) else { return }
        let bytes = buffer.data.count
        if edge >= 1024 {
            guard SourceImageBufferPool.shared.canCacheLarge(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictBeforeInsert(incomingBytes: bytes, source: self, kind: .bitmap, edge: edge)
            bitmapBuffers[edge] = buffer
            SourceImageBufferPool.shared.register(source: self, kind: .bitmap, edge: edge, bytes: bytes)
        } else if Self.draftPreviewEdges.contains(edge) {
            guard SourceImageBufferPool.shared.canCacheDraft(bytes: bytes) else { return }
            SourceImageBufferPool.shared.evictDraftBeforeInsert(incomingBytes: bytes, source: self, kind: .bitmap, edge: edge)
            bitmapBuffers[edge] = buffer
            SourceImageBufferPool.shared.registerDraft(source: self, kind: .bitmap, edge: edge, bytes: bytes)
        } else {
            bitmapBuffers[edge] = buffer
            reportSmallBufferBytes()
        }
    }

#if canImport(UIKit)
    // Never synthesize a thumbnail from the full RAW on the copy worker.
    func embeddedPreview() -> UIImage? {
        guard isRaw, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
#endif

    let fileBytes: Int?
    let detectedType: String?
    let imageIOSize: (width: Int, height: Int)

    // A vendor type can be absent from the device's UTI database.
    static func isRawType(_ identifier: String?, ext: String) -> Bool {
        if let identifier, UTType(identifier)?.conforms(to: .rawImage) == true { return true }
        if UTType(filenameExtension: ext)?.conforms(to: .rawImage) == true { return true }
        let formats: Set<String> = ["3fr","fff","arw","cr2","cr3","crw","dng","nef","nrw","orf",
                                    "pef","raf","rw2","srw","srf","sr2","rwl","iiq","x3f","mos","mrw","erf","kdc","dcr"]
        return formats.contains(ext.lowercased()) || identifier?.lowercased() == "com.hasselblad.3fr-raw-image"
    }

    private static func fileType(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceGetType(src) as String?
    }

    // A TIFF-based camera file may expose a JPEG preview through ImageIO. Check the
    // container itself before treating a vendor file as a standalone JPEG.
    private static func isJPEGFile(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 3)) == Data([0xff, 0xd8, 0xff])
    }

    static func deliveredExtension(_ url: URL) -> String {
        let type = fileType(url).flatMap { UTType($0) }
        if isJPEGFile(url) { return "jpg" }
        if !url.pathExtension.isEmpty && url.pathExtension.lowercased() != "tmp" { return url.pathExtension }
        return type?.preferredFilenameExtension ?? ""
    }

    static func hasRawPayload(_ url: URL) -> Bool {
        guard !isJPEGFile(url) else { return false }
        let type = fileType(url)
        if isRawType(type, ext: "") { return true }
        #if canImport(CxoRaw)
        if cxo_raw_probe(url.path) != 0 { return true }
        #endif
        // Keep unsupported vendor files available for Core Image, but never accept a rendered image.
        return isRawType(nil, ext: url.pathExtension) && (type == UTType.tiff.identifier || type == nil)
    }

    func estimatedSize(maxEdge: Int) -> (width: Int, height: Int) {
        let longest = max(pixelSize.width, pixelSize.height)
        guard maxEdge > 0, maxEdge < longest else { return pixelSize }
        let scale = Double(maxEdge) / Double(longest)
        return (max(1, Int((Double(pixelSize.width) * scale).rounded())),
                max(1, Int((Double(pixelSize.height) * scale).rounded())))
    }

    init(url: URL, ownsCopy: Bool = false) throws {
        self.ownsCopy = ownsCopy
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)
        let type = src.flatMap { CGImageSourceGetType($0) as String? }
        let props = src.flatMap { CGImageSourceGetCount($0) > 0
            ? CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] : nil } ?? [:]
        var w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0
        var h = props[kCGImagePropertyPixelHeight as String] as? Int ?? 0
        if w <= 0 || h <= 0 {
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            w = exif?[kCGImagePropertyExifPixelXDimension as String] as? Int ?? 0
            h = exif?[kCGImagePropertyExifPixelYDimension as String] as? Int ?? 0
        }
        if w > 0 && h > 0 {
            let orientation = props[kCGImagePropertyOrientation as String] as? Int ?? 1
            if orientation >= 5 { swap(&w, &h) }
        }
        self.fileBytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        self.detectedType = type
        self.imageIOSize = (w, h)
        // Old sessions may contain a JPEG named after the asset's advertised RAW type.
        let jpeg = Self.isJPEGFile(url)
        var raw = !jpeg && Self.isRawType(type, ext: url.pathExtension)
        let isDNG = !jpeg && (type == "com.adobe.raw-image" || url.pathExtension.lowercased() == "dng")
        #if canImport(CxoRaw)
        if raw || isDNG || type == nil || type == UTType.tiff.identifier || (type == UTType.jpeg.identifier && !jpeg) || w <= 0 || h <= 0 {
            // LibRaw already applies display orientation. Do not swap a second time.
            // Some camera RAWs (e.g. Hasselblad .3fr) expose only the ~10 MP IFD0 preview to ImageIO;
            // always prefer the larger LibRaw full-sensor dimensions when available.
            var width: Int32 = 0, height: Int32 = 0
            let probe = cxo_raw_probe_size(url.path, &width, &height)
            if probe == 1 || (probe == 2 && (raw || isDNG || w <= 0 || h <= 0)) {
                let pw = Int(width), ph = Int(height)
                if (probe == 1 && !isDNG) || Int64(pw) * Int64(ph) > Int64(w) * Int64(h) {
                    w = pw
                    h = ph
                }
                raw = true
            }
        }
        #endif
        var detectedIndigoDNG = false
        if isDNG, let data = try? Data(contentsOf: url, options: .alwaysMapped),
           let profile = DNGProfile.parse(data) {
            detectedIndigoDNG = profile.isIndigo && profile.needsAdobeRender
            if let rawSize = profile.rawDisplaySize, rawSize.width * rawSize.height > w * h {
                w = rawSize.width
                h = rawSize.height
            }
        }
        guard w > 0, h > 0 else { throw AppError.message("无法读取这张照片的尺寸") }
        self.url = url
        self.properties = props
        self.pixelSize = (w, h)
        self.isRaw = raw || isDNG
        self.isIndigoDNG = detectedIndigoDNG
        SourceImageBufferPool.shared.trackSource(self)
    }

    /// Thread-safe decode (synchronized per SourceImage so import/thumb/preview lanes never race).
    /// Camera RAW stays on LibRaw, independently of legacy stored settings.
    func makeBuffer(maxEdge: Int, runtime: FilmRuntime, pipeline: RawPipeline, indigoMode: IndigoColorMode = .linear, cancellation: Progress? = nil) throws -> PixelBuffer {
        if cancellation?.isCancelled == true { throw CancellationError() }
        stateLock.lock(); defer { stateLock.unlock() }
        if cancellation?.isCancelled == true { throw CancellationError() }
        let longest = max(pixelSize.width, pixelSize.height)
        let edge = max(16, min(maxEdge, longest))
        if isRaw {
            let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let make = tiff?[kCGImagePropertyTIFFMake as String] as? String ?? ""
            let apple = make.lowercased().contains("apple")
            if !indigoChecked {
                indigoChecked = true
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   ((CGImageSourceGetType(src) as String?) == "com.adobe.raw-image" || url.pathExtension.lowercased() == "dng"),
                   let data = try? Data(contentsOf: url, options: .alwaysMapped),
                   let profile = DNGProfile.parse(data), profile.needsAdobeRender {
                    if apple || profile.isIndigo { indigoProfile = profile }
                }
            }
            if indigoProfile?.isIndigo == true {
                if let prev = lastIndigoMode, prev != indigoMode {
                    invalidateLinearCachesForModeSwitch()
                }
                lastIndigoMode = indigoMode
            }
            if indigoProfile != nil || apple {
                guard let result = try linearRawBuffer(edge: edge, longest: longest, indigoMode: indigoMode) else {
                    throw AppError.message("无法解码手机 RAW，请检查 DNG 配置和系统版本")
                }
                return result
            }
        }
        #if canImport(CxoRaw)
        if isRaw {
            var librawError: Error?
            if cameraCache == nil {
                if RuntimeEnvironment.isLiveContainer || Int64(pixelSize.width) * Int64(pixelSize.height) > 50_000_000 {
                    // Reclaim resident buffers on the serial RenderQueue before LibRaw unpack + demosaic
                    // (always under LiveContainer's tighter sideloaded Jetsam ceiling, and for 61MP / 102MP RAWs).
                    SourceImageBufferPool.shared.reclaimAllForMemoryWarning()
                }
                // decode_camera checks CFA and dimensions before unpack. Avoid opening the file twice.
                var info = cxo_raw_info()
                var error = [CChar](repeating: 0, count: 512)
                let cache = FileManager.default.temporaryDirectory.appendingPathComponent("cxo-raw-\(UUID().uuidString).rgb16")
                let status = withExtendedLifetime(cancellation) {
                    cxo_raw_decode_cancellable(url.path, cache.path, &info, &error, Int32(error.count), { context in
                        guard let context else { return 0 }
                        return Unmanaged<Progress>.fromOpaque(context).takeUnretainedValue().isCancelled ? 1 : 0
                    }, cancellation.map { Unmanaged.passUnretained($0).toOpaque() })
                }
                if cancellation?.isCancelled == true {
                    if status == 0 { try? FileManager.default.removeItem(at: cache) }
                    throw CancellationError()
                }
                if status == 0 {
                    var modelBytes = info.model, makeBytes = info.make
                    let librawModel = withUnsafeBytes(of: &modelBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
                    let librawMake = withUnsafeBytes(of: &makeBytes) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
                    let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
                    let exifModel = tiff?[kCGImagePropertyTIFFModel as String] as? String
                    let exifMake = tiff?[kCGImagePropertyTIFFMake as String] as? String
                    let candidates = Self.cameraCalibrationCandidates(
                        librawModel: librawModel,
                        librawMake: librawMake,
                        exifModel: exifModel,
                        exifMake: exifMake
                    )
                    if let matched = runtime.engineLock.withLock({
                        candidates.first(where: {
                            (try? IosBridgeKt.rawSupportsCamera(engine: runtime.engine, model: $0.model, make: $0.make)) == true
                        })
                    }) {
                        cameraCache = CameraRawSource(cacheURL: cache, info: info, modelOverride: matched.model, makeOverride: matched.make)
                    } else {
                        try? FileManager.default.removeItem(at: cache)
                        librawError = AppError.message("尚无 \(librawMake) \(librawModel) 的机身标定")
                    }
                } else {
                    librawError = AppError.message(String(cString: error))
                }
            }
            if let raw = cameraCache {
                let fullEdge = max(raw.width, raw.height)
                if maxEdge >= fullEdge {
                    return PixelBuffer(width: raw.width, height: raw.height, data: Data(), is16: true,
                                       cameraRaw: raw, cacheBacked: true)
                }
                if let cached = rawBuffers[maxEdge] {
                    if maxEdge >= 1024 { SourceImageBufferPool.shared.touch(source: self, kind: .raw, edge: maxEdge) }
                    else if Self.draftPreviewEdges.contains(maxEdge) { SourceImageBufferPool.shared.touchDraft(source: self, kind: .raw, edge: maxEdge) }
                    return cached
                }
                var w: Int32 = 0, h: Int32 = 0
                guard cxo_raw_load_scaled(raw.cacheURL.path, Int32(raw.width), Int32(raw.height), Int32(maxEdge), nil, &w, &h) == 0 else {
                    throw AppError.message("RAW 缩放失败")
                }
                var data = Data(count: Int(w) * Int(h) * 8)
                let status = data.withUnsafeMutableBytes { bytes in
                    cxo_raw_load_scaled(raw.cacheURL.path, Int32(raw.width), Int32(raw.height), Int32(maxEdge),
                                        bytes.baseAddress!.assumingMemoryBound(to: UInt16.self), &w, &h)
                }
                guard status == 0 else { throw AppError.message("RAW 缓存读取失败") }
                let buffer = PixelBuffer(width: Int(w), height: Int(h), data: data, is16: true, cameraRaw: raw)
                storeRawBuffer(buffer, edge: maxEdge)
                return buffer
            }
            // Fallback for linear DNGs, compressed RAWs, or uncalibrated cameras supported by Apple RAW.
            if let fallback = try? linearRawBuffer(edge: edge, longest: longest, indigoMode: indigoMode) {
                // Allow normal active-area cropping, but reject a preview-only system RAW decode.
                if maxEdge >= longest && max(fallback.width, fallback.height) < longest / 2 {
                    throw AppError.message("系统 RAW 仅返回 \(fallback.width)×\(fallback.height)，原图应为 \(pixelSize.width)×\(pixelSize.height)。\(librawError?.localizedDescription ?? "")")
                }
                return fallback
            }
            if let librawError { throw librawError }
        }
        #endif
        if isRaw {
            if let fallback = try linearRawBuffer(edge: edge, longest: longest, indigoMode: indigoMode) {
                return fallback
            }
            throw AppError.message("LibRaw 不支持该格式或缺少机身标定")
        }
        if Self.cacheablePreviewEdges.contains(maxEdge), let cached = bitmapBuffers[maxEdge] {
            if maxEdge >= 1024 { SourceImageBufferPool.shared.touch(source: self, kind: .bitmap, edge: maxEdge) }
            else if Self.draftPreviewEdges.contains(maxEdge) { SourceImageBufferPool.shared.touchDraft(source: self, kind: .bitmap, edge: maxEdge) }
            return cached
        }
        let bitmap = try bitmapBuffer(edge: edge)
        if Self.cacheablePreviewEdges.contains(maxEdge) { storeBitmapBuffer(bitmap, edge: maxEdge) }
        return bitmap
    }

    private static let linearProPhotoSpace = CGColorSpace(name: CGColorSpace.rommrgb)
        .flatMap { CGColorSpaceCreateLinearized($0) }
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let linearRawContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAf.rawValue,
        .cacheIntermediates: false,
    ])
    private static let rawDecoderExposure: Float = -2.0
    /// Aligns Indigo GainMap2 display-linear ProPhoto output to CXO RawEngine's camera-linear neutral reference
    /// (RawOriginalTone 11x/(1+10x) maps ~0.083 -> 50% gray), keeping RawSensorToWorking at gain = 1.0.
    private static let indigoLinearRawAlignEv: Float = -0.84

    /// Returns ordered `(model, make)` candidates for `RawEngine` calibration lookup.
    /// LibRaw appends sensor suffixes to some Hasselblad models (e.g. `"X2D II 100C"` -> `"X2D II 100C-100c"`,
    /// `"X1D"` -> `"X1D-50c"`), whereas `Assets/raw` profiles are indexed by EXIF TIFF model names.
    static func cameraCalibrationCandidates(
        librawModel: String,
        librawMake: String,
        exifModel: String?,
        exifMake: String?
    ) -> [(model: String, make: String)] {
        var out: [(String, String)] = []
        func appendUnique(_ model: String, _ make: String) {
            let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let k = make.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !m.isEmpty else { return }
            if !out.contains(where: { $0.0.caseInsensitiveCompare(m) == .orderedSame && $0.1.caseInsensitiveCompare(k) == .orderedSame }) {
                out.append((m, k))
            }
        }
        appendUnique(librawModel, librawMake)
        if let exifModel, !exifModel.isEmpty {
            appendUnique(exifModel, librawMake)
            if let exifMake, !exifMake.isEmpty {
                appendUnique(exifModel, exifMake)
            }
        }
        let makeLower = (exifMake ?? librawMake).lowercased()
        if makeLower.contains("hasselblad") || librawMake.lowercased().contains("hasselblad") {
            for suffix in ["-100c", "-50c"] {
                if librawModel.lowercased().hasSuffix(suffix) {
                    let trimmed = String(librawModel.dropLast(suffix.count))
                    appendUnique(trimmed, librawMake)
                    if let exifMake, !exifMake.isEmpty {
                        appendUnique(trimmed, exifMake)
                    }
                }
            }
        }
        return out
    }

    /// Returns candidate decoder versions ordered highest-first, falling back to `defaultVersion` last (deduplicated).
    static func orderedDecoderVersions(
        supported: [CIRAWDecoderVersion],
        defaultVersion: CIRAWDecoderVersion
    ) -> [CIRAWDecoderVersion] {
        RawDecoderFallback.orderedVersions(supported: supported, defaultVersion: defaultVersion)
    }

    static func decoderVersionCandidates(for filter: CIRAWFilter) -> [CIRAWDecoderVersion] {
        RawDecoderFallback.candidates(for: filter)
    }

    /// Scale a normalized (0,0)-origin CIImage down so its longest edge fits `targetEdge`.
    /// Never uses `CIRAWFilter.scaleFactor < 1.0`, which causes partial crops on Apple ProRAW (FB23076984).
    private static func scaledLinearImage(_ image: CIImage, targetEdge: Int) -> CIImage {
        let ext = image.extent.integral
        let nativeLong = max(ext.width, ext.height)
        guard nativeLong > 0 else { return image }
        let normalized = (ext.minX == 0 && ext.minY == 0)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        guard targetEdge > 0, CGFloat(targetEdge) < nativeLong else { return normalized }
        let scale = CGFloat(targetEdge) / nativeLong
        let scaled = normalized.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1.0
        ])
        let sExt = scaled.extent
        let outW = max(1, Int((ext.width * scale).rounded()))
        let outH = max(1, Int((ext.height * scale).rounded()))
        let aligned = (sExt.minX == 0 && sExt.minY == 0)
            ? scaled
            : scaled.transformed(by: CGAffineTransform(translationX: -sExt.minX, y: -sExt.minY))
        return aligned.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
    }

    /// Decode the main image and analysis sample with the same linear exposure and RAW settings.
    /// Automatically falls back through descending `CIRAWDecoderVersion` candidates using a fresh
    /// `CIRAWFilter` per attempt when a newer version fails to produce output.
    private func linearRawBuffer(edge: Int, longest: Int, indigoMode: IndigoColorMode = .linear) throws -> PixelBuffer? {
        let adobe = indigoProfile
        let useAdobeSDR = adobe?.isIndigo == true && indigoMode == .adobeSDR

        if let cached = linearBuffers[edge] {
            if edge >= 1024 { SourceImageBufferPool.shared.touch(source: self, kind: .linear, edge: edge) }
            else if Self.draftPreviewEdges.contains(edge) { SourceImageBufferPool.shared.touchDraft(source: self, kind: .linear, edge: edge) }
            return cached
        }
        // Phase 3 (B4): If a larger cached buffer (e.g. 2048px/1600px/1280px) of the same mode is already
        // resident on this SourceImage, downsample it directly instead of re-running CIRAWFilter (scaleFactor = 1.0).
        if edge <= 2048 {
            if useAdobeSDR,
               let donorEntry = linearBuffers
                .filter({ $0.key > edge && max($0.value.width, $0.value.height) >= edge && $0.value.is16 && !$0.value.isFloat && $0.value.linearRaw == nil })
                .min(by: { $0.key < $1.key }) {
                if donorEntry.key >= 1024 {
                    SourceImageBufferPool.shared.touch(source: self, kind: .linear, edge: donorEntry.key)
                }
                if let scaled = donorEntry.value.downscaledSRGB16(maxEdge: edge) {
                    storeLinearBuffer(scaled, edge: edge)
                    return scaled
                }
            } else if !useAdobeSDR,
                      let donorEntry = linearBuffers
                .filter({ $0.key > edge && max($0.value.width, $0.value.height) >= edge && $0.value.isFloat && $0.value.linearRaw != nil })
                .min(by: { $0.key < $1.key }) {
                if donorEntry.key >= 1024 {
                    SourceImageBufferPool.shared.touch(source: self, kind: .linear, edge: donorEntry.key)
                }
                if let scaled = donorEntry.value.downscaledLinearFloat(maxEdge: edge) {
                    storeLinearBuffer(scaled, edge: edge)
                    return scaled
                }
            }
        }

        if RuntimeEnvironment.isLiveContainer && edge >= 1024 {
            SourceImageBufferPool.shared.reclaimAllForMemoryWarning()
        }

        let candidates: [CIRAWDecoderVersion] = autoreleasepool {
            guard let probe = CIRAWFilter(imageURL: url) else { return [] }
            return Self.decoderVersionCandidates(for: probe)
        }
        guard !candidates.isEmpty else { return nil }

        defer { Self.linearRawContext.clearCaches() }
        let decoded = try RawDecoderFallback.run(
            candidates: candidates,
            onFailure: { _, _ in Self.linearRawContext.clearCaches() }
        ) { version -> PixelBuffer? in
            try autoreleasepool {
                guard let filter = CIRAWFilter(imageURL: url) else { return nil }
                if let hook = Self.testDecoderAttemptHook {
                    guard try hook(version) else { return nil }
                }
                let isIndigo = adobe?.isIndigo == true
                filter.decoderVersion = version
                filter.isGamutMappingEnabled = true
                // For Project Indigo DNG, keep CIRAWFilter.baselineExposure = 0 and merge DNG
                // BaselineExposure (+ BaselineExposureOffset) explicitly in CIExposureAdjust so
                // negative baseline exposures are never ignored, clamped, or double-applied across
                // iOS/macOS Core Image versions. Keep Apple ProRAW untouched.
                filter.baselineExposure = isIndigo ? 0 : Float(adobe?.baselineExposure ?? 0)
                if adobe != nil { filter.orientation = .up }
                filter.boostAmount = 0
                filter.boostShadowAmount = 0
                filter.localToneMapAmount = 0
                filter.extendedDynamicRangeAmount = 0
                filter.exposure = Self.rawDecoderExposure
                // Always decode at native scaleFactor = 1.0 and downscale via Core Image:
                // CIRAWFilter.scaleFactor < 1.0 can crop Apple ProRAW to a partial corner (FB23076984)
                // and mutating scaleFactor on a reused CIRAWFilter can retain stale extents.
                filter.scaleFactor = 1.0

                guard let rawOut = filter.outputImage else { return nil }
                let rawExt = rawOut.extent.integral
                guard rawExt.width > 0, rawExt.height > 0 else { return nil }
                let normalizedRaw = (rawExt.minX == 0 && rawExt.minY == 0)
                    ? rawOut
                    : rawOut.transformed(by: CGAffineTransform(translationX: -rawExt.minX, y: -rawExt.minY))

                func buildImage(targetEdge: Int) -> CIImage? {
                    if let adobe {
                        // Scale in sensor space before IndigoRender (GainMap/Masks use normalized 0..1 coords),
                        // then IndigoRender restores EXIF orientation at the end.
                        let sized = Self.scaledLinearImage(normalizedRaw, targetEdge: targetEdge)
                        let preIndigoEv: Float = isIndigo
                            ? (-Self.rawDecoderExposure + Float((adobe.baselineExposure ?? 0) + (adobe.baselineExposureOffset ?? 0)))
                            : -Self.rawDecoderExposure
                        let base = sized.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: preIndigoEv])
                        guard let processed = IndigoRender.process(base, profile: adobe, applyRGBTables: useAdobeSDR) else {
                            return nil
                        }
                        if isIndigo && !useAdobeSDR {
                            return processed.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: Self.indigoLinearRawAlignEv])
                        }
                        return processed
                    } else {
                        return Self.scaledLinearImage(normalizedRaw, targetEdge: targetEdge)
                    }
                }

                let nativeLongest = Int(max(rawExt.width, rawExt.height).rounded())
                let targetEdge = edge >= longest ? nativeLongest : min(edge, nativeLongest)

                if useAdobeSDR {
                    // Mode A (.adobeSDR): GainMap2 + RGBTables + semantic masks -> 16-bit sRGB PixelBuffer
                    // directly entering FilmEngine display RGB path (bypassing RawEngine.transformLinear).
                    guard let image = buildImage(targetEdge: targetEdge),
                          let buffer = try renderSRGB16(image) else { return nil }
                    if edge < longest || edge <= 2048 {
                        storeLinearBuffer(buffer, edge: edge)
                    }
                    return buffer
                }

                let rawTemp = filter.neutralTemperature
                let tempKelvin: Float = (rawTemp.isFinite && rawTemp > 0) ? min(max(rawTemp, 2000), 15000) : 5500

                var computedSample = linearSample
                if computedSample == nil {
                    let sampleEdge = min(256, nativeLongest)
                    guard let sImg = buildImage(targetEdge: sampleEdge),
                          let sBuf = try renderLinearProPhotoFloat(sImg) else { return nil }
                    computedSample = (sBuf.data, sBuf.width, sBuf.height, tempKelvin)
                }

                guard let image = buildImage(targetEdge: targetEdge),
                      var buffer = try renderLinearProPhotoFloat(image) else { return nil }

                if linearSample == nil, let s = computedSample {
                    linearSample = s
                    SourceImageBufferPool.shared.updateLinearSampleBytes(for: self, bytes: s.data.count)
                }
                let sample = linearSample ?? computedSample
                let recovery: Float = adobe == nil ? -Self.rawDecoderExposure : 0
                // Neutral RawEngine.transformLinear reference (0.84 EV -> RawSensorToWorking gain = 1.0).
                // Verified on Project Indigo DNG: BaselineExposure (-1.49) + GainMap2 produces linear ProPhoto
                // midtone ~0.21 (matching ProRAW ~0.21) and aligns with Adobe SDR without double S-curve.
                let model = (properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFModel as String] as? String ?? ""
                let family = adobe?.isIndigo == true ? "indigo" : "proraw"
                let bias: Float = 0.84
                buffer.linearRaw = LinearRawMeta(
                    sourceId: "\(family):\(model):\(url.path)",
                    temperatureKelvin: sample?.temperature ?? tempKelvin,
                    exposureBiasEv: bias + recovery,
                    decoderRecoveryEv: recovery,
                    sampleRgbaFloat: sample?.data,
                    sampleWidth: sample?.width ?? 0,
                    sampleHeight: sample?.height ?? 0
                )
                // Full-resolution exports (`edge >= longest` when larger than preview) are never cached.
                if edge < longest || edge <= 2048 {
                    storeLinearBuffer(buffer, edge: edge)
                }
                return buffer
            }
        }
        return decoded?.value
    }

    private func renderSRGB16(_ image: CIImage) throws -> PixelBuffer? {
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0, extent.width < 32768, extent.height < 32768 else {
            return nil
        }
        let w = Int(extent.width), h = Int(extent.height)
        let rowBytes = w * 8
        let count = rowBytes * h
        guard var out = PixelBuffer.fileBackedBitmap(count: count) else {
            throw AppError.message("无法分配 16 位 sRGB 缓存")
        }
        try out.withUnsafeMutableBytes { p in
            let destination = CIRenderDestination(bitmapData: p.baseAddress!, width: w, height: h,
                                                  bytesPerRow: rowBytes, format: .RGBA16)
            destination.colorSpace = Self.srgbSpace
            let task = try Self.linearRawContext.startTask(toRender: image, from: extent, to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
            let rgba = p.bindMemory(to: UInt16.self)
            guard rgba[((h / 2) * w + w / 2) * 4 + 3] > 0 else {
                throw AppError.message("系统未返回有效 Indigo SDR 像素")
            }
        }
        return PixelBuffer(width: w, height: h, data: out, is16: true, isFloat: false, cameraRaw: nil, linearRaw: nil)
    }

    private func renderLinearProPhotoFloat(_ image: CIImage) throws -> PixelBuffer? {
        guard let cs = Self.linearProPhotoSpace else { return nil }
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0, extent.width < 32768, extent.height < 32768 else {
            return nil
        }
        let w = Int(extent.width), h = Int(extent.height)
        let rowBytes = w * 16
        let count = rowBytes * h
        guard var out = PixelBuffer.fileBackedBitmap(count: count) else {
            throw AppError.message("无法分配 RAW 浮点缓存")
        }
        try out.withUnsafeMutableBytes { p in
            let destination = CIRenderDestination(bitmapData: p.baseAddress!, width: w, height: h,
                                                  bytesPerRow: rowBytes, format: .RGBAf)
            destination.colorSpace = cs
            let task = try Self.linearRawContext.startTask(toRender: image, from: extent, to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
            // A decoded opaque RAW must have real alpha, even for a black frame.
            let rgba = p.bindMemory(to: Float.self)
            guard rgba[((h/2)*w + w/2)*4+3] > 0 else { throw AppError.message("系统未返回有效 RAW 像素") }
        }
        return PixelBuffer(width: w, height: h, data: out, is16: false, isFloat: true)
    }

    private func bitmapBuffer(edge: Int) throws -> PixelBuffer {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw AppError.message("无法读取这张照片") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw AppError.message("解码失败") }
        let w = cg.width, h = cg.height
        guard var out = PixelBuffer.fileBackedBitmap(count: w * h * 4) else { throw AppError.message("无法分配解码缓存") }
        let ok: Bool = out.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)   // transparency is composited over white, as in FilmPack
            ctx.fill(rect)
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: rect)
            return true
        }
        guard ok else { throw AppError.message("解码失败") }
        return PixelBuffer(width: w, height: h, data: out, is16: false)
    }
}

#if canImport(CxoShared)
enum TextureLoader {
    /// Bundled PNG → straight-alpha RGBA, long edge ≤ 1024, as the film engine expects.
    static func load(path: String, root: String) -> Texture {
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return blank() }
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = pixels.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return blank() }
        var i = 0
        while i < pixels.count {
            let a = Int(pixels[i + 3])
            if a > 0 && a < 255 {
                for k in 0..<3 { pixels[i + k] = UInt8(min(255, (Int(pixels[i + k]) * 255 + a / 2) / a)) }
            }
            i += 4
        }
        return (try? IosBridgeKt.makeTexture(rgba: Data(pixels), width: Int32(w), height: Int32(h))) ?? blank()
    }

    private static func blank() -> Texture {
        // 1x1 fully transparent; cannot fail for valid sizes.
        return try! IosBridgeKt.makeTexture(rgba: Data([0, 0, 0, 0]), width: 1, height: 1)
    }
}
#endif
