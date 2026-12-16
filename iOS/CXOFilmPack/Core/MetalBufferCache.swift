import Foundation
import Metal
#if canImport(UIKit)
import UIKit
#endif

/// Phase 4: Tiered read-only LRU cache for Metal film LUT, HSV parameter, and grain buffers.
///
/// Budgets (per iOS-性能优化总规划.md):
/// - RGB LUT layer:   <= 24 MiB
/// - HSV Params layer: <= 6 MiB
/// - Grain layer:     <= 16 MiB (single entry > 16 MiB skips pool -> temporaryBufferBytes)
/// - Total steady:    <= 48 MiB
/// - Combined peak (deduplicated across resident + evictedButRetained + temporary + cpuWorkspace): <= 64 MiB
///
/// Eviction always happens BEFORE insertion to prevent transient 2x memory spikes.
final class MetalBufferCache: @unchecked Sendable {
    static let shared = MetalBufferCache()

    static let rgbLayerCap = 24 * 1024 * 1024
    static let hsvLayerCap = 6 * 1024 * 1024
    static let grainLayerCap = 16 * 1024 * 1024
    static let totalSteadyCap = 48 * 1024 * 1024

    private struct Entry {
        let key: String
        let layer: RenderTelemetry.CacheLayer
        let buffer: MTLBuffer
        let bytes: Int
        var lastUsed: UInt64
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var layerBytes: [RenderTelemetry.CacheLayer: Int] = [.rgbLut: 0, .hsvParams: 0, .grain: 0]
    private var totalBytes = 0
    private var tick: UInt64 = 0
    private var memoryWarningPausedUntil: CFAbsoluteTime = 0
    private var observer: NSObjectProtocol?

    init() {
        #if canImport(UIKit)
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
        #endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var isUnderMemoryPressure: Bool {
        lock.lock(); defer { lock.unlock() }
        return CFAbsoluteTimeGetCurrent() < memoryWarningPausedUntil
    }

    /// Immediately drops all cache references and pauses new cache insertions temporarily.
    /// In-flight jobs retain their own strong references to buffers until they safely finish.
    func handleMemoryWarning(pauseSeconds: TimeInterval = 15.0) {
        lock.lock()
        memoryWarningPausedUntil = CFAbsoluteTimeGetCurrent() + pauseSeconds
        for entry in entries.values {
            RenderTelemetry.shared.trackCacheRemove(entry.buffer)
        }
        entries.removeAll()
        layerBytes = [.rgbLut: 0, .hsvParams: 0, .grain: 0]
        totalBytes = 0
        lock.unlock()

        RenderTelemetry.shared.recordMemoryWarning()
    }

    /// Explicitly clears all cached entries (e.g. for cold-cache benchmarking & regression tests).
    func clearAll(resetPause: Bool = true) {
        lock.lock()
        if resetPause { memoryWarningPausedUntil = 0 }
        for entry in entries.values {
            RenderTelemetry.shared.trackCacheRemove(entry.buffer)
        }
        entries.removeAll()
        layerBytes = [.rgbLut: 0, .hsvParams: 0, .grain: 0]
        totalBytes = 0
        lock.unlock()
    }

    func get(layer: RenderTelemetry.CacheLayer, key: String) -> MTLBuffer? {
        guard RenderPerfConfig.enableMetalCache else { return nil }
        lock.lock()
        guard var entry = entries[key], entry.layer == layer else {
            lock.unlock()
            RenderTelemetry.shared.recordCacheMiss(layer)
            return nil
        }
        tick &+= 1
        entry.lastUsed = tick
        entries[key] = entry
        let buffer = entry.buffer
        let bytes = entry.bytes
        lock.unlock()
        RenderTelemetry.shared.recordCacheHit(layer, bytes: bytes)
        return buffer
    }

    /// Evicts stale entries BEFORE the caller allocates a new `MTLBuffer`, avoiding transient 2x memory spikes.
    func reserveQuotaBeforeAllocate(layer: RenderTelemetry.CacheLayer, key: String, bytes: Int) {
        guard RenderPerfConfig.enableMetalCache else { return }
        let cap = Self.cap(for: layer)
        guard bytes > 0, bytes <= cap else { return }
        lock.lock()
        defer { lock.unlock() }
        guard CFAbsoluteTimeGetCurrent() >= memoryWarningPausedUntil else { return }
        evictToFitLocked(layer: layer, key: key, bytes: bytes, cap: cap)
    }

    /// Attempts to insert `buffer` into `layer` using evict-before-insert and peak-budget checks.
    /// Returns `true` if the buffer was pooled, or `false` if it exceeded caps/pressure and remains temporary.
    /// Lock ordering: always `MetalBufferCache.lock -> RenderTelemetry.lock` (acyclic, prevents races with memory warnings).
    @discardableResult
    func insert(layer: RenderTelemetry.CacheLayer, key: String, buffer: MTLBuffer) -> Bool {
        guard RenderPerfConfig.enableMetalCache else { return false }
        let bytes = buffer.length
        let cap = Self.cap(for: layer)
        guard bytes > 0, bytes <= cap else { return false }

        lock.lock()
        defer { lock.unlock() }
        guard CFAbsoluteTimeGetCurrent() >= memoryWarningPausedUntil else { return false }

        evictToFitLocked(layer: layer, key: key, bytes: bytes, cap: cap)

        // If still over the combined 64 MiB deduplicated peak budget, evict additional global LRU entries first.
        while !RenderTelemetry.shared.canAllocateWithinPeakBudget(additionalBytes: bytes) {
            guard let victimKey = oldestKeyLocked(in: nil),
                  let victim = entries.removeValue(forKey: victimKey) else { return false }
            layerBytes[victim.layer, default: 0] -= victim.bytes
            totalBytes -= victim.bytes
            RenderTelemetry.shared.trackCacheRemove(victim.buffer)
            RenderTelemetry.shared.recordCacheEviction(victim.layer)
        }

        tick &+= 1
        entries[key] = Entry(key: key, layer: layer, buffer: buffer, bytes: bytes, lastUsed: tick)
        layerBytes[layer, default: 0] += bytes
        totalBytes += bytes
        RenderTelemetry.shared.trackCacheInsert(buffer)
        return true
    }

    private func evictToFitLocked(layer: RenderTelemetry.CacheLayer, key: String, bytes: Int, cap: Int) {
        if let old = entries.removeValue(forKey: key) {
            layerBytes[old.layer, default: 0] -= old.bytes
            totalBytes -= old.bytes
            RenderTelemetry.shared.trackCacheRemove(old.buffer)
            RenderTelemetry.shared.recordCacheEviction(old.layer)
        }
        while layerBytes[layer, default: 0] + bytes > cap {
            guard let victimKey = oldestKeyLocked(in: layer),
                  let victim = entries.removeValue(forKey: victimKey) else { break }
            layerBytes[victim.layer, default: 0] -= victim.bytes
            totalBytes -= victim.bytes
            RenderTelemetry.shared.trackCacheRemove(victim.buffer)
            RenderTelemetry.shared.recordCacheEviction(victim.layer)
        }
        while totalBytes + bytes > Self.totalSteadyCap {
            guard let victimKey = oldestKeyLocked(in: nil),
                  let victim = entries.removeValue(forKey: victimKey) else { break }
            layerBytes[victim.layer, default: 0] -= victim.bytes
            totalBytes -= victim.bytes
            RenderTelemetry.shared.trackCacheRemove(victim.buffer)
            RenderTelemetry.shared.recordCacheEviction(victim.layer)
        }
    }

    private static func cap(for layer: RenderTelemetry.CacheLayer) -> Int {
        switch layer {
        case .rgbLut: return rgbLayerCap
        case .hsvParams: return hsvLayerCap
        case .grain: return grainLayerCap
        }
    }

    private func oldestKeyLocked(in layer: RenderTelemetry.CacheLayer?) -> String? {
        var bestKey: String?
        var bestTick = UInt64.max
        for (k, v) in entries {
            if let layer, v.layer != layer { continue }
            if v.lastUsed < bestTick {
                bestTick = v.lastUsed
                bestKey = k
            }
        }
        return bestKey
    }

    // MARK: - Strict Independent Cache Keys

    /// RGB LUT key: depends ONLY on RGB LUT inputs (NO grain fields, NO output dimensions).
    static func rgbKey(source: PixelBuffer, filmID: String?, strength: Int, byteSize: Int32) -> String {
        let clampedStrength = min(max(strength, 0), 100)
        if let raw = source.cameraRaw {
            let mul = raw.camMul.map { String($0.bitPattern) }.joined(separator: ",")
            return "rgb|cam|\(raw.make)|\(raw.model)|\(mul)|\(filmID ?? "")|\(clampedStrength)|\(byteSize)"
        }
        if let lin = source.linearRaw {
            let netEv = lin.exposureBiasEv - lin.decoderRecoveryEv
            return "rgb|lin|\(lin.sourceId)|\(lin.temperatureKelvin.bitPattern)|\(netEv.bitPattern)|\(filmID ?? "")|\(clampedStrength)|\(byteSize)"
        }
        return "rgb|disp|\(filmID ?? "")|\(clampedStrength)|\(byteSize)"
    }

    /// HSV parameter key: depends ONLY on HSV baking/color-stage inputs (NO grain fields, NO output dimensions).
    static func hsvKey(source: PixelBuffer, filmID: String?, look: Look) -> String {
        let clampedStrength = min(max(look.strength, 0), 100)
        let dev = look.lightOn || look.colorOn
            ? "\(look.lightOn ? 1 : 0):\(look.exposure.bitPattern):\(look.brightness):\(look.contrast):\(look.highlights):\(look.shadows):\(look.whites):\(look.blacks):\(look.curve)|\(look.colorOn ? 1 : 0):\(look.temperature):\(look.tint):\(look.hue):\(look.saturation):\(look.vibrance)"
            : "id"
        if let raw = source.cameraRaw {
            let mul = raw.camMul.map { String($0.bitPattern) }.joined(separator: ",")
            return "hsv|cam|\(raw.cacheURL.path)|\(raw.make)|\(raw.model)|\(mul)|\(filmID ?? "")|\(clampedStrength)|\(dev)"
        }
        if let lin = source.linearRaw {
            let netEv = lin.exposureBiasEv - lin.decoderRecoveryEv
            return "hsv|lin|\(lin.sourceId)|\(lin.temperatureKelvin.bitPattern)|\(netEv.bitPattern)|\(lin.decoderRecoveryEv.bitPattern)|\(filmID ?? "")|\(clampedStrength)|\(dev)"
        }
        return "hsv|disp|\(filmID ?? "")|\(clampedStrength)|\(dev)"
    }

    /// Grain key: depends ONLY on grain parameters + target geometry + film color/neutralize context (NO LUT/exposure/post fields).
    static func grainKey(
        resolvedGrainID: String,
        intensity: Int,
        format: Int,
        manualSize: Float,
        seed: Int64,
        width: Int,
        height: Int,
        filmToken: String,
        byteSize: Int32
    ) -> String {
        "grain|\(resolvedGrainID)|\(intensity)|\(format)|\(manualSize.bitPattern)|\(seed)|\(width)x\(height)|\(filmToken)|\(byteSize)"
    }
}

/// Thread-safe, memory-bounded LRU reuse pool for `.storageModeShared` `MTLTexture`s
/// used by tiled GPU passes (`PortraitRetouch`, `LensBokeh`), eliminating per-tile texture churn
/// and automatically purging on iOS memory warnings.
final class MetalTexturePool: @unchecked Sendable {
    static let shared = MetalTexturePool()

    private struct Key: Hashable {
        let deviceID: ObjectIdentifier
        let pixelFormat: UInt
        let width: Int
        let height: Int
        let usage: UInt
    }

    private struct Entry {
        let key: Key
        let texture: MTLTexture
        let bytes: Int
        var lastUsed: UInt64
    }

    private static var maxPooledBytes: Int {
        RuntimeEnvironment.isLiveContainer ? 32 * 1024 * 1024 : 64 * 1024 * 1024
    }
    private static let maxSingleTextureBytes = 32 * 1024 * 1024
    private static let maxTexturesPerBucket = 4

    private let lock = NSLock()
    private var buckets: [Key: [Entry]] = [:]
    private var totalBytes = 0
    private var tick: UInt64 = 0
    private var memoryWarningPausedUntil: CFAbsoluteTime = 0
    private var observer: NSObjectProtocol?

    init() {
        #if canImport(UIKit)
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.purgeAll(pauseSeconds: 15.0)
        }
        #endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    static func estimatedBytes(pixelFormat: MTLPixelFormat, width: Int, height: Int) -> Int {
        let bpp: Int
        switch pixelFormat {
        case .rgba32Float: bpp = 16
        case .rgba16Float, .rgba16Unorm: bpp = 8
        case .rgba8Unorm, .bgra8Unorm, .r32Float: bpp = 4
        case .r16Float, .r16Unorm: bpp = 2
        case .r8Unorm: bpp = 1
        default: bpp = 4
        }
        return max(0, width) * max(0, height) * bpp
    }

    func checkout(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        usage: MTLTextureUsage
    ) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let key = Key(
            deviceID: ObjectIdentifier(device),
            pixelFormat: pixelFormat.rawValue,
            width: width,
            height: height,
            usage: usage.rawValue
        )
        lock.lock()
        if var list = buckets[key], let entry = list.popLast() {
            if list.isEmpty { buckets.removeValue(forKey: key) } else { buckets[key] = list }
            totalBytes = max(0, totalBytes - entry.bytes)
            lock.unlock()
            return entry.texture
        }
        lock.unlock()

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    /// Returns a completed (not in-flight on GPU) texture to the reuse pool.
    func checkin(_ texture: MTLTexture) {
        let bytes = Self.estimatedBytes(
            pixelFormat: texture.pixelFormat,
            width: texture.width,
            height: texture.height
        )
        guard bytes > 0, bytes <= Self.maxSingleTextureBytes else { return }
        let cap = Self.maxPooledBytes
        guard bytes <= cap else { return }

        let key = Key(
            deviceID: ObjectIdentifier(texture.device),
            pixelFormat: texture.pixelFormat.rawValue,
            width: texture.width,
            height: texture.height,
            usage: texture.usage.rawValue
        )

        lock.lock()
        defer { lock.unlock() }
        guard CFAbsoluteTimeGetCurrent() >= memoryWarningPausedUntil else { return }
        if let existing = buckets[key], existing.count >= Self.maxTexturesPerBucket {
            return
        }
        while totalBytes + bytes > cap {
            guard evictOldestLocked() else { return }
        }
        tick &+= 1
        buckets[key, default: []].append(Entry(key: key, texture: texture, bytes: bytes, lastUsed: tick))
        totalBytes += bytes
    }

    func purgeAll(pauseSeconds: TimeInterval = 0) {
        lock.lock()
        if pauseSeconds > 0 {
            memoryWarningPausedUntil = max(memoryWarningPausedUntil, CFAbsoluteTimeGetCurrent() + pauseSeconds)
        }
        buckets.removeAll()
        totalBytes = 0
        lock.unlock()
    }

    private func evictOldestLocked() -> Bool {
        var bestKey: Key?
        var bestIndex = -1
        var bestTick = UInt64.max
        for (k, list) in buckets {
            for (idx, entry) in list.enumerated() where entry.lastUsed < bestTick {
                bestTick = entry.lastUsed
                bestKey = k
                bestIndex = idx
            }
        }
        guard let k = bestKey, bestIndex >= 0, var list = buckets[k] else { return false }
        let removed = list.remove(at: bestIndex)
        if list.isEmpty { buckets.removeValue(forKey: k) } else { buckets[k] = list }
        totalBytes = max(0, totalBytes - removed.bytes)
        return true
    }
}
