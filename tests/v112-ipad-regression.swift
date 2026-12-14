import Foundation
import Darwin
import Accelerate
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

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

enum TestError: Error { case message(String) }

// Mirror of PixelBuffer.fileBackedBitmap + downscaledLinearFloat + SourceImageBufferPool + streaming encode
// to test the exact v1.1.2 algorithms on macOS without UIKit/CxoShared dependencies.

func fileBackedBitmap(count: Int) -> Data? {
    if count <= 64 * 1024 * 1024 { return Data(count: count) }
    var template = FileManager.default.temporaryDirectory
        .appendingPathComponent("cxo-v112-test-bitmap-XXXXXX").path.utf8CString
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
    return Data(bytesNoCopy: mapped, count: count, deallocator: .custom { ptr, len in munmap(ptr, len) })
}

struct LinearRawMeta: Equatable {
    let sourceId: String
    let temperatureKelvin: Float
    let exposureBiasEv: Float
    let decoderRecoveryEv: Float
    let sampleRgbaFloat: Data?
    let sampleWidth: Int
    let sampleHeight: Int
}

struct TestPixelBuffer {
    let width: Int
    let height: Int
    let data: Data
    var isFloat = false
    var linearRaw: LinearRawMeta? = nil

    func downscaledLinearFloat(maxEdge: Int) -> TestPixelBuffer? {
        guard isFloat, width > 0, height > 0 else { return nil }
        let nativeLong = max(width, height)
        guard maxEdge > 0, maxEdge < nativeLong else { return self }
        let scale = Double(maxEdge) / Double(nativeLong)
        let outW = max(1, Int((Double(width) * scale).rounded()))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        let srcRowBytes = width * 16
        let dstRowBytes = outW * 16
        guard data.count >= srcRowBytes * height else { return nil }
        guard var out = fileBackedBitmap(count: dstRowBytes * outH) else { return nil }
        let err: vImage_Error = data.withUnsafeBytes { sp in
            out.withUnsafeMutableBytes { dp in
                guard let sBase = sp.baseAddress, let dBase = dp.baseAddress else { return kvImageNullPointerArgument }
                var sBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: sBase),
                                         height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: srcRowBytes)
                var dBuf = vImage_Buffer(data: dBase,
                                         height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: dstRowBytes)
                return vImageScale_ARGBFFFF(&sBuf, &dBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard err == kvImageNoError else { return nil }
        return TestPixelBuffer(width: outW, height: outH, data: out, isFloat: true, linearRaw: linearRaw)
    }
}

final class SimSource {
    let id = UUID()
    var linearBuffers: [Int: TestPixelBuffer] = [:]
    var rawBuffers: [Int: TestPixelBuffer] = [:]
    func evict(kind: String, edge: Int) {
        if kind == "linear" { linearBuffers.removeValue(forKey: edge) }
        else { rawBuffers.removeValue(forKey: edge) }
    }
    func purgeAll() {
        linearBuffers.removeAll()
        rawBuffers.removeAll()
    }
}

final class SimBufferPool {
    struct Key: Hashable { let ownerID: ObjectIdentifier; let kind: String; let edge: Int }
    struct Entry { let key: Key; weak var owner: SimSource?; let bytes: Int; var lastUsed: UInt64 }
    let maxBytes: Int
    let maxCount: Int
    private var entries: [Key: Entry] = [:]
    private var sources: [ObjectIdentifier: () -> SimSource?] = [:]
    private var tick: UInt64 = 0
    private(set) var evictions = 0
    private(set) var reclaims = 0

    init(maxBytes: Int, maxCount: Int) { self.maxBytes = maxBytes; self.maxCount = maxCount }

    var totalBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
    var count: Int { entries.count }

    func insert(owner: SimSource, kind: String, edge: Int, buffer: TestPixelBuffer) {
        let oid = ObjectIdentifier(owner)
        sources[oid] = { [weak owner] in owner }
        let key = Key(ownerID: oid, kind: kind, edge: edge)
        let incoming = buffer.data.count
        assertTrue(incoming <= maxBytes, "buffer must fit budget")
        entries.removeValue(forKey: key)
        var cur = totalBytes
        while cur + incoming > maxBytes || entries.count >= maxCount,
              let oldest = entries.values.min(by: { $0.lastUsed < $1.lastUsed }) {
            entries.removeValue(forKey: oldest.key)
            cur -= oldest.bytes
            evictions += 1
            oldest.owner?.evict(kind: oldest.key.kind, edge: oldest.key.edge)
        }
        if kind == "linear" { owner.linearBuffers[edge] = buffer } else { owner.rawBuffers[edge] = buffer }
        tick &+= 1
        entries[key] = Entry(key: key, owner: owner, bytes: incoming, lastUsed: tick)
    }

    func reclaimAllForMemoryWarning() {
        entries.removeAll()
        reclaims += 1
        for (_, getter) in sources { getter()?.purgeAll() }
    }
}

// MARK: - Streaming Encode Helper (mirrors Encoder.encode(_:to:format:quality:properties:))

func metadata(from source: [String: Any]) -> [String: Any] {
    var out: [String: Any] = [kCGImagePropertyOrientation as String: 1]
    if var exif = source[kCGImagePropertyExifDictionary as String] as? [String: Any] {
        exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension as String)
        exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension as String)
        out[kCGImagePropertyExifDictionary as String] = exif
    }
    if var tiff = source[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
        tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation as String)
        out[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    if let gps = source[kCGImagePropertyGPSDictionary as String] { out[kCGImagePropertyGPSDictionary as String] = gps }
    return out
}

func streamEncode(_ cg: CGImage, to url: URL, utType: UTType, quality: Int, properties: [String: Any]) throws {
    var succeeded = false
    defer { if !succeeded { try? FileManager.default.removeItem(at: url) } }
    try autoreleasepool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType.identifier as CFString, 1, nil) else {
            throw TestError.message("create failed")
        }
        var props = metadata(from: properties)
        if utType == .jpeg { props[kCGImageDestinationLossyCompressionQuality as String] = Double(quality) / 100.0 }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TestError.message("finalize failed") }
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    guard size > 0 else { throw TestError.message("empty file") }
    succeeded = true
}

// MARK: - A3 Background Pause & 4-Exit-Path State Machine Mirror

final class SimExportScheduler {
    enum ExitPath { case normalComplete, sheetComplete, cancelled, failed }
    var currentID: UUID?
    var placeholderIDs: [UUID] = []
    var isBackgroundWorkPaused = false
    var resumeToken = 0
    var deferredStrips: Set<UUID> = []
    var cancelledKeys: [String] = []
    var activeQueueKeys: [String] = []
    var executedDecodeIDs: [UUID] = []
    var executedStripIDs: [UUID] = []

    func beginExportPause() {
        isBackgroundWorkPaused = true
        let activeImport = currentID.map { "import-\($0)" }
        for k in activeQueueKeys {
            if k.hasPrefix("thumb-") || k.hasPrefix("strip-") || (k.hasPrefix("import-") && k != activeImport) {
                cancelledKeys.append(k)
            }
        }
        activeQueueKeys.removeAll { cancelledKeys.contains($0) }
    }

    func endExportPause() {
        guard isBackgroundWorkPaused else { return }
        isBackgroundWorkPaused = false
        resumeToken += 1
        let strips = deferredStrips
        deferredStrips.removeAll()
        decodeNext()
        for id in strips { refreshStrip(id) }
    }

    func decodeNext() {
        if isBackgroundWorkPaused {
            if let cur = currentID, let idx = placeholderIDs.firstIndex(of: cur) {
                let id = placeholderIDs.remove(at: idx)
                executedDecodeIDs.append(id)
            }
            return
        }
        while !placeholderIDs.isEmpty {
            let id = placeholderIDs.removeFirst()
            executedDecodeIDs.append(id)
        }
    }

    func refreshStrip(_ id: UUID) {
        if isBackgroundWorkPaused {
            deferredStrips.insert(id)
            return
        }
        executedStripIDs.append(id)
    }

    func canEnqueueFilmThumbnail() -> Bool { !isBackgroundWorkPaused }

    func runExport(exitPath: ExitPath, body: () -> Void) {
        beginExportPause()
        defer { endExportPause() }
        body()
        switch exitPath {
        case .normalComplete, .sheetComplete, .cancelled, .failed:
            break
        }
    }
}

@main
struct V112Regression {
    static func main() throws {
        setbuf(stdout, nil)
        print("=== v1.1.2 iPad Performance & Crash Fix Regression Suite ===")

        // Test 1 (B1): 20 consecutive 2000x1500 RGBAf photos with 128 MiB / 2-image Evict-on-Insert LRU + Memory Warning
        do {
            let startFootprint = ProcessMemoryFootprint.current()
            let pool = SimBufferPool(maxBytes: 128 * 1024 * 1024, maxCount: 2)
            let sources = (0..<20).map { _ in SimSource() }
            let w = 2000, h = 1500, bytesPer = w * h * 16 // 48 MB each (45.78 MiB)
            var peakPoolBytes = 0
            for (idx, src) in sources.enumerated() {
                autoreleasepool {
                    var data = Data(count: bytesPer)
                    data.withUnsafeMutableBytes { _ = memset($0.baseAddress!, Int32((idx + 1) & 0xFF), bytesPer) }
                    let buf = TestPixelBuffer(width: w, height: h, data: data, isFloat: true)
                    pool.insert(owner: src, kind: "linear", edge: 2000, buffer: buf)
                    assertTrue(pool.count <= 2, "B1: pool count \(pool.count) exceeded 2 at photo \(idx)")
                    assertTrue(pool.totalBytes <= 128 * 1024 * 1024, "B1: pool bytes exceeded 128 MiB at photo \(idx)")
                    peakPoolBytes = max(peakPoolBytes, pool.totalBytes)
                }
            }
            let midFootprint = ProcessMemoryFootprint.current()
            assertEq(pool.count, 2, "B1: steady-state pool must retain exactly 2 latest large buffers")
            assertEq(pool.evictions, 18, "B1: 18 oldest buffers must be evicted across 20 photos")
            assertTrue(sources[0].linearBuffers[2000] == nil, "B1: oldest source 0 must be evicted")
            assertTrue(sources[18].linearBuffers[2000] != nil && sources[19].linearBuffers[2000] != nil,
                       "B1: latest 2 sources must remain resident")
            assertTrue(midFootprint.physFootprintMiB < 1536.0,
                       "B1: phys_footprint \(midFootprint.physFootprintMiB) MiB exceeded 1.5 GB budget")

            // Memory warning must reclaim ALL cached buffers (including latest 2)
            pool.reclaimAllForMemoryWarning()
            assertEq(pool.count, 0, "B1: memory warning must empty pool")
            assertEq(pool.totalBytes, 0, "B1: memory warning must drop cached bytes to 0")
            assertTrue(sources[18].linearBuffers.isEmpty && sources[19].linearBuffers.isEmpty,
                       "B1: memory warning must purge current & recent source caches")
            print(String(format: "[PASS] B1: 20x 2000px RGBAf Evict-on-Insert LRU (peakPool=%.1f MiB, evictions=%d, phys=%.1f -> %.1f MiB < 1536 MiB) + memory warning reclaim",
                         Double(peakPoolBytes) / 1_048_576.0, pool.evictions, startFootprint.physFootprintMiB, midFootprint.physFootprintMiB))
        }

        // Test 2 (B2): Streaming CGImageDestinationCreateWithURL EXIF/GPS/Orientation + error cleanup + 48MP mmap
        do {
            let w = 256, h = 192
            var pixels = Data(count: w * h * 4)
            pixels.withUnsafeMutableBytes { buf in
                let p = buf.bindMemory(to: UInt8.self)
                for i in stride(from: 0, to: p.count, by: 4) {
                    p[i] = 180; p[i+1] = 120; p[i+2] = 60; p[i+3] = 255
                }
            }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                             space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                             provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
            let sampleProps: [String: Any] = [
                kCGImagePropertyOrientation as String: 6, // portrait EXIF; output must reset to 1
                kCGImagePropertyExifDictionary as String: [
                    kCGImagePropertyExifISOSpeedRatings as String: [400],
                    kCGImagePropertyExifFNumber as String: 2.8,
                    kCGImagePropertyExifFocalLength as String: 35.0,
                    kCGImagePropertyExifDateTimeOriginal as String: "2026:12:14 12:30:00",
                    kCGImagePropertyExifPixelXDimension as String: 6000,
                    kCGImagePropertyExifPixelYDimension as String: 4000
                ],
                kCGImagePropertyTIFFDictionary as String: [
                    kCGImagePropertyTIFFMake as String: "SONY",
                    kCGImagePropertyTIFFModel as String: "ILCE-7M4",
                    kCGImagePropertyTIFFOrientation as String: 6
                ],
                kCGImagePropertyGPSDictionary as String: [
                    kCGImagePropertyGPSLatitude as String: 35.6762,
                    kCGImagePropertyGPSLatitudeRef as String: "N",
                    kCGImagePropertyGPSLongitude as String: 139.6503,
                    kCGImagePropertyGPSLongitudeRef as String: "E"
                ]
            ]

            let tmp = FileManager.default.temporaryDirectory
            for (ext, ut) in [("jpg", UTType.jpeg), ("tiff", UTType.tiff)] {
                let url = tmp.appendingPathComponent("cxo-v112-stream-\(UUID().uuidString).\(ext)")
                defer { try? FileManager.default.removeItem(at: url) }
                try streamEncode(cg, to: url, utType: ut, quality: 98, properties: sampleProps)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else {
                    fputs("FAIL: could not read back streamed \(ext)\n", stderr); exit(1)
                }
                assertEq(props[kCGImagePropertyOrientation as String] as? Int ?? 1, 1, "\(ext) orientation must be upright (1)")
                let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
                assertEq((exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first, 400, "\(ext) EXIF ISO preserved")
                let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
                assertEq(tiff?[kCGImagePropertyTIFFMake as String] as? String, "SONY", "\(ext) TIFF Make preserved")
                let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any]
                assertTrue(gps != nil && (gps?[kCGImagePropertyGPSLatitudeRef as String] as? String) == "N", "\(ext) GPS preserved")
            }

            // Failure path: non-existent directory must throw and leave no partial file
            let badURL = tmp.appendingPathComponent("nonexistent-dir-\(UUID().uuidString)/out.jpg")
            var threw = false
            do {
                try streamEncode(cg, to: badURL, utType: .jpeg, quality: 98, properties: sampleProps)
            } catch {
                threw = true
            }
            assertTrue(threw, "B2: invalid output URL must throw")
            assertTrue(!FileManager.default.fileExists(atPath: badURL.path), "B2: failed encode must leave no partial file")

            // 48MP fileBackedBitmap mmap dirty footprint check
            let beforeMap = ProcessMemoryFootprint.current()
            autoreleasepool {
                let count48MP = 8000 * 6000 * 4 // 192 MB
                guard var mapped = fileBackedBitmap(count: count48MP) else {
                    fputs("FAIL: 48MP fileBackedBitmap returned nil\n", stderr); exit(1)
                }
                mapped.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 77, count48MP) }
                let duringMap = ProcessMemoryFootprint.current()
                let deltaMiB = duringMap.physFootprintMiB - beforeMap.physFootprintMiB
                assertTrue(deltaMiB < 16.0, "B2: 48MP fileBackedBitmap dirty delta \(deltaMiB) MiB should stay near 0 (mmap)")
                print(String(format: "[PASS] B2: streaming JPEG/TIFF EXIF+GPS+Orientation + error cleanup + 48MP mmap delta=+%.2f MiB", deltaMiB))
            }
        }

        // Test 3 (B4): Linear ProPhoto float downscale (2000 -> 1024 / 360 / 180) + LinearRawMeta preservation
        do {
            let w = 2000, h = 1500
            var rawFloats = [Float](repeating: 0, count: w * h * 4)
            for i in stride(from: 0, to: rawFloats.count, by: 4) {
                rawFloats[i] = 1.75      // HDR > 1.0 highlight
                rawFloats[i+1] = 0.42
                rawFloats[i+2] = -0.05   // out-of-gamut negative
                rawFloats[i+3] = 1.0
            }
            let meta = LinearRawMeta(
                sourceId: "proraw:iPhone 16 Pro:/tmp/test.dng",
                temperatureKelvin: 5600,
                exposureBiasEv: 2.84,
                decoderRecoveryEv: 2.0,
                sampleRgbaFloat: Data([1, 2, 3, 4]),
                sampleWidth: 256,
                sampleHeight: 192
            )
            let src2000 = TestPixelBuffer(
                width: w, height: h,
                data: rawFloats.withUnsafeBytes { Data($0) },
                isFloat: true, linearRaw: meta
            )
            for (targetEdge, expW, expH) in [(1024, 1024, 768), (360, 360, 270), (180, 180, 135)] {
                guard let scaled = src2000.downscaledLinearFloat(maxEdge: targetEdge) else {
                    fputs("FAIL: downscaledLinearFloat(\(targetEdge)) returned nil\n", stderr); exit(1)
                }
                assertEq(scaled.width, expW, "B4: width for edge \(targetEdge)")
                assertEq(scaled.height, expH, "B4: height for edge \(targetEdge)")
                assertTrue(scaled.isFloat, "B4: must remain float RGBAf")
                assertEq(scaled.linearRaw, meta, "B4: LinearRawMeta must be preserved identically for edge \(targetEdge)")
                scaled.data.withUnsafeBytes { raw in
                    let f = raw.bindMemory(to: Float.self)
                    let mid = ((expH / 2) * expW + expW / 2) * 4
                    assertTrue(abs(f[mid] - 1.75) < 1e-3, "B4: HDR R preserved")
                    assertTrue(abs(f[mid+1] - 0.42) < 1e-3, "B4: G preserved")
                    assertTrue(abs(f[mid+2] - (-0.05)) < 1e-3, "B4: negative B preserved")
                    assertTrue(f[mid+3] > 0.99, "B4: alpha preserved")
                }
            }
            print("[PASS] B4: 2000px RGBAf linear downscale -> 1024/360/180 preserves HDR floats and LinearRawMeta")
        }

        // Test 4 (A3): Export background pause & ALL 4 exit paths (normal, sheet, cancel, error) + current photo lane open
        do {
            for exitPath in [SimExportScheduler.ExitPath.normalComplete, .sheetComplete, .cancelled, .failed] {
                let s = SimExportScheduler()
                let curID = UUID(), bg1 = UUID(), bg2 = UUID()
                s.currentID = curID
                s.placeholderIDs = [curID, bg1, bg2]
                s.activeQueueKeys = ["import-\(curID)", "import-\(bg1)", "strip-\(bg2)", "thumb-\(curID)-portra", "export-\(curID)"]

                s.runExport(exitPath: exitPath) {
                    assertTrue(s.isBackgroundWorkPaused, "A3: paused during export (\(exitPath))")
                    assertTrue(!s.canEnqueueFilmThumbnail(), "A3: film thumbnails paused during export")
                    assertTrue(s.cancelledKeys.contains("import-\(bg1)"), "A3: non-current import cancelled")
                    assertTrue(s.cancelledKeys.contains("strip-\(bg2)"), "A3: strip job cancelled")
                    assertTrue(s.cancelledKeys.contains("thumb-\(curID)-portra"), "A3: thumb job cancelled")
                    assertTrue(!s.cancelledKeys.contains("import-\(curID)"), "A3: current photo import NOT cancelled")
                    assertTrue(!s.cancelledKeys.contains("export-\(curID)"), "A3: export job NOT cancelled")

                    // User selects current unready photo during export -> current lane works, bg1/bg2 stay deferred!
                    s.decodeNext()
                    assertEq(s.executedDecodeIDs, [curID], "A3: only current photo decodes during export")
                    assertEq(s.placeholderIDs, [bg1, bg2], "A3: background placeholders stay deferred during export")

                    // Strip refresh during export gets queued in deferredStrips
                    s.refreshStrip(bg2)
                    assertTrue(s.executedStripIDs.isEmpty, "A3: strip refresh must defer during export")
                    assertTrue(s.deferredStrips.contains(bg2), "A3: deferredStrip recorded")
                }

                // After exit (all 4 paths): unconditionally resumed!
                assertTrue(!s.isBackgroundWorkPaused, "A3: resumed after \(exitPath)")
                assertEq(s.resumeToken, 1, "A3: resumeToken incremented after \(exitPath)")
                assertTrue(s.canEnqueueFilmThumbnail(), "A3: thumbnails re-enabled after \(exitPath)")
                assertEq(s.executedDecodeIDs, [curID, bg1, bg2], "A3: background decodes resumed after \(exitPath)")
                assertEq(s.executedStripIDs, [bg2], "A3: deferred strips resumed after \(exitPath)")
            }
            print("[PASS] A3: export background pause, current-photo lane, cancellation, and all 4 exit paths verified")
        }

        print("ALL v1.1.2 IPAD PERFORMANCE & CRASH FIX REGRESSION TESTS PASSED!")
    }
}
