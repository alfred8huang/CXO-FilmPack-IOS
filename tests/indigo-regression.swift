import Foundation
import CoreImage
import ImageIO
import Metal

// MARK: - Minimal macOS shims for non-UIKit / non-CxoShared types referenced by production Pixels.swift

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

enum IndigoColorMode: String, CaseIterable, Sendable {
    case linear = "linear"
    case adobeSDR = "adobeSDR"
}

enum RawPipeline: String, Sendable {
    case original
}

final class FilmRuntime: @unchecked Sendable {}

// MARK: - Assertion Helpers

@inline(__always)
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

// MARK: - Synthetic TIFF/DNG Builder for MaskSubArea Tests

private func buildSyntheticDNGWithMaskSubArea(
    maskWidth: Int,
    maskHeight: Int,
    subAreaType: UInt16 = 4,
    subAreaCount: UInt32 = 4,
    subAreaValues: [UInt32],
    truncatePayloadBytes: Int? = nil,
    maskName: String = "sky"
) -> Data {
    var out = Data()
    func appendU16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    func appendU32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    func patchU32(at offset: Int, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            out.replaceSubrange(offset..<(offset + 4), with: bytes)
        }
    }

    // Little-endian TIFF header
    out.append(contentsOf: [0x49, 0x49])
    appendU16(42)
    appendU32(8) // IFD0 at offset 8

    // IFD0: 3 entries (Orientation=274, Software=305, SubIFDs=330)
    appendU16(3)
    appendU16(274); appendU16(3); appendU32(1); appendU16(1); appendU16(0)
    let softwareBytes = Array("Project Indigo\0".utf8)
    appendU16(305); appendU16(2); appendU32(UInt32(softwareBytes.count))
    let softwareOffPatch = out.count; appendU32(0)
    appendU16(330); appendU16(4); appendU32(2)
    let subIFDsOffPatch = out.count; appendU32(0)
    appendU32(0)

    patchU32(at: softwareOffPatch, UInt32(out.count))
    out.append(contentsOf: softwareBytes)
    while out.count % 4 != 0 { out.append(0) }

    patchU32(at: subIFDsOffPatch, UInt32(out.count))
    let subIFD0PtrPatch = out.count; appendU32(0)
    let subIFD1PtrPatch = out.count; appendU32(0)

    // SubIFD 0: Linear RAW IFD
    patchU32(at: subIFD0PtrPatch, UInt32(out.count))
    appendU16(4)
    appendU16(254); appendU16(4); appendU32(1); appendU32(0)
    appendU16(256); appendU16(4); appendU32(1); appendU32(512)
    appendU16(257); appendU16(4); appendU32(1); appendU32(384)
    appendU16(262); appendU16(3); appendU32(1); appendU16(34892); appendU16(0)
    appendU32(0)

    // SubIFD 1: Semantic Mask IFD (NewSubfileType=65540)
    patchU32(at: subIFD1PtrPatch, UInt32(out.count))
    let maskNameBytes = Array((maskName + "\0").utf8)
    let maskPixels = [UInt8](repeating: 255, count: maskWidth * maskHeight)
    appendU16(10)
    appendU16(254); appendU16(4); appendU32(1); appendU32(65540)
    appendU16(256); appendU16(4); appendU32(1); appendU32(UInt32(maskWidth))
    appendU16(257); appendU16(4); appendU32(1); appendU32(UInt32(maskHeight))
    appendU16(258); appendU16(3); appendU32(1); appendU16(8); appendU16(0)
    appendU16(259); appendU16(3); appendU32(1); appendU16(1); appendU16(0)
    appendU16(273); appendU16(4); appendU32(1)
    let stripOffPatch = out.count; appendU32(0)
    appendU16(278); appendU16(4); appendU32(1); appendU32(UInt32(maskHeight))
    appendU16(279); appendU16(4); appendU32(1); appendU32(UInt32(maskPixels.count))
    appendU16(52526); appendU16(2); appendU32(UInt32(maskNameBytes.count))
    if maskNameBytes.count <= 4 {
        for b in maskNameBytes { out.append(b) }
        for _ in maskNameBytes.count..<4 { out.append(0) }
    } else {
        fatalError("keep maskName <= 3 chars for inline test")
    }
    // Tag 52536: MaskSubArea
    appendU16(52536); appendU16(subAreaType); appendU32(subAreaCount)
    let subAreaOffPatch = out.count; appendU32(0)
    appendU32(0)

    while out.count % 4 != 0 { out.append(0) }
    patchU32(at: stripOffPatch, UInt32(out.count))
    out.append(contentsOf: maskPixels)
    while out.count % 4 != 0 { out.append(0) }

    // Write MaskSubArea payload at the very end so truncation tests can trim trailing bytes cleanly.
    patchU32(at: subAreaOffPatch, UInt32(out.count))
    var payload = Data()
    for v in subAreaValues {
        if subAreaType == 3 {
            var le = UInt16(truncatingIfNeeded: v).littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        } else {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
    }
    if let trunc = truncatePayloadBytes {
        out.append(payload.prefix(trunc))
    } else {
        out.append(payload)
    }
    return out
}

// MARK: - Rendering Utilities

private let linSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
private let sharedCI = CIContext(options: [
    .workingColorSpace: linSRGB,
    .workingFormat: CIFormat.RGBAf.rawValue,
    .cacheIntermediates: false
])

private func renderRGBAf(_ image: CIImage, colorSpace: CGColorSpace = linSRGB) throws -> (width: Int, height: Int, floats: [Float]) {
    let ext = image.extent.integral
    let w = Int(ext.width), h = Int(ext.height)
    expect(w > 0 && h > 0, "renderRGBAf requires positive extent, got \(ext)")
    var floats = [Float](repeating: 0, count: w * h * 4)
    try floats.withUnsafeMutableBytes { p in
        let dst = CIRenderDestination(bitmapData: p.baseAddress!, width: w, height: h,
                                      bytesPerRow: w * 16, format: .RGBAf)
        dst.colorSpace = colorSpace
        let task = try sharedCI.startTask(toRender: image, from: ext, to: dst, at: .zero)
        _ = try task.waitUntilCompleted()
    }
    return (w, h, floats)
}

private func makeConstantHDRImage(width: Int, height: Int, r: Float, g: Float, b: Float, a: Float = 1.0) -> CIImage {
    var floats = [Float](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: floats.count, by: 4) {
        floats[i] = r; floats[i + 1] = g; floats[i + 2] = b; floats[i + 3] = a
    }
    let data = floats.withUnsafeBytes { Data($0) }
    return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                   format: .RGBAf, colorSpace: linSRGB)
}

private func makeGradientHDRImage(width: Int, height: Int) -> CIImage {
    var floats = [Float](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 4
            let u = Float(x) / Float(max(1, width - 1))
            let v = Float(y) / Float(max(1, height - 1))
            floats[idx] = u * 2.5
            floats[idx + 1] = (0.5 * u + 0.5 * v) * 2.5
            floats[idx + 2] = v * 2.5
            floats[idx + 3] = 1.0
        }
    }
    let data = floats.withUnsafeBytes { Data($0) }
    return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                   format: .RGBAf, colorSpace: linSRGB)
}

private func meanLumaFloat(_ buf: PixelBuffer) -> Double {
    precondition(buf.isFloat)
    return buf.data.withUnsafeBytes { raw in
        let f = raw.bindMemory(to: Float.self)
        var sum: Double = 0
        let count = buf.width * buf.height
        for i in 0..<count {
            let o = i * 4
            sum += Double(0.2126 * f[o] + 0.7152 * f[o + 1] + 0.0722 * f[o + 2])
        }
        return sum / Double(max(1, count))
    }
}

private func meanLumaSRGB16(_ buf: PixelBuffer) -> Double {
    precondition(buf.is16 && !buf.isFloat)
    return buf.data.withUnsafeBytes { raw in
        let u = raw.bindMemory(to: UInt16.self)
        var sum: Double = 0
        let count = buf.width * buf.height
        for i in 0..<count {
            let o = i * 4
            sum += (0.2126 * Double(u[o]) + 0.7152 * Double(u[o + 1]) + 0.0722 * Double(u[o + 2])) / 65535.0
        }
        return sum / Double(max(1, count))
    }
}

// MARK: - Main Test Suite

@main
struct IndigoRegressionTests {
    static func main() throws {
        let rawDirs = [
            ProcessInfo.processInfo.environment["RAW_TEST_DIR"],
            "Raw-Test",
            "../Raw-Test"
        ].compactMap { $0 }.filter { !$0.isEmpty }
        func resolveSample(_ filename: String) -> String {
            for dir in rawDirs {
                let candidate = (dir as NSString).appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: candidate) { return candidate }
            }
            return "Raw-Test/\(filename)"
        }
        let indigoPath = resolveSample("Project Indigo_20250710.dng")
        let proRawPath = resolveSample("Iphone PRORAW IMG_1800.DNG")
        let indigoURL = URL(fileURLWithPath: indigoPath)
        let proRawURL = URL(fileURLWithPath: proRawPath)
        expect(FileManager.default.fileExists(atPath: indigoPath), "Missing sample file: \(indigoPath)")
        expect(FileManager.default.fileExists(atPath: proRawPath), "Missing sample file: \(proRawPath)")

        // Compile IndigoRender.metal into a real MTLLibrary so IndigoRender.processMetal executes on GPU!
        guard let device = MTLCreateSystemDefaultDevice() else {
            fputs("FAIL: MTLCreateSystemDefaultDevice() returned nil (run with GPU access)\n", stderr)
            exit(1)
        }
        let metalSrc = try String(contentsOfFile: "iOS/CXOFilmPack/Core/IndigoRender.metal", encoding: .utf8)
        let metalLib = try device.makeLibrary(source: metalSrc, options: nil)
        IndigoRender.customMetalLibrary = metalLib

        let runtime = FilmRuntime()

        // ── Test 1: DNGProfile.parse on Raw-Test/Project Indigo_20250710.dng ──
        let rawData = try Data(contentsOf: indigoURL, options: .mappedIfSafe)
        guard let profile = DNGProfile.parse(rawData) else {
            fputs("FAIL: DNGProfile.parse returned nil\n", stderr)
            exit(1)
        }
        expect(profile.isIndigo == true, "Expected isIndigo == true")
        expect(profile.needsAdobeRender == true, "Expected needsAdobeRender == true")
        if let be = profile.baselineExposure {
            expect(abs(be - (-1.49)) < 1e-6, "Expected baselineExposure == -1.49, got \(be)")
        } else {
            expect(false, "Expected non-nil baselineExposure")
        }
        if let beo = profile.baselineExposureOffset {
            expect(abs(beo - (-0.47)) < 1e-6, "Expected baselineExposureOffset == -0.47, got \(beo)")
        } else {
            expect(false, "Expected non-nil baselineExposureOffset")
        }
        guard let gm = profile.gainMap else {
            fputs("FAIL: Expected gainMap\n", stderr)
            exit(1)
        }
        expect(gm.pointsV == 96 && gm.pointsH == 128 && gm.pointsN == 16,
               "Expected gainMap 96x128x16, got \(gm.pointsV)x\(gm.pointsH)x\(gm.pointsN)")
        guard let skyMask = profile.masks.first(where: { $0.name == "sky" }) else {
            fputs("FAIL: Expected sky mask\n", stderr)
            exit(1)
        }
        expect(skyMask.fullWidth == 512 && skyMask.fullHeight == 384,
               "Expected sky mask fullWidth=512, fullHeight=384, got \(skyMask.fullWidth)x\(skyMask.fullHeight)")
        expect(skyMask.width == 512 && skyMask.height == 384 && skyMask.left == 0 && skyMask.top == 0,
               "Expected sky mask 512x384 at (0,0), got \(skyMask.width)x\(skyMask.height) at (\(skyMask.left),\(skyMask.top))")
        print("PASS [1/7]: DNGProfile.parse Project Indigo (isIndigo=true, BE=-1.49, GainMap=96x128x16, sky=512x384)")

        // ── Test 2: MaskSubArea valid partial crop + P1-04 malformed type / truncated / OOB / >Int32.max safety ──
        let synthDNG = buildSyntheticDNGWithMaskSubArea(
            maskWidth: 200, maskHeight: 150,
            subAreaValues: [10, 20, 512, 384]
        )
        guard let synthProfile = DNGProfile.parse(synthDNG),
              let synthMask = synthProfile.masks.first(where: { $0.name == "sky" }) else {
            fputs("FAIL: Failed to parse synthetic DNG partial MaskSubArea\n", stderr)
            exit(1)
        }
        expect(synthMask.top == 10 && synthMask.left == 20,
               "MaskSubArea top/left degenerated: top=\(synthMask.top), left=\(synthMask.left)")
        expect(synthMask.fullWidth == 512 && synthMask.fullHeight == 384,
               "MaskSubArea fullWidth/fullHeight inverted or degenerated: \(synthMask.fullWidth)x\(synthMask.fullHeight)")
        expect(synthMask.width == 200 && synthMask.height == 150,
               "MaskSubArea WxH mismatch: \(synthMask.width)x\(synthMask.height)")

        // 2a. Wrong TIFF type (SHORT = 3 instead of LONG = 4) -> must fall back to (0, 0, W, H)
        let badTypeDNG = buildSyntheticDNGWithMaskSubArea(
            maskWidth: 200, maskHeight: 150,
            subAreaType: 3, subAreaCount: 4,
            subAreaValues: [10, 20, 512, 384]
        )
        let badTypeMask = DNGProfile.parse(badTypeDNG)?.masks.first(where: { $0.name == "sky" })
        expect(badTypeMask != nil && badTypeMask!.left == 0 && badTypeMask!.top == 0 &&
               badTypeMask!.fullWidth == 200 && badTypeMask!.fullHeight == 150,
               "Wrong TIFF type for MaskSubArea must fall back to full mask")

        // 2b. Truncated payload (only 12 bytes instead of 16) -> must fall back to (0, 0, W, H)
        let truncDNG = buildSyntheticDNGWithMaskSubArea(
            maskWidth: 200, maskHeight: 150,
            subAreaValues: [10, 20, 512, 384],
            truncatePayloadBytes: 12
        )
        let truncMask = DNGProfile.parse(truncDNG)?.masks.first(where: { $0.name == "sky" })
        expect(truncMask != nil && truncMask!.left == 0 && truncMask!.top == 0 &&
               truncMask!.fullWidth == 200 && truncMask!.fullHeight == 150,
               "Truncated MaskSubArea payload must fall back to full mask")

        // 2c. Geometric out-of-bounds (left + W = 320 + 200 = 520 > 512) -> must fall back
        let oobDNG = buildSyntheticDNGWithMaskSubArea(
            maskWidth: 200, maskHeight: 150,
            subAreaValues: [10, 320, 512, 384]
        )
        let oobMask = DNGProfile.parse(oobDNG)?.masks.first(where: { $0.name == "sky" })
        expect(oobMask != nil && oobMask!.left == 0 && oobMask!.top == 0 &&
               oobMask!.fullWidth == 200 && oobMask!.fullHeight == 150,
               "Out-of-bounds MaskSubArea must fall back to full mask")

        // 2d. Values > Int32.max (0x80000000 = 2_147_483_648) -> must fall back cleanly with zero trap
        let overInt32: UInt32 = UInt32(Int32.max) + 1
        let overInt32DNG = buildSyntheticDNGWithMaskSubArea(
            maskWidth: 200, maskHeight: 150,
            subAreaValues: [0, overInt32, overInt32 + 300, 384]
        )
        let overInt32Mask = DNGProfile.parse(overInt32DNG)?.masks.first(where: { $0.name == "sky" })
        expect(overInt32Mask != nil && overInt32Mask!.left == 0 && overInt32Mask!.top == 0 &&
               overInt32Mask!.fullWidth == 200 && overInt32Mask!.fullHeight == 150,
               "MaskSubArea exceeding Int32.max must fall back to full mask without trapping")

        // 2e. Direct IndigoRender.processMetal & processCPU safety on manually crafted unrepresentable Mask
        var badMaskProfile = profile
        badMaskProfile.orientation = 1
        badMaskProfile.masks = [
            DNGProfile.Mask(
                name: "sky",
                width: 4, height: 4,
                left: Int(Int32.max) + 10, top: 0,
                fullWidth: Int(UInt32.max), fullHeight: 384,
                values: [Float](repeating: 1.0, count: 16)
            )
        ]
        let tinyProbe = makeConstantHDRImage(width: 16, height: 16, r: 0.2, g: 0.3, b: 0.4)
        let metalSafe = IndigoRender.processMetal(tinyProbe, profile: badMaskProfile, applyRGBTables: true)
        let cpuSafe = IndigoRender.processCPU(tinyProbe, profile: badMaskProfile, applyRGBTables: true)
        expect(metalSafe != nil && cpuSafe != nil,
               "IndigoRender Metal/CPU must skip unrepresentable Mask without trapping")
        _ = try renderRGBAf(metalSafe!, colorSpace: linSRGB)
        _ = try renderRGBAf(cpuSafe!, colorSpace: linSRGB)
        print("PASS [2/7]: MaskSubArea [10,20,512,384] + P1-04 bad-type/truncated/OOB/>Int32.max parser & Metal/CPU guard OK")

        // ── Test 3: Mode B headroom (2.5, 2.5, 2.5) + Metal vs CPU parity (< 1e-3) + passthrough + CPU failure check ──
        let hdrConst = makeConstantHDRImage(width: 64, height: 48, r: 2.5, g: 2.5, b: 2.5)
        guard let metalConstImg = IndigoRender.processMetal(hdrConst, profile: profile, applyRGBTables: false),
              let cpuConstImg = IndigoRender.processCPU(hdrConst, profile: profile, applyRGBTables: false) else {
            fputs("FAIL: Mode B processMetal/processCPU returned nil\n", stderr)
            exit(1)
        }
        let mConst = try renderRGBAf(metalConstImg, colorSpace: linSRGB)
        let cConst = try renderRGBAf(cpuConstImg, colorSpace: linSRGB)
        expect(mConst.width == cConst.width && mConst.height == cConst.height, "Metal/CPU dimensions differ")
        expect(mConst.width == 48 && mConst.height == 64, "Orientation 6 expected 48x64, got \(mConst.width)x\(mConst.height)")
        var minConstVal: Float = .greatestFiniteMagnitude
        var maxConstVal: Float = 0
        var maxDiffConst: Float = 0
        for i in stride(from: 0, to: mConst.floats.count, by: 4) {
            for c in 0..<3 {
                let mv = mConst.floats[i + c], cv = cConst.floats[i + c]
                minConstVal = min(minConstVal, mv)
                maxConstVal = max(maxConstVal, mv)
                maxDiffConst = max(maxDiffConst, abs(mv - cv))
            }
        }
        expect(minConstVal > 1.0 && maxConstVal > 1.0,
               "Mode B must preserve >1.0 highlight headroom for (2.5,2.5,2.5); got range [\(minConstVal), \(maxConstVal)]")
        expect(maxDiffConst < 1e-3,
               "Mode B Metal vs CPU maxDiff=\(maxDiffConst) exceeds 1e-3 on constant HDR")

        let hdrGrad = makeGradientHDRImage(width: 64, height: 48)
        guard let metalGradImg = IndigoRender.processMetal(hdrGrad, profile: profile, applyRGBTables: false),
              let cpuGradImg = IndigoRender.processCPU(hdrGrad, profile: profile, applyRGBTables: false) else {
            fputs("FAIL: Mode B gradient processMetal/processCPU returned nil\n", stderr)
            exit(1)
        }
        let mGrad = try renderRGBAf(metalGradImg, colorSpace: linSRGB)
        let cGrad = try renderRGBAf(cpuGradImg, colorSpace: linSRGB)
        var maxDiffGrad: Float = 0
        for i in 0..<mGrad.floats.count {
            maxDiffGrad = max(maxDiffGrad, abs(mGrad.floats[i] - cGrad.floats[i]))
        }
        expect(maxDiffGrad < 1e-3, "Mode B Metal vs CPU maxDiff=\(maxDiffGrad) exceeds 1e-3 on HDR gradient")

        // Passthrough check: DNG without GainMap + applyRGBTables: false must not return nil and must orient
        var noGainProfile = profile
        noGainProfile.gainMap = nil
        guard let passImg = IndigoRender.process(hdrConst, profile: noGainProfile, applyRGBTables: false) else {
            fputs("FAIL: Passthrough returned nil when gainMap==nil && applyRGBTables==false\n", stderr)
            exit(1)
        }
        let passOut = try renderRGBAf(passImg, colorSpace: linSRGB)
        expect(passOut.width == 48 && passOut.height == 64, "Passthrough failed to apply orientation 6")
        expect(abs(passOut.floats[0] - 2.5) < 1e-4, "Passthrough altered pixel value: \(passOut.floats[0])")

        // CPU render hardening: zero-alpha blank render must NOT be silently masked by px[3] = 1
        let zeroAlphaImg = makeConstantHDRImage(width: 16, height: 16, r: 0, g: 0, b: 0, a: 0)
        expect(IndigoRender.processCPU(zeroAlphaImg, profile: profile, applyRGBTables: false) == nil,
               "processCPU must fail (return nil) when rendered input has invalid alpha=0 instead of masking with px[3]=1")

        print(String(format: "PASS [3/7]: Mode B headroom [%.3f, %.3f] > 1.0, Metal vs CPU maxDiff=%.6f (grad=%.6f), passthrough & CPU alpha-guard OK",
                     minConstVal, maxConstVal, maxDiffConst, maxDiffGrad))

        // ── Test 4: P1-01 Real Apple ProRAW (Iphone PRORAW IMG_1800.DNG) invariance across .linear & .adobeSDR ──
        let proRawSrcLinear = try SourceImage(url: proRawURL)
        let proRawSrcSDR = try SourceImage(url: proRawURL)
        expect(proRawSrcLinear.isRaw && !proRawSrcLinear.isIndigoDNG,
               "Apple ProRAW must have isRaw=true and isIndigoDNG=false")

        let proBufLin = try proRawSrcLinear.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .linear)
        let proBufSDRFresh = try proRawSrcSDR.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        // Also switch mode on the SAME SourceImage and verify cache is NOT invalidated and output stays identical
        let proBufSDRSame = try proRawSrcLinear.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)

        for (label, buf) in [("linear", proBufLin), ("adobeSDR-fresh", proBufSDRFresh), ("adobeSDR-same-source", proBufSDRSame)] {
            expect(buf.isFloat && !buf.is16 && buf.linearRaw != nil && buf.cameraRaw == nil,
                   "ProRAW (\(label)) must remain linear float with linearRaw metadata")
            expect(buf.engineInputRoute == .linearRaw,
                   "ProRAW (\(label)) must route to .linearRaw (RawEngine.transformLinear)")
        }
        expect(proBufLin.width == proBufSDRFresh.width && proBufLin.height == proBufSDRFresh.height,
               "ProRAW dimensions changed across indigoColorMode")
        expect(proBufLin.linearRaw!.exposureBiasEv == proBufSDRFresh.linearRaw!.exposureBiasEv &&
               proBufLin.linearRaw!.decoderRecoveryEv == proBufSDRFresh.linearRaw!.decoderRecoveryEv &&
               proBufLin.linearRaw!.temperatureKelvin == proBufSDRFresh.linearRaw!.temperatureKelvin &&
               proBufLin.linearRaw!.sourceId == proBufSDRFresh.linearRaw!.sourceId,
               "ProRAW LinearRawMeta changed across indigoColorMode")
        expect(proBufLin.data.count == proBufSDRFresh.data.count, "ProRAW byte count changed across indigoColorMode")
        let proMaxDiff: Float = proBufLin.data.withUnsafeBytes { a in
            proBufSDRFresh.data.withUnsafeBytes { b in
                let fa = a.bindMemory(to: Float.self)
                let fb = b.bindMemory(to: Float.self)
                var m: Float = 0
                for i in 0..<fa.count { m = max(m, abs(fa[i] - fb[i])) }
                return m
            }
        }
        expect(proMaxDiff < 1e-6, "ProRAW pixel data changed across indigoColorMode (maxDiff=\(proMaxDiff))")
        print(String(format: "PASS [4/7]: P1-01 Apple ProRAW invariance verified (%dx%d, isIndigoDNG=false, route=linearRaw, ev=%.2f, maxDiff=%.6f)",
                     proBufLin.width, proBufLin.height, proBufLin.linearRaw!.exposureBiasEv, proMaxDiff))

        // ── Test 5: Production SourceImage Mode A vs Mode B routing & sky-mask modulation on real Indigo DNG ──
        let indigoSrc = try SourceImage(url: indigoURL)
        expect(indigoSrc.isRaw && indigoSrc.isIndigoDNG, "Project Indigo DNG must have isRaw=true and isIndigoDNG=true")

        let prodModeB = try indigoSrc.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .linear)
        expect(prodModeB.isFloat && !prodModeB.is16 && prodModeB.linearRaw != nil && prodModeB.cameraRaw == nil,
               "Production Mode B must produce Float32 linearRaw PixelBuffer")
        expect(prodModeB.engineInputRoute == .linearRaw,
               "Production Mode B must route to .linearRaw")
        expect(abs(prodModeB.linearRaw!.exposureBiasEv - 0.84) < 1e-5 && prodModeB.linearRaw!.decoderRecoveryEv == 0,
               "Production Mode B exposure metadata mismatch: ev=\(prodModeB.linearRaw!.exposureBiasEv), rec=\(prodModeB.linearRaw!.decoderRecoveryEv)")
        let meanB = meanLumaFloat(prodModeB)
        let rawOrigDispB = 11.0 * meanB / (1.0 + 10.0 * meanB)
        expect(meanB > 0.06 && meanB < 0.14 && rawOrigDispB > 0.42 && rawOrigDispB < 0.64,
               "Mode B linear ProPhoto mean should align to CXO camera-linear midtone (~0.09 -> RawOriginalTone ~0.52), got mean=\(meanB) disp=\(rawOrigDispB)")

        let prodModeA = try indigoSrc.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        expect(prodModeA.is16 && !prodModeA.isFloat && prodModeA.cameraRaw == nil && prodModeA.linearRaw == nil,
               "Production Mode A must produce 16-bit sRGB PixelBuffer with linearRaw == nil")
        expect(prodModeA.engineInputRoute == .displayRGB,
               "Production Mode A must route to .displayRGB (prepareJob), bypassing RawEngine.transformLinear")
        expect(prodModeA.cgImage() != nil, "Production Mode A must produce a valid 16-bit CGImage")
        let meanA = meanLumaSRGB16(prodModeA)
        expect(meanA > 0.45 && meanA < 0.68, "Mode A sRGB16 mean out of expected non-overexposed display range: \(meanA)")

        // Verify real Indigo RGBTables + parsed partial-crop MaskSubArea sky mask modulation
        var profileWithActiveSky = profile
        profileWithActiveSky.orientation = 1
        profileWithActiveSky.masks = [synthMask]
        var profileNoSkyMask = profile
        profileNoSkyMask.orientation = 1
        profileNoSkyMask.masks = []
        let probeColorImg = makeConstantHDRImage(width: 256, height: 192, r: 0.18, g: 0.28, b: 0.55)
        guard let modeAWithSky = IndigoRender.process(probeColorImg, profile: profileWithActiveSky, applyRGBTables: true),
              let modeANoSky = IndigoRender.process(probeColorImg, profile: profileNoSkyMask, applyRGBTables: true) else {
            fputs("FAIL: Mode A sky-mask verification returned nil\n", stderr)
            exit(1)
        }
        let withSkyF = try renderRGBAf(modeAWithSky, colorSpace: linSRGB)
        let noSkyF = try renderRGBAf(modeANoSky, colorSpace: linSRGB)
        func pixelDiff(_ x: Int, _ y: Int) -> Float {
            let idx = (y * withSkyF.width + x) * 4
            return max(abs(withSkyF.floats[idx] - noSkyF.floats[idx]),
                       max(abs(withSkyF.floats[idx + 1] - noSkyF.floats[idx + 1]),
                           abs(withSkyF.floats[idx + 2] - noSkyF.floats[idx + 2])))
        }
        let insideSkyDiff = pixelDiff(60, 40)
        let outsideSkyDiff = pixelDiff(220, 160)
        expect(insideSkyDiff > 0.01, "Expected sky mask to modulate inside MaskSubArea, insideSkyDiff=\(insideSkyDiff)")
        expect(outsideSkyDiff < 1e-4, "Expected outside MaskSubArea unchanged, outsideSkyDiff=\(outsideSkyDiff)")

        print(String(format: "PASS [5/7]: Production Mode A/B routing OK (B: linearRaw mean=%.3f; A: displayRGB sRGB16 mean=%.3f, skyIn=%.4f, skyOut=%.6f)",
                     meanB, meanA, insideSkyDiff, outsideSkyDiff))

        // ── Test 6: Production SourceImage + SourceImageBufferPool B -> A -> B cache isolation ──
        SourceImageBufferPool.shared.reclaimAllForMemoryWarning()
        let baseSampleBytes = SourceImageBufferPool.shared.stats().linearSampleBytes
        let poolSrc = try SourceImage(url: indigoURL)
        _ = try poolSrc.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .linear)
        let b2000 = try poolSrc.makeBuffer(maxEdge: 2000, runtime: runtime, pipeline: .original, indigoMode: .linear)
        let b180 = try poolSrc.makeBuffer(maxEdge: 180, runtime: runtime, pipeline: .original, indigoMode: .linear)
        let sB = SourceImageBufferPool.shared.stats()
        expect(b2000.isFloat && b2000.linearRaw != nil && b180.isFloat && b180.linearRaw != nil,
               "Pool Mode B buffers must be float linearRaw")
        let poolSampleBytes = sB.linearSampleBytes - baseSampleBytes
        expect(sB.linearLargeBytes == b2000.data.count && sB.smallBufferBytes > 0 && poolSampleBytes > 0,
               "Pool stats after Mode B mismatch: \(sB), baseSampleBytes=\(baseSampleBytes)")

        // Switch B -> A: first 360px fetch MUST purge poolSrc's Mode B 2000px large buffer & linearSample
        // while leaving other alive sources' (e.g. ProRAW) linearSamples untouched!
        let a360 = try poolSrc.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        let sA1 = SourceImageBufferPool.shared.stats()
        expect(a360.is16 && !a360.isFloat && a360.linearRaw == nil && a360.engineInputRoute == .displayRGB,
               "Pool B->A switch returned wrong Mode A buffer")
        expect(sA1.linearLargeBytes == 0 && sA1.linearSampleBytes == baseSampleBytes && sA1.smallBufferBytes == a360.data.count,
               "Pool B->A failed to purge old Mode B large/sample caches: \(sA1), expectedSample=\(baseSampleBytes)")

        let a2000 = try poolSrc.makeBuffer(maxEdge: 2000, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        let a180 = try poolSrc.makeBuffer(maxEdge: 180, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        let sA2 = SourceImageBufferPool.shared.stats()
        expect(a2000.is16 && !a2000.isFloat && a180.is16 && !a180.isFloat && a180.linearRaw == nil,
               "Pool Mode A 2000/180 buffers must be sRGB16")
        expect(sA2.linearLargeBytes == a2000.data.count && sA2.linearSampleBytes == baseSampleBytes,
               "Pool stats after Mode A 2000/180 mismatch: \(sA2)")

        // Switch A -> B: first 360px fetch MUST purge Mode A's 2000px large buffer and repopulate linearSample
        let b360Again = try poolSrc.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .linear)
        let sB2 = SourceImageBufferPool.shared.stats()
        expect(b360Again.isFloat && b360Again.linearRaw != nil && b360Again.engineInputRoute == .linearRaw,
               "Pool A->B switch returned wrong Mode B buffer")
        expect(sB2.linearLargeBytes == 0 && sB2.smallBufferBytes == b360Again.data.count && sB2.linearSampleBytes == baseSampleBytes + poolSampleBytes,
               "Pool A->B failed to purge Mode A cache or rebuild linearSample: \(sB2)")

        print("PASS [6/7]: Production SourceImage + SourceImageBufferPool B->A->B cache isolation OK (B_large=\(sB.linearLargeBytes), A_purge_large=\(sA1.linearLargeBytes), A_large=\(sA2.linearLargeBytes), B2_purge_large=\(sB2.linearLargeBytes), sampleDelta=\(poolSampleBytes))")

        // ── Test 7: Production SourceImage decoder version fallback (unit + real injected nil & throw) ──
        let ordered = SourceImage.orderedDecoderVersions(
            supported: [
                CIRAWDecoderVersion(rawValue: "6.dng"),
                CIRAWDecoderVersion(rawValue: "7"),
                CIRAWDecoderVersion(rawValue: "7.dng"),
                CIRAWDecoderVersion(rawValue: "8"),
                CIRAWDecoderVersion(rawValue: "8.dng"),
                CIRAWDecoderVersion(rawValue: "9.dng")
            ],
            defaultVersion: CIRAWDecoderVersion(rawValue: "8")
        ).map(\.rawValue)
        expect(ordered == ["9.dng", "8.dng", "8", "7.dng", "7", "6.dng"],
               "Unexpected descending order: \(ordered)")

        let orderedWithExtraDefault = SourceImage.orderedDecoderVersions(
            supported: [CIRAWDecoderVersion(rawValue: "7.dng"), CIRAWDecoderVersion(rawValue: "9.dng"), CIRAWDecoderVersion(rawValue: "9.dng")],
            defaultVersion: CIRAWDecoderVersion(rawValue: "6")
        ).map(\.rawValue)
        expect(orderedWithExtraDefault == ["9.dng", "7.dng", "6"],
               "Unexpected fallback dedupe order: \(orderedWithExtraDefault)")

        // Real SourceImage.makeBuffer fallback: inject nil on 9.dng, thrown error on 8.dng -> must succeed on 8 for both B and A!
        var attemptsB: [String] = []
        var attemptsA: [String] = []
        defer { SourceImage.testDecoderAttemptHook = nil }

        let fallbackSrcB = try SourceImage(url: indigoURL)
        SourceImage.testDecoderAttemptHook = { ver in
            attemptsB.append(ver.rawValue)
            if ver.rawValue == "9.dng" { return false }
            if ver.rawValue == "8.dng" { throw AppError.message("simulated 8.dng render failure") }
            return true
        }
        let fbBufB = try fallbackSrcB.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .linear)
        expect(fbBufB.isFloat && fbBufB.linearRaw != nil, "Production fallback Mode B failed")
        expect(attemptsB == ["9.dng", "8.dng", "8"], "Unexpected Mode B fallback sequence: \(attemptsB)")

        let fallbackSrcA = try SourceImage(url: indigoURL)
        SourceImage.testDecoderAttemptHook = { ver in
            attemptsA.append(ver.rawValue)
            if ver.rawValue == "9.dng" { return false }
            if ver.rawValue == "8.dng" { throw AppError.message("simulated 8.dng render failure") }
            return true
        }
        let fbBufA = try fallbackSrcA.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original, indigoMode: .adobeSDR)
        expect(fbBufA.is16 && !fbBufA.isFloat && fbBufA.linearRaw == nil, "Production fallback Mode A failed")
        expect(attemptsA == ["9.dng", "8.dng", "8"], "Unexpected Mode A fallback sequence: \(attemptsA)")

        SourceImage.testDecoderAttemptHook = nil
        // Verify camera calibration candidate normalization for LibRaw Hasselblad suffixes & Sony A7R V
        let hassyWithExif = SourceImage.cameraCalibrationCandidates(
            librawModel: "X2D II 100C-100c", librawMake: "Hasselblad",
            exifModel: "X2D II 100C", exifMake: "Hasselblad"
        )
        expect(hassyWithExif.contains(where: { $0.model == "X2D II 100C" && $0.make == "Hasselblad" }),
               "Expected X2D II 100C calibration candidate with EXIF: \(hassyWithExif)")
        let hassyNoExif = SourceImage.cameraCalibrationCandidates(
            librawModel: "X2D II 100C-100c", librawMake: "Hasselblad",
            exifModel: nil, exifMake: nil
        )
        expect(hassyNoExif.contains(where: { $0.model == "X2D II 100C" && $0.make == "Hasselblad" }),
               "Expected X2D II 100C calibration candidate via suffix strip without EXIF: \(hassyNoExif)")
        let sonyCand = SourceImage.cameraCalibrationCandidates(
            librawModel: "ILCE-7RM5", librawMake: "Sony",
            exifModel: "ILCE-7RM5", exifMake: "SONY"
        )
        expect(sonyCand.first?.model == "ILCE-7RM5", "Expected ILCE-7RM5 first candidate: \(sonyCand)")
        print("PASS [7/7]: Production SourceImage decoder fallback verified (Mode B: \(attemptsB.joined(separator: " -> ")), Mode A: \(attemptsA.joined(separator: " -> "))) + Hasselblad/Sony calibration candidate resolution OK")
        print("ALL INDIGO REGRESSION TESTS PASSED")
    }
}
