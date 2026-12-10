import Foundation
import CoreImage
import ImageIO
import Metal

/// Indigo DNG 渲染：系统解码出线性画面 → 按 Adobe DNG 1.7 规范套增益图和 RGB 表 → 回到线性 sRGB
/// 顺序：BaselineExposure → 增益图（线性 ProPhoto）→ 影调曲线 → RGBTables（ProPhoto 2.2）
enum IndigoRender {
    // 线性 sRGB(D65) ↔ 线性 ProPhoto(D50)，含 Bradford 白点转换
    private static let srgbToPP: [Float] = [0.5294, 0.3302, 0.1405,
                                           0.0984, 0.8734, 0.0282,
                                           0.0169, 0.1176, 0.8651]
    private static let ppToSRGB: [Float] = [2.0338, -0.7276, -0.3067,
                                           -0.2288, 1.2318, -0.0029,
                                           -0.0086, -0.1533, 1.1623]

    private static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// 主入口：返回线性工作空间里、已转正方向的 CIImage
    static func render(data: Data, profile: DNGProfile, maxSide: CGFloat?) -> CIImage? {
        guard let base = linearDecode(data: data, baselineExposure: profile.baselineExposure, maxSide: maxSide) else { return nil }
        return process(base, profile: profile)
    }

    // MARK: 系统解码（线性、传感器方向）

    private static func linearDecode(data: Data, baselineExposure: Double?, maxSide: CGFloat?) -> CIImage? {
        guard let raw = CIRAWFilter(imageData: data, identifierHint: nil) else { return nil }
        raw.boostAmount = 0
        raw.boostShadowAmount = 0
        raw.localToneMapAmount = 0
        raw.isGamutMappingEnabled = false
        // 线性解码已应用这张 DNG 的 BaselineExposure，增益表以此为输入。
        if let baselineExposure { raw.baselineExposure = Float(baselineExposure) }
        raw.orientation = .up
        if let m = maxSide {
            let side = max(raw.nativeSize.width, raw.nativeSize.height)
            if side > m { raw.scaleFactor = Float(m / side) }
        }
        guard let out = raw.outputImage else { return nil }
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
    }

    // MARK: 逐像素处理（优先 Metal Compute Shader，不可用时回退 CPU）

    private static func process(_ input: CIImage, profile: DNGProfile) -> CIImage? {
        if let metalOut = processMetal(input, profile: profile) {
            return metalOut
        }
        return processCPU(input, profile: profile)
    }

    private struct IndigoUniforms {
        var fullW: UInt32
        var fullH: UInt32
        var regionMinX: Int32
        var regionMinY: Int32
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
        static let pipeline: MTLComputePipelineState? = {
            guard let dev = MTLCreateSystemDefaultDevice(),
                  let lib = dev.makeDefaultLibrary(),
                  let fn = lib.makeFunction(name: "indigoProcess") else { return nil }
            return try? dev.makeComputePipelineState(function: fn)
        }()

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
                  let enc = cmdBuf.makeComputeCommandEncoder() else { return }

            uniforms.regionMinX = Int32(output.region.minX)
            uniforms.regionMinY = Int32(output.region.minY)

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

    private static func processMetal(_ input: CIImage, profile: DNGProfile) -> CIImage? {
        guard IndigoKernel.pipeline != nil, let dev = MTLCreateSystemDefaultDevice() else { return nil }
        let bounds = input.extent.integral
        let W = Int(bounds.width), H = Int(bounds.height)
        guard W > 0, H > 0 else { return nil }

        let gm = profile.gainMap
        let curve = profile.toneCurve ?? []
        let crop = profile.cropInActiveArea
        let stepX = Double(crop.width) / Double(W), stepY = Double(crop.height) / Double(H)
        let startX = Double(crop.minX) + 0.5 * stepX, startY = Double(crop.minY) + 0.5 * stepY

        let validTables = profile.tables.filter { table in
            table.primaries == 4 && tableGammas[table.gamma] != nil
                && (table.name.isEmpty || profile.masks.contains { $0.name == table.name })
        }
        guard gm != nil || !validTables.isEmpty else { return nil }

        var metas: [IndigoTableMeta] = []
        var flatTableData: [Float] = []
        var flatMaskData: [Float] = []
        for t in validTables {
            let mask = profile.masks.first { $0.name == t.name }
            let dataOff = UInt32(flatTableData.count)
            flatTableData.append(contentsOf: t.data)
            let maskOff = UInt32(flatMaskData.count)
            if let mask { flatMaskData.append(contentsOf: mask.values) }
            metas.append(IndigoTableMeta(
                divisions: UInt32(t.divisions),
                gammaType: UInt32(t.gamma),
                extendsGamut: t.extendsGamut ? 1 : 0,
                hasMask: mask != nil ? 1 : 0,
                dataOffset: dataOff,
                maskOffset: maskOff,
                maskWidth: UInt32(mask?.width ?? 0),
                maskHeight: UInt32(mask?.height ?? 0),
                maskLeft: Int32(mask?.left ?? 0),
                maskTop: Int32(mask?.top ?? 0),
                maskFullWidth: UInt32(mask?.fullWidth ?? 1),
                maskFullHeight: UInt32(mask?.fullHeight ?? 1)
            ))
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
            fullW: UInt32(W), fullH: UInt32(H), regionMinX: 0, regionMinY: 0,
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
        guard var img = try? IndigoKernel.apply(withExtent: bounds, inputs: [input], arguments: args) else { return nil }
        if let o = CGImagePropertyOrientation(rawValue: UInt32(profile.orientation)), o != .up {
            img = img.oriented(o)
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        return img
    }

    private static func processCPU(_ input: CIImage, profile: DNGProfile) -> CIImage? {
        let bounds = input.extent.integral
        let W = Int(bounds.width), H = Int(bounds.height)
        guard W > 0, H > 0 else { return nil }
        let rowBytes = W * 16
        var pixels = Data(count: rowBytes * H)
        let gm = profile.gainMap
        let gmGamma = gm.map { PowLUT(gamma: $0.gamma) }
        let curve = profile.toneCurve
        let crop = profile.cropInActiveArea
        let stepX = Double(crop.width) / Double(W), stepY = Double(crop.height) / Double(H)
        let startX = Double(crop.minX) + 0.5 * stepX, startY = Double(crop.minY) + 0.5 * stepY
        let tables = profile.tables.compactMap { table -> TableTransform? in
            guard table.primaries == 4, let gamma = tableGammas[table.gamma] else { return nil }
            let mask = profile.masks.first { $0.name == table.name }
            guard table.name.isEmpty || mask != nil else { return nil }
            return TableTransform(table: table, mask: mask, encoding: gamma.0, decoding: gamma.1)
        }
        guard gm != nil || !tables.isEmpty else { return nil }
        let masked = tables.filter { !$0.table.name.isEmpty }
        let background = tables.first { $0.table.name.isEmpty }
        let sequential = profile.compositeSequential
        let a = srgbToPP, b = ppToSRGB

        pixels.withUnsafeMutableBytes { bytes in
            CIContext(options: [.cacheIntermediates: false]).render(input, toBitmap: bytes.baseAddress!, rowBytes: rowBytes,
                                           bounds: bounds, format: .RGBAf, colorSpace: linearSRGB)
            let base = bytes.bindMemory(to: Float.self).baseAddress!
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

                    if let c = curve {
                        rgb = SIMD3(applyCurve(c, rgb.x), applyCurve(c, rgb.y), applyCurve(c, rgb.z))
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
        }

        var img = CIImage(bitmapData: pixels, bytesPerRow: rowBytes, size: CGSize(width: W, height: H), format: .RGBAf, colorSpace: linearSRGB)
        if let o = CGImagePropertyOrientation(rawValue: UInt32(profile.orientation)), o != .up {
            img = img.oriented(o)
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        return img
    }

    // MARK: 工具

    private static let tableGammas: [Int: (PowLUT, PowLUT)] = [
        0: (PowLUT(gamma: 1), PowLUT(gamma: 1)),
        2: (PowLUT(gamma: 1 / 1.8), PowLUT(gamma: 1.8)),
        3: (PowLUT(gamma: 1 / 2.2), PowLUT(gamma: 2.2))
    ]

    private struct TableTransform {
        let table: DNGProfile.RGBTable
        let mask: DNGProfile.Mask?
        let encoding: PowLUT
        let decoding: PowLUT

        @inline(__always)
        func apply(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            let clamped = SIMD3(min(max(rgb.x, 0), 1), min(max(rgb.y, 0), 1), min(max(rgb.z, 0), 1))
            let (r, g, b) = lookup(table, encoding.map(clamped.x), encoding.map(clamped.y), encoding.map(clamped.z))
            let color = SIMD3(decoding.map(r), decoding.map(g), decoding.map(b))
            return table.extendsGamut ? color + (rgb - clamped) : color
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
        let fi = gl.map(t) * Float(m.pointsN)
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
