import Foundation
import CoreImage
import ImageIO
import Metal

/// Indigo DNG 渲染：系统解码出线性画面 → 按 Adobe DNG 1.7 规范套增益图和 RGB 表 → 回到线性 sRGB
/// 顺序：BaselineExposure → 增益图（线性 ProPhoto）→ RGBTables（ProPhoto 2.2）
enum IndigoRender {
    // 线性 sRGB(D65) ↔ 线性 ProPhoto(D50)，含 Bradford 白点转换
    private static let srgbToPP: [Float] = [0.529317, 0.330092, 0.140588,
                                           0.098368, 0.873465, 0.028169,
                                           0.016879, 0.117663, 0.865457]
    private static let ppToSRGB: [Float] = [2.034369, -0.727635, -0.306734,
                                           -0.228827, 1.231753, -0.002927,
                                           -0.008565, -0.153273, 1.161838]

    private static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let cpuContext = CIContext(options: [
        .workingColorSpace: linearSRGB,
        .workingFormat: CIFormat.RGBAf.rawValue,
        .cacheIntermediates: false
    ])
    /// Optional library override for standalone macOS regression tests that compile `IndigoRender.metal` at runtime.
    nonisolated(unsafe) static var customMetalLibrary: MTLLibrary? = nil

    static func clearCaches() {
        cpuContext.clearCaches()
    }

    private static func applyOrientation(_ image: CIImage, profile: DNGProfile) -> CIImage {
        var img = image
        if let o = CGImagePropertyOrientation(rawValue: UInt32(profile.orientation)), o != .up {
            img = img.oriented(o)
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        return img
    }

    private static func filteredTables(for profile: DNGProfile, applyRGBTables: Bool) -> [DNGProfile.RGBTable] {
        guard applyRGBTables else { return [] }
        return profile.tables.filter { table in
            (0...4).contains(table.primaries) && (0...4).contains(table.gamma)
                && (table.name.isEmpty || profile.masks.contains { $0.name == table.name })
        }
    }

    // MARK: 逐像素处理（优先 Metal Compute Shader，不可用时回退 CPU）

    static func process(_ input: CIImage, profile: DNGProfile, applyRGBTables: Bool = false) -> CIImage? {
        let bounds = input.extent.integral
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let validTables = filteredTables(for: profile, applyRGBTables: applyRGBTables)
        if profile.gainMap == nil && validTables.isEmpty {
            return applyOrientation(input, profile: profile)
        }
        if let metalOut = processMetal(input, profile: profile, applyRGBTables: applyRGBTables) {
            return metalOut
        }
        return processCPU(input, profile: profile, applyRGBTables: applyRGBTables)
    }

    private struct IndigoUniforms {
        var fullW: UInt32
        var fullH: UInt32
        var outMinX: Int32
        var outMaxY: Int32
        var inMinX: Int32
        var inMaxY: Int32
        var startX: Float
        var startY: Float
        var stepX: Float
        var stepY: Float
        var hasGainMap: UInt32
        var gmPointsV: UInt32
        var gmPointsH: UInt32
        var gmPointsN: UInt32
        var gmOriginV: Float
        var gmOriginH: Float
        var gmSpacingV: Float
        var gmSpacingH: Float
        var gmGamma: Float
        var gmW0: Float
        var gmW1: Float
        var gmW2: Float
        var gmW3: Float
        var gmW4: Float
        var curveCount: UInt32
        var tableCount: UInt32
        var sequential: UInt32
    }

    private struct IndigoTableMeta {
        var divisions: UInt32
        var gammaType: UInt32
        var primaries: UInt32
        var extendsGamut: UInt32
        var hasMask: UInt32
        var dataOffset: UInt32
        var maskOffset: UInt32
        var maskWidth: UInt32
        var maskHeight: UInt32
        var maskLeft: Int32
        var maskTop: Int32
        var maskFullWidth: UInt32
        var maskFullHeight: UInt32
    }

    private final class IndigoKernel: CIImageProcessorKernel {
        private static let defaultPipeline: MTLComputePipelineState? = {
            guard let dev = MTLCreateSystemDefaultDevice(),
                  let lib = dev.makeDefaultLibrary(),
                  let fn = lib.makeFunction(name: "indigoProcess") else { return nil }
            return try? dev.makeComputePipelineState(function: fn)
        }()

        private static let lock = NSLock()
        nonisolated(unsafe) private static var cachedCustomLibID: ObjectIdentifier?
        nonisolated(unsafe) private static var cachedCustomPipeline: MTLComputePipelineState?

        static var pipeline: MTLComputePipelineState? {
            if let customLib = IndigoRender.customMetalLibrary {
                let id = ObjectIdentifier(customLib)
                lock.lock()
                defer { lock.unlock() }
                if cachedCustomLibID == id { return cachedCustomPipeline }
                cachedCustomLibID = id
                if let fn = customLib.makeFunction(name: "indigoProcess") {
                    cachedCustomPipeline = try? customLib.device.makeComputePipelineState(function: fn)
                } else {
                    cachedCustomPipeline = nil
                }
                return cachedCustomPipeline
            }
            return defaultPipeline
        }

        override class var outputFormat: CIFormat { .RGBAf }
        override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
        override class var synchronizeInputs: Bool { false }

        override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
            outputRect
        }

        override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
            guard let pipe = pipeline,
                  let input = inputs?.first,
                  let inTex = input.metalTexture,
                  let outTex = output.metalTexture,
                  let cmdBuf = output.metalCommandBuffer,
                  let args = arguments,
                  var uniforms = args["uniforms"] as? IndigoUniforms,
                  let gainsBuf = args["gains"] as? MTLBuffer,
                  let curveBuf = args["curve"] as? MTLBuffer,
                  let tablesBuf = args["tables"] as? MTLBuffer,
                  let tableDataBuf = args["tableData"] as? MTLBuffer,
                  let maskDataBuf = args["maskData"] as? MTLBuffer,
                  let enc = cmdBuf.makeComputeCommandEncoder() else { throw AppError.message("Indigo Metal 初始化失败") }

            uniforms.outMinX = Int32(output.region.minX.rounded())
            uniforms.outMaxY = Int32(output.region.maxY.rounded())
            uniforms.inMinX = Int32(input.region.minX.rounded())
            uniforms.inMaxY = Int32(input.region.maxY.rounded())

            enc.setComputePipelineState(pipe)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(outTex, index: 1)
            enc.setBytes(&uniforms, length: MemoryLayout<IndigoUniforms>.stride, index: 0)
            enc.setBuffer(gainsBuf, offset: 0, index: 1)
            enc.setBuffer(curveBuf, offset: 0, index: 2)
            enc.setBuffer(tablesBuf, offset: 0, index: 3)
            enc.setBuffer(tableDataBuf, offset: 0, index: 4)
            enc.setBuffer(maskDataBuf, offset: 0, index: 5)

            let w = pipe.threadExecutionWidth
            let h = pipe.maxTotalThreadsPerThreadgroup / w
            let tgSize = MTLSize(width: w, height: h, depth: 1)
            let grid = MTLSize(width: outTex.width, height: outTex.height, depth: 1)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tgSize)
            enc.endEncoding()
        }
    }

    static func processMetal(_ input: CIImage, profile: DNGProfile, applyRGBTables: Bool = false) -> CIImage? {
        let bounds = input.extent.integral
        let W = Int(bounds.width), H = Int(bounds.height)
        guard W > 0, H > 0 else { return nil }

        let gm = profile.gainMap
        let validTables = filteredTables(for: profile, applyRGBTables: applyRGBTables)
        if gm == nil && validTables.isEmpty {
            return applyOrientation(input, profile: profile)
        }
        guard IndigoKernel.pipeline != nil, let dev = MTLCreateSystemDefaultDevice() else { return nil }

        let curve: [Float] = [] // CXO applies the display tone curve.
        let crop = profile.cropInActiveArea
        let stepX = Double(crop.width) / Double(W), stepY = Double(crop.height) / Double(H)
        let startX = Double(crop.minX) + 0.5 * stepX, startY = Double(crop.minY) + 0.5 * stepY

        var metas: [IndigoTableMeta] = []
        var flatTableData: [Float] = []
        var flatMaskData: [Float] = []
        for t in validTables {
            let mask = profile.masks.first { $0.name == t.name }
            let maskDims: (width: UInt32, height: UInt32, left: Int32, top: Int32, fullWidth: UInt32, fullHeight: UInt32)?
            if let mask {
                guard let mW = UInt32(exactly: mask.width),
                      let mH = UInt32(exactly: mask.height),
                      let mLeft = Int32(exactly: mask.left),
                      let mTop = Int32(exactly: mask.top),
                      let mFullW = UInt32(exactly: mask.fullWidth),
                      let mFullH = UInt32(exactly: mask.fullHeight),
                      mW > 0, mH > 0, mFullW >= mW, mFullH >= mH,
                      mLeft >= 0, mTop >= 0,
                      UInt32(mLeft) <= mFullW - mW, UInt32(mTop) <= mFullH - mH else {
                    continue
                }
                maskDims = (mW, mH, mLeft, mTop, mFullW, mFullH)
            } else {
                maskDims = nil
            }
            guard let divisions = UInt32(exactly: t.divisions),
                  let gammaType = UInt32(exactly: t.gamma),
                  let primaries = UInt32(exactly: t.primaries),
                  let dataOff = UInt32(exactly: flatTableData.count),
                  let maskOff = UInt32(exactly: flatMaskData.count) else {
                continue
            }
            flatTableData.append(contentsOf: t.data)
            if let mask { flatMaskData.append(contentsOf: mask.values) }
            metas.append(IndigoTableMeta(
                divisions: divisions,
                gammaType: gammaType,
                primaries: primaries,
                extendsGamut: t.extendsGamut ? 1 : 0,
                hasMask: maskDims != nil ? 1 : 0,
                dataOffset: dataOff,
                maskOffset: maskOff,
                maskWidth: maskDims?.width ?? 0,
                maskHeight: maskDims?.height ?? 0,
                maskLeft: maskDims?.left ?? 0,
                maskTop: maskDims?.top ?? 0,
                maskFullWidth: maskDims?.fullWidth ?? 1,
                maskFullHeight: maskDims?.fullHeight ?? 1
            ))
        }
        if gm == nil && metas.isEmpty {
            return applyOrientation(input, profile: profile)
        }

        func makeBuffer<T>(_ array: [T]) -> MTLBuffer? {
            if array.isEmpty {
                var dummy: UInt32 = 0
                return dev.makeBuffer(bytes: &dummy, length: MemoryLayout<UInt32>.stride, options: .storageModeShared)
            }
            return array.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                return dev.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
            }
        }

        guard let gainsBuf = makeBuffer(gm?.gains ?? []),
              let curveBuf = makeBuffer(curve),
              let tablesBuf = makeBuffer(metas),
              let tableDataBuf = makeBuffer(flatTableData),
              let maskDataBuf = makeBuffer(flatMaskData) else { return nil }

        let gw = gm?.weights ?? [0, 0, 0, 0, 0]
        let uniforms = IndigoUniforms(
            fullW: UInt32(W), fullH: UInt32(H), outMinX: 0, outMaxY: Int32(H), inMinX: 0, inMaxY: Int32(H),
            startX: Float(startX), startY: Float(startY), stepX: Float(stepX), stepY: Float(stepY),
            hasGainMap: gm != nil ? 1 : 0,
            gmPointsV: UInt32(gm?.pointsV ?? 1), gmPointsH: UInt32(gm?.pointsH ?? 1), gmPointsN: UInt32(gm?.pointsN ?? 1),
            gmOriginV: Float(gm?.originV ?? 0), gmOriginH: Float(gm?.originH ?? 0),
            gmSpacingV: Float(gm?.spacingV ?? 1), gmSpacingH: Float(gm?.spacingH ?? 1),
            gmGamma: gm?.gamma ?? 1,
            gmW0: gw[0], gmW1: gw[1], gmW2: gw[2], gmW3: gw[3], gmW4: gw[4],
            curveCount: UInt32(curve.count),
            tableCount: UInt32(metas.count),
            sequential: profile.compositeSequential ? 1 : 0
        )

        let args: [String: Any] = [
            "uniforms": uniforms,
            "gains": gainsBuf,
            "curve": curveBuf,
            "tables": tablesBuf,
            "tableData": tableDataBuf,
            "maskData": maskDataBuf
        ]
        guard let img = try? IndigoKernel.apply(withExtent: bounds, inputs: [input], arguments: args) else { return nil }
        return applyOrientation(img, profile: profile)
    }

    static func processCPU(_ input: CIImage, profile: DNGProfile, applyRGBTables: Bool = false) -> CIImage? {
        let bounds = input.extent.integral
        let W = Int(bounds.width), H = Int(bounds.height)
        guard W > 0, H > 0 else { return nil }
        let gm = profile.gainMap
        let tables: [TableTransform] = applyRGBTables ? profile.tables.compactMap { table -> TableTransform? in
            guard (0...4).contains(table.primaries), (0...4).contains(table.gamma) else { return nil }
            let mask = profile.masks.first { $0.name == table.name }
            if let mask {
                guard let mW = UInt32(exactly: mask.width),
                      let mH = UInt32(exactly: mask.height),
                      let mLeft = Int32(exactly: mask.left),
                      let mTop = Int32(exactly: mask.top),
                      let mFullW = UInt32(exactly: mask.fullWidth),
                      let mFullH = UInt32(exactly: mask.fullHeight),
                      mW > 0, mH > 0, mFullW >= mW, mFullH >= mH,
                      mLeft >= 0, mTop >= 0,
                      UInt32(mLeft) <= mFullW - mW, UInt32(mTop) <= mFullH - mH else {
                    return nil
                }
            } else {
                guard table.name.isEmpty else { return nil }
            }
            return TableTransform(table: table, mask: mask)
        } : []
        if gm == nil && tables.isEmpty {
            return applyOrientation(input, profile: profile)
        }
        let rowBytes = W * 16
        guard var pixels = PixelBuffer.fileBackedBitmap(count: rowBytes * H) else { return nil }
        let gmGamma = gm.map { PowLUT(gamma: $0.gamma) }
        let crop = profile.cropInActiveArea
        let stepX = Double(crop.width) / Double(W), stepY = Double(crop.height) / Double(H)
        let startX = Double(crop.minX) + 0.5 * stepX, startY = Double(crop.minY) + 0.5 * stepY
        let masked = tables.filter { !$0.table.name.isEmpty }
        let background = tables.first { $0.table.name.isEmpty }
        let sequential = profile.compositeSequential
        let a = srgbToPP, b = ppToSRGB

        let renderedOK: Bool = pixels.withUnsafeMutableBytes { bytes in
            guard let basePtr = bytes.baseAddress else { return false }
            let destination = CIRenderDestination(
                bitmapData: basePtr,
                width: W,
                height: H,
                bytesPerRow: rowBytes,
                format: .RGBAf
            )
            destination.colorSpace = linearSRGB
            do {
                let task = try Self.cpuContext.startTask(toRender: input, from: bounds, to: destination, at: .zero)
                _ = try task.waitUntilCompleted()
            } catch {
                return false
            }
            let base = bytes.bindMemory(to: Float.self).baseAddress!
            let centerAlpha = base[((H / 2) * W + (W / 2)) * 4 + 3]
            guard centerAlpha.isFinite && centerAlpha > 0 else { return false }
            DispatchQueue.concurrentPerform(iterations: H) { y in
                let row = base + y * W * 4
                // Core Image 位图按从上到下的顺序存行，和 DNG 增益图一致。
                let vPos = startY + Double(y) * stepY
                for x in 0..<W {
                    let px = row + x * 4
                    let r0 = px[0], g0 = px[1], b0 = px[2]
                    var rgb = SIMD3(a[0] * r0 + a[1] * g0 + a[2] * b0,
                                    a[3] * r0 + a[4] * g0 + a[5] * b0,
                                    a[6] * r0 + a[7] * g0 + a[8] * b0)
                    let hPos = startX + Double(x) * stepX

                    // 增益图（局部影调）
                    if let gm, let gl = gmGamma {
                        rgb *= gainAt(gm, gl, v: vPos, h: hPos, r: rgb.x, g: rgb.y, b: rgb.z)
                    }

                    // 每张表按自己的 gamma 查表，再在线性 ProPhoto 中混合。
                    if sequential {
                        let backgroundWeight = max(0, 1 - masked.reduce(Float.zero) { $0 + $1.weight(v: vPos, h: hPos) })
                        for table in tables {
                            let weight = table.table.name.isEmpty ? backgroundWeight : table.weight(v: vPos, h: hPos)
                            if weight > 0 { rgb += weight * (table.apply(rgb) - rgb) }
                        }
                    } else if !tables.isEmpty {
                        var sum = SIMD3<Float>.zero
                        var wSum: Float = 0
                        for table in masked {
                            let weight = table.weight(v: vPos, h: hPos)
                            if weight > 0 {
                                sum += weight * table.apply(rgb)
                                wSum += weight
                            }
                        }
                        let backgroundWeight = max(0, 1 - wSum)
                        if backgroundWeight > 0 {
                            sum += backgroundWeight * (background?.apply(rgb) ?? rgb)
                        }
                        rgb = sum / max(1, wSum)
                    }

                    px[0] = b[0] * rgb.x + b[1] * rgb.y + b[2] * rgb.z
                    px[1] = b[3] * rgb.x + b[4] * rgb.y + b[5] * rgb.z
                    px[2] = b[6] * rgb.x + b[7] * rgb.y + b[8] * rgb.z
                    px[3] = 1
                }
            }
            return true
        }
        guard renderedOK else { return nil }

        let img = CIImage(bitmapData: pixels, bytesPerRow: rowBytes, size: CGSize(width: W, height: H), format: .RGBAf, colorSpace: linearSRGB)
        return applyOrientation(img, profile: profile)
    }

    // MARK: 工具

    @inline(__always)
    private static func mul3x3(_ m: [Float], _ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z,
              m[3] * v.x + m[4] * v.y + m[5] * v.z,
              m[6] * v.x + m[7] * v.y + m[8] * v.z)
    }

    private static let ppToAdobeRGB: [Float] = [1.398283, -0.398283, 0, 0, 1, 0, 0, -0.042938, 1.042938]
    private static let adobeRGBToPP: [Float] = [0.715163, 0.284837, 0, 0, 1, 0, 0, 0.041170, 0.958830]
    private static let ppToP3: [Float] = [1.660491, -0.587641, -0.072850, -0.124550, 1.132900, -0.008349, -0.018151, -0.100579, 1.118730]
    private static let p3ToPP: [Float] = [0.627404, 0.329283, 0.043313, 0.069097, 0.919540, 0.011362, 0.016391, 0.088013, 0.895595]
    private static let ppToRec2020: [Float] = [1.345787, -0.255580, -0.090207, -0.028259, 1.028259, 0, 0, -0.025792, 1.025792]
    private static let rec2020ToPP: [Float] = [0.746915, 0.187347, 0.065738, 0.020534, 0.979466, 0, 0.000516, 0.024631, 0.974853]

    @inline(__always)
    private static func proPhotoToPrimaries(_ pp: SIMD3<Float>, _ primaries: Int) -> SIMD3<Float> {
        switch primaries {
        case 0: return mul3x3(ppToSRGB, pp)
        case 1: return mul3x3(ppToAdobeRGB, pp)
        case 2: return mul3x3(ppToP3, pp)
        case 3: return mul3x3(ppToRec2020, pp)
        default: return pp
        }
    }

    @inline(__always)
    private static func primariesToProPhoto(_ c: SIMD3<Float>, _ primaries: Int) -> SIMD3<Float> {
        switch primaries {
        case 0: return mul3x3(srgbToPP, c)
        case 1: return mul3x3(adobeRGBToPP, c)
        case 2: return mul3x3(p3ToPP, c)
        case 3: return mul3x3(rec2020ToPP, c)
        default: return c
        }
    }

    private static let tableGammas: [Int: (PowLUT, PowLUT)] = [
        0: (PowLUT(gamma: 1), PowLUT(gamma: 1)),
        2: (PowLUT(gamma: 1 / 1.8), PowLUT(gamma: 1.8)),
        3: (PowLUT(gamma: 1 / 2.2), PowLUT(gamma: 2.2))
    ]

    @inline(__always)
    private static func encodeGamma(_ x: Float, _ gammaType: Int) -> Float {
        let c = min(max(x, 0), 1)
        switch gammaType {
        case 1: return c <= 0.0031308 ? (12.92 * c) : (1.055 * powf(c, 1 / 2.4) - 0.055)
        case 2, 3: return tableGammas[gammaType]!.0.map(c)
        case 4:
            let alpha: Float = 1.0992968, beta: Float = 0.018053969
            return c < beta ? (4.5 * c) : (alpha * powf(c, 0.45) - (alpha - 1))
        default: return c
        }
    }

    @inline(__always)
    private static func decodeGamma(_ x: Float, _ gammaType: Int) -> Float {
        let c = min(max(x, 0), 1)
        switch gammaType {
        case 1: return c <= 0.04045 ? (c / 12.92) : powf((c + 0.055) / 1.055, 2.4)
        case 2, 3: return tableGammas[gammaType]!.1.map(c)
        case 4:
            let alpha: Float = 1.0992968, beta: Float = 0.018053969
            return c < (4.5 * beta) ? (c / 4.5) : powf((c + (alpha - 1)) / alpha, 1 / 0.45)
        default: return c
        }
    }

    private struct TableTransform {
        let table: DNGProfile.RGBTable
        let mask: DNGProfile.Mask?

        @inline(__always)
        func apply(_ ppRgb: SIMD3<Float>) -> SIMD3<Float> {
            let inSpace = proPhotoToPrimaries(ppRgb, table.primaries)
            let clamped = SIMD3(min(max(inSpace.x, 0), 1), min(max(inSpace.y, 0), 1), min(max(inSpace.z, 0), 1))
            let (r, g, b) = lookup(table,
                                   encodeGamma(clamped.x, table.gamma),
                                   encodeGamma(clamped.y, table.gamma),
                                   encodeGamma(clamped.z, table.gamma))
            let color = SIMD3(decodeGamma(r, table.gamma),
                              decodeGamma(g, table.gamma),
                              decodeGamma(b, table.gamma))
            return primariesToProPhoto(color + (inSpace - clamped), table.primaries)
        }

        @inline(__always)
        func weight(v: Double, h: Double) -> Float {
            guard let mask else { return 0 }
            let x = h * Double(mask.fullWidth) - Double(mask.left) - 0.5
            let y = v * Double(mask.fullHeight) - Double(mask.top) - 0.5
            let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
            let dx = Float(x - Double(x0)), dy = Float(y - Double(y0))
            @inline(__always) func value(_ col: Int, _ row: Int) -> Float {
                guard col >= 0, row >= 0, col < mask.width, row < mask.height else { return 0 }
                return mask.values[row * mask.width + col]
            }
            let top = value(x0, y0) * (1 - dx) + value(x0 + 1, y0) * dx
            let bottom = value(x0, y0 + 1) * (1 - dx) + value(x0 + 1, y0 + 1) * dx
            return top * (1 - dy) + bottom * dy
        }
    }

    @inline(__always)
    private static func gainAt(_ m: DNGProfile.GainMap, _ gl: PowLUT, v: Double, h: Double, r: Float, g: Float, b: Float) -> Float {
        let w = m.weights
        var t = w[0] * r + w[1] * g + w[2] * b + w[3] * min(r, g, b) + w[4] * max(r, g, b)
        t = min(max(t, 0), 1)
        let fi = m.pointsN > 1 ? gl.map(t) * Float(m.pointsN - 1) : 0
        let i0 = min(Int(fi), m.pointsN - 1), i1 = min(i0 + 1, m.pointsN - 1)
        let ft = fi - Float(i0)

        let vv = min(max((v - m.originV) / m.spacingV, 0), Double(m.pointsV - 1))
        let hh = min(max((h - m.originH) / m.spacingH, 0), Double(m.pointsH - 1))
        let v0 = Int(vv), h0 = Int(hh)
        let v1 = min(v0 + 1, m.pointsV - 1), h1 = min(h0 + 1, m.pointsH - 1)
        let fv = Float(vv - Double(v0)), fh = Float(hh - Double(h0))
        let n = m.pointsN
        @inline(__always) func tab(_ vi: Int, _ hi: Int) -> Float {
            let base = (vi * m.pointsH + hi) * n
            let a = m.gains[base + i0], c = m.gains[base + i1]
            return a + (c - a) * ft
        }
        let top = tab(v0, h0) * (1 - fh) + tab(v0, h1) * fh
        let bot = tab(v1, h0) * (1 - fh) + tab(v1, h1) * fh
        return top * (1 - fv) + bot * fv
    }

    @inline(__always)
    private static func lookup(_ t: DNGProfile.RGBTable, _ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let d = t.divisions
        let fr = min(max(r, 0), 1) * Float(d - 1), fg = min(max(g, 0), 1) * Float(d - 1), fb = min(max(b, 0), 1) * Float(d - 1)
        let r0 = min(Int(fr), d - 2), g0 = min(Int(fg), d - 2), b0 = min(Int(fb), d - 2)
        let dr = fr - Float(r0), dg = fg - Float(g0), db = fb - Float(b0)
        var o0: Float = 0, o1: Float = 0, o2: Float = 0
        t.data.withUnsafeBufferPointer { p in
            for i in 0..<8 {
                let ir = i >> 2 & 1, ig = i >> 1 & 1, ib = i & 1
                let w = (ir == 1 ? dr : 1 - dr) * (ig == 1 ? dg : 1 - dg) * (ib == 1 ? db : 1 - db)
                let idx = (((r0 + ir) * d + (g0 + ig)) * d + (b0 + ib)) * 3
                o0 += w * p[idx]; o1 += w * p[idx + 1]; o2 += w * p[idx + 2]
            }
        }
        return (o0, o1, o2)
    }

    @inline(__always)
    private static func applyCurve(_ c: [Float], _ v: Float) -> Float {
        let x = min(max(v, 0), 1)
        var i = 0
        while i + 3 < c.count && c[i + 2] < x { i += 2 }
        guard i + 3 < c.count else { return c[c.count - 1] }
        let x0 = c[i], y0 = c[i + 1], x1 = c[i + 2], y1 = c[i + 3]
        return x1 > x0 ? y0 + (y1 - y0) * (x - x0) / (x1 - x0) : y1
    }
}

/// Shared CIRAWFilter decoder version candidate ordering & fresh-instance fallback runner.
enum RawDecoderFallback {
    /// Returns candidate decoder versions ordered highest-first, falling back to `defaultVersion` last (deduplicated).
    static func orderedVersions(
        supported: [CIRAWDecoderVersion],
        defaultVersion: CIRAWDecoderVersion
    ) -> [CIRAWDecoderVersion] {
        let sorted = supported.sorted { a, b in
            let na = Double(a.rawValue.prefix { $0.isNumber || $0 == "." }) ?? 0
            let nb = Double(b.rawValue.prefix { $0.isNumber || $0 == "." }) ?? 0
            if na != nb { return na > nb }
            return a.rawValue > b.rawValue
        }
        var seen = Set<String>()
        var result: [CIRAWDecoderVersion] = []
        for v in sorted where seen.insert(v.rawValue).inserted {
            result.append(v)
        }
        if seen.insert(defaultVersion.rawValue).inserted {
            result.append(defaultVersion)
        }
        return result
    }

    static func candidates(for filter: CIRAWFilter) -> [CIRAWDecoderVersion] {
        orderedVersions(supported: filter.supportedDecoderVersions, defaultVersion: filter.decoderVersion)
    }

    /// Runs `attempt` across `candidates` in order until one succeeds with a non-nil result.
    /// Invokes `onFailure` after any nil or thrown error before advancing to the next version.
    static func run<T>(
        candidates: [CIRAWDecoderVersion],
        onFailure: (CIRAWDecoderVersion, Error?) -> Void = { _, _ in },
        attempt: (CIRAWDecoderVersion) throws -> T?
    ) throws -> (version: CIRAWDecoderVersion, value: T)? {
        var lastError: Error?
        for version in candidates {
            do {
                if let value = try attempt(version) {
                    return (version, value)
                }
                onFailure(version, nil)
            } catch {
                lastError = error
                onFailure(version, error)
            }
        }
        if let lastError { throw lastError }
        return nil
    }
}

/// pow(x, gamma) 查表（0...1），比直接 pow 快很多
struct PowLUT {
    let table: [Float]
    let n = 4096

    init(gamma: Float) {
        table = (0...4096).map { Float(pow(Double($0) / 4096, Double(gamma))) }
    }

    @inline(__always)
    func map(_ v: Float) -> Float {
        let x = min(max(v, 0), 1) * Float(n)
        let i = min(Int(x), n - 1)
        let f = x - Float(i)
        return table[i] + (table[i + 1] - table[i]) * f
    }
}
