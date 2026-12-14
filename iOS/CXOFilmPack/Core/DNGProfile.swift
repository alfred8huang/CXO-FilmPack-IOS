import Foundation

/// 读取 DNG 里 Adobe 的配置数据（DNG 1.6/1.7）：RGBTables、ProfileGainTableMap2、ProfileToneCurve、语义蒙版
/// Indigo 的 DNG 靠这些数据出片；苹果解码器不认，所以要自己套。
struct DNGProfile {
    struct RGBTable {
        var name: String          // 空 = 背景表；其余对应语义蒙版名（如 "sky"）
        var divisions: Int
        var gamma: Int            // 0 线性, 1 sRGB, 2 1.8, 3 2.2, 4 Rec.2020
        var primaries: Int        // 0 sRGB, 1 AdobeRGB, 2 P3, 3 Rec.2020, 4 ProPhoto
        var extendsGamut: Bool
        var data: [Float]         // r 最外层、b 最内层，每个格点 3 个值
    }

    struct GainMap {
        var pointsV: Int, pointsH: Int
        var spacingV: Double, spacingH: Double
        var originV: Double, originH: Double
        var pointsN: Int
        var weights: [Float]      // 5 个：R, G, B, min, max
        var gamma: Float
        var gains: [Float]        // V × H × N
    }

    struct Mask {
        var name: String
        var width: Int, height: Int
        var left: Int, top: Int
        var fullWidth: Int, fullHeight: Int
        var values: [Float]       // 0...1，按传感器方向，从上到下
    }

    var isIndigo = false
    var orientation: Int = 1
    var baselineExposure: Double?
    var baselineExposureOffset: Double?
    var cropInActiveArea = CGRect(x: 0, y: 0, width: 1, height: 1)
    var rawDisplaySize: (width: Int, height: Int)?
    var toneCurve: [Float]? = nil      // x0,y0,x1,y1…
    var tables: [RGBTable] = []
    var compositeSequential = false
    var gainMap: GainMap? = nil
    var masks: [Mask] = []
    private var hasSupportedRawIFD = false

    /// 带 Adobe 配置的 CFA DNG，以及使用同一配置的 Indigo Linear DNG。
    var needsAdobeRender: Bool { hasSupportedRawIFD && (!tables.isEmpty || gainMap != nil) }

    // MARK: 解析

    static func parse(_ data: Data) -> DNGProfile? {
        guard data.count > 16 else { return nil }
        let r = TIFFReader(data: data)
        guard r.valid, let ifd0 = r.ifd(at: Int(r.u32(4))) else { return nil }
        var p = DNGProfile()

        if let e = ifd0[274] { p.orientation = Int(r.uints(e).first ?? 1) }
        if let e = ifd0[50730], e.type == 10, e.count == 1 { p.baselineExposure = r.rationals(e, signed: true).first }
        if let e = ifd0[51109], e.type == 10, e.count == 1 { p.baselineExposureOffset = r.rationals(e, signed: true).first }
        if let e = ifd0[50940] {
            let c = r.floats(e)
            let identity = c.count == 4 && c[0] == 0 && c[1] == 0 && c[2] == 1 && c[3] == 1
            if c.count >= 4 && !identity { p.toneCurve = c }
        }
        if let e = ifd0[52543] { parseTables(r.bytes(e), little: r.little, into: &p) }
        if let e = ifd0[52544] { p.gainMap = parseGainMap2(r.bytes(e), little: r.little) }
        let profileName = ifd0[50936].map {
            String(decoding: r.bytes($0).prefix { $0 != 0 }, as: UTF8.self)
        }
        let software = ifd0[305].map {
            String(decoding: r.bytes($0).prefix { $0 != 0 }, as: UTF8.self)
        }
        let isIndigo = (profileName?.contains("Bonsai") == true)
            || (software?.localizedCaseInsensitiveContains("Indigo") == true)
        p.isIndigo = isIndigo

        // DNG 可以把 RAW 放在 IFD0，或把预览放在 IFD0、RAW 放在 SubIFD。
        let subIFDs = (ifd0[330].map { r.uints($0) } ?? []).compactMap { r.ifd(at: Int($0)) }
        let allIFDs = [ifd0] + subIFDs
        if let anyRaw = allIFDs.first(where: { ifd in
            let type = ifd[254].flatMap { r.uints($0).first } ?? 0
            let photometric = ifd[262].flatMap { r.uints($0).first }
            return type == 0 && (photometric == 32803 || photometric == 34892)
        }) {
            p.rawDisplaySize = displaySize(r, anyRaw, orientation: p.orientation)
        }
        let hasAdobeMaps = !p.tables.isEmpty || p.gainMap != nil
        guard let raw = allIFDs.first(where: { ifd in
            let type = ifd[254].flatMap { r.uints($0).first } ?? 0
            let photometric = ifd[262].flatMap { r.uints($0).first }
            // 34892 是 Linear Raw；Apple ProRAW 也使用此值，但 ProRAW 不含 Adobe RGBTables/GainMap2。
            let hasLocalGain1 = ifd[52525] != nil || ifd0[52525] != nil
            return type == 0 && (photometric == 32803 || (photometric == 34892 && (isIndigo || hasAdobeMaps || hasLocalGain1)))
        }) else { return p }
        p.hasSupportedRawIFD = true
        p.cropInActiveArea = normalizedCrop(r, raw)
        if p.gainMap == nil, let e = ifd0[52525] ?? raw[52525] {
            p.gainMap = parseGainMap1(r.bytes(e), little: r.little)
        }
        p.masks = subIFDs.compactMap { ifd in
            guard ifd[254].flatMap({ r.uints($0).first }) == 65540 else { return nil }
            return parseMask(r, ifd)
        }
        return p
    }

    private static func displaySize(_ r: TIFFReader, _ raw: [UInt16: TIFFReader.Entry], orientation: Int) -> (width: Int, height: Int)? {
        var w = 0, h = 0
        if let size = raw[50720], size.count == 2 {
            let wh = size.type == 5 ? r.rationals(size, signed: false) : r.uints(size).map(Double.init)
            w = Int(wh[0].rounded())
            h = Int(wh[1].rounded())
        }
        if w <= 0 || h <= 0 {
            w = Int(raw[256].flatMap { r.uints($0).first } ?? 0)
            h = Int(raw[257].flatMap { r.uints($0).first } ?? 0)
        }
        guard w > 0, h > 0 else { return nil }
        if orientation >= 5 { swap(&w, &h) }
        return (w, h)
    }

    private static func normalizedCrop(_ r: TIFFReader, _ raw: [UInt16: TIFFReader.Entry]) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let active = raw[50829], active.count == 4,
              let origin = raw[50719], origin.count == 2,
              let size = raw[50720], size.count == 2 else { return full }
        let bounds = r.uints(active).map(Double.init)
        let width = bounds[3] - bounds[1], height = bounds[2] - bounds[0]
        let xy = origin.type == 5 ? r.rationals(origin, signed: false) : r.uints(origin).map(Double.init)
        let wh = size.type == 5 ? r.rationals(size, signed: false) : r.uints(size).map(Double.init)
        guard width > 0, height > 0, wh[0] > 0, wh[1] > 0,
              xy[0] + wh[0] <= width, xy[1] + wh[1] <= height else { return full }
        return CGRect(x: xy[0] / width, y: xy[1] / height, width: wh[0] / width, height: wh[1] / height)
    }

    private static func parseTables(_ d: Data, little: Bool, into p: inout DNGProfile) {
        let b = ByteReader(data: d, little: little)
        let n = Int(b.u32())
        p.compositeSequential = b.u32() == 1
        guard n >= 1 && n <= 20 else { return }
        for _ in 0..<n {
            let ln = Int(b.u16())
            let name = String(decoding: b.take(ln), as: UTF8.self)
            let div = Int(b.u8()), ptype = Int(b.u8()), gamma = Int(b.u8()), prim = Int(b.u8())
            let extendsGamut = b.u8() == 1
            guard (2...32).contains(div), (0...2).contains(ptype) else { return }
            let count = div * div * div * 3
            var vals = [Float](repeating: 0, count: count)
            for i in 0..<count {
                switch ptype {
                case 0: vals[i] = Float(b.u8()) / 255
                case 1: vals[i] = Float(b.u16()) / 65535
                default: vals[i] = b.f32()
                }
            }
            guard !b.overrun, vals.allSatisfy(\.isFinite) else { return }
            p.tables.append(RGBTable(name: name, divisions: div, gamma: gamma, primaries: prim,
                                     extendsGamut: extendsGamut, data: vals))
        }
    }

    private static func parseGainMap2(_ d: Data, little: Bool) -> GainMap? {
        let b = ByteReader(data: d, little: little)
        let v = Int(b.u32()), h = Int(b.u32())
        let sv = b.f64(), sh = b.f64(), ov = b.f64(), oh = b.f64()
        let n = Int(b.u32())
        let w = (0..<5).map { _ in b.f32() }
        let dtype = b.u32()
        let gamma = b.f32(), gmin = b.f32(), gmax = b.f32()
        guard v > 0, h > 0, n > 0, n < 10_000_000, v <= 10_000_000 / n / h,
              sv.isFinite, sh.isFinite, sv > 0, sh > 0, ov.isFinite, oh.isFinite,
              w.allSatisfy(\.isFinite), dtype <= 3, (0.25...4).contains(gamma) else { return nil }
        var gains = [Float](repeating: 1, count: v * h * n)
        for i in 0..<gains.count {
            switch dtype {
            case 0: gains[i] = gmin + (gmax - gmin) * Float(b.u8()) / 255
            case 1: gains[i] = gmin + (gmax - gmin) * Float(b.u16()) / 65535
            case 2: gains[i] = Float(Float16(bitPattern: b.u16()))
            default: gains[i] = b.f32()
            }
        }
        guard !b.overrun, gains.allSatisfy(\.isFinite) else { return nil }
        return GainMap(pointsV: v, pointsH: h, spacingV: sv, spacingH: sh, originV: ov, originH: oh,
                       pointsN: n, weights: w, gamma: gamma, gains: gains)
    }

    private static func parseGainMap1(_ d: Data, little: Bool) -> GainMap? {
        let b = ByteReader(data: d, little: little)
        let v = Int(b.u32()), h = Int(b.u32())
        let sv = b.f64(), sh = b.f64(), ov = b.f64(), oh = b.f64()
        let n = Int(b.u32())
        let w = (0..<5).map { _ in b.f32() }
        guard v > 0, h > 0, n > 0, n < 10_000_000, v <= 10_000_000 / n / h,
              sv.isFinite, sh.isFinite, sv > 0, sh > 0, ov.isFinite, oh.isFinite,
              w.allSatisfy(\.isFinite) else { return nil }
        let gains = (0..<(v * h * n)).map { _ in b.f32() }
        guard !b.overrun, gains.allSatisfy(\.isFinite) else { return nil }
        return GainMap(pointsV: v, pointsH: h, spacingV: sv, spacingH: sh, originV: ov, originH: oh,
                       pointsN: n, weights: w, gamma: 1, gains: gains)
    }

    private static func parseMask(_ r: TIFFReader, _ ifd: [UInt16: TIFFReader.Entry]) -> Mask? {
        guard let w = ifd[256].flatMap({ r.uints($0).first }), let h = ifd[257].flatMap({ r.uints($0).first }),
              let nameE = ifd[52526] else { return nil }
        let name = String(decoding: r.bytes(nameE).prefix { $0 != 0 }, as: UTF8.self)
        let W = Int(w), H = Int(h)
        let compression = ifd[259].flatMap { r.uints($0).first } ?? 1
        let bits = ifd[258].flatMap { r.uints($0).first } ?? 8
        guard W > 0, H > 0, W <= 50_000_000 / H, bits == 8 || bits == 16 else { return nil }
        let maxV = Float((1 << Int(bits)) - 1)
        var values = [Float](repeating: 0, count: W * H)

        let tw = Int(ifd[322].flatMap { r.uints($0).first } ?? w)
        let th = Int((ifd[323] ?? ifd[278]).flatMap { r.uints($0).first } ?? h)
        guard tw > 0, th > 0 else { return nil }
        let offs = (ifd[324] ?? ifd[273]).map { r.uints($0) } ?? []
        let cnts = (ifd[325] ?? ifd[279]).map { r.uints($0) } ?? []
        let tilesAcross = max(1, (W + tw - 1) / tw)
        for (i, (o, c)) in zip(offs, cnts).enumerated() {
            guard Int(o) + Int(c) <= r.data.count else { continue }
            let chunk = r.data.subdata(in: Int(o)..<Int(o) + Int(c))
            var pix: [UInt16] = []
            var cw = tw, ch = th
            if compression == 7 {
                guard let dec = LosslessJPEG.decode(chunk) else { continue }
                pix = dec.pixels; cw = dec.width; ch = dec.height
            } else if compression == 1 {
                let b = ByteReader(data: chunk, little: r.little)
                pix = bits == 16 ? (0..<(chunk.count / 2)).map { _ in b.u16() } : chunk.map(UInt16.init)
            } else { continue }
            let ty = ifd[322] != nil ? i / tilesAcross : i
            let tx = ifd[322] != nil ? i % tilesAcross : 0
            for y in 0..<ch {
                let gy = ty * th + y
                guard gy < H else { break }
                for x in 0..<cw {
                    let gx = tx * tw + x
                    guard gx < W, y * cw + x < pix.count else { continue }
                    values[gy * W + gx] = Float(pix[y * cw + x]) / maxV
                }
            }
        }
        // DNG 1.7.1.0 MaskSubArea (Tag 52536): 4 x LONG [top, left, fullWidth, fullHeight]
        if let area = ifd[52536], area.type == 4, area.count == 4, r.bytes(area).count == 16 {
            let bounds = r.uints(area)
            if bounds.count == 4,
               let top = Int32(exactly: bounds[0]).map(Int.init),
               let left = Int32(exactly: bounds[1]).map(Int.init),
               let fullWidth = Int32(exactly: bounds[2]).map(Int.init),
               let fullHeight = Int32(exactly: bounds[3]).map(Int.init),
               fullWidth >= W, fullHeight >= H,
               left <= fullWidth - W, top <= fullHeight - H {
                return Mask(name: name, width: W, height: H, left: left, top: top,
                            fullWidth: fullWidth, fullHeight: fullHeight, values: values)
            }
        }
        return Mask(name: name, width: W, height: H, left: 0, top: 0, fullWidth: W, fullHeight: H, values: values)
    }
}

// MARK: TIFF 读取

final class TIFFReader {
    struct Entry { let type: UInt16; let count: Int; let valueOffset: Int }
    let data: Data
    let little: Bool
    let valid: Bool

    init(data: Data) {
        self.data = data
        let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
        little = b0 == 0x49 && b1 == 0x49
        valid = (b0 == 0x49 && b1 == 0x49) || (b0 == 0x4D && b1 == 0x4D)
    }

    func u8(_ o: Int) -> UInt8 { o < data.count ? data[data.startIndex + o] : 0 }
    func u16(_ o: Int) -> UInt16 {
        let a = UInt16(u8(o)), b = UInt16(u8(o + 1))
        return little ? a | b << 8 : a << 8 | b
    }
    func u32(_ o: Int) -> UInt32 {
        let a = UInt32(u16(o)), b = UInt32(u16(o + 2))
        return little ? a | b << 16 : a << 16 | b
    }

    static func size(_ type: UInt16) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1
        case 3, 8: return 2
        case 4, 9, 11, 13: return 4
        case 5, 10, 12, 16, 17, 18: return 8
        default: return 1
        }
    }

    func ifd(at off: Int) -> [UInt16: Entry]? {
        guard off > 0, off + 2 <= data.count else { return nil }
        let n = Int(u16(off))
        guard n > 0, n < 1000, off + 2 + n * 12 <= data.count else { return nil }
        var out: [UInt16: Entry] = [:]
        for i in 0..<n {
            let e = off + 2 + i * 12
            let tag = u16(e), type = u16(e + 2)
            let count = Int(u32(e + 4))
            let total = count * TIFFReader.size(type)
            let vo = total <= 4 ? e + 8 : Int(u32(e + 8))
            out[tag] = Entry(type: type, count: count, valueOffset: vo)
        }
        return out
    }

    func bytes(_ e: Entry) -> Data {
        let len = e.count * TIFFReader.size(e.type)
        guard e.valueOffset >= 0, e.valueOffset + len <= data.count else { return Data() }
        return data.subdata(in: data.startIndex + e.valueOffset ..< data.startIndex + e.valueOffset + len)
    }

    func uints(_ e: Entry) -> [UInt32] {
        (0..<e.count).map { i in
            switch e.type {
            case 3, 8: return UInt32(u16(e.valueOffset + i * 2))
            case 1, 7: return UInt32(u8(e.valueOffset + i))
            default: return u32(e.valueOffset + i * 4)
            }
        }
    }

    func rationals(_ e: Entry, signed: Bool) -> [Double] {
        (0..<e.count).map { i in
            let n = u32(e.valueOffset + i * 8), d = u32(e.valueOffset + i * 8 + 4)
            let nv = signed ? Double(Int32(bitPattern: n)) : Double(n)
            let dv = signed ? Double(Int32(bitPattern: d)) : Double(d)
            return dv == 0 ? 0 : nv / dv
        }
    }

    func floats(_ e: Entry) -> [Float] {
        (0..<e.count).map { i in Float(bitPattern: u32(e.valueOffset + i * 4)) }
    }
}

/// 按字节顺序读结构化数据
final class ByteReader {
    let data: Data
    let little: Bool
    var pos = 0
    var overrun = false

    init(data: Data, little: Bool) { self.data = data; self.little = little }

    private func byte() -> UInt8 {
        guard pos < data.count else { overrun = true; return 0 }
        defer { pos += 1 }
        return data[data.startIndex + pos]
    }
    func u8() -> UInt8 { byte() }
    func u16() -> UInt16 {
        let a = UInt16(byte()), b = UInt16(byte())
        return little ? a | b << 8 : a << 8 | b
    }
    func u32() -> UInt32 {
        let a = UInt32(u16()), b = UInt32(u16())
        return little ? a | b << 16 : a << 16 | b
    }
    func u64() -> UInt64 {
        let a = UInt64(u32()), b = UInt64(u32())
        return little ? a | b << 32 : a << 32 | b
    }
    func f32() -> Float { Float(bitPattern: u32()) }
    func f64() -> Double { Double(bitPattern: u64()) }
    func take(_ n: Int) -> Data {
        guard n > 0 else { return Data() }
        guard pos + n <= data.count else { overrun = true; pos = data.count; return Data() }
        defer { pos += n }
        return data.subdata(in: data.startIndex + pos ..< data.startIndex + pos + n)
    }
}

// MARK: 无损 JPEG（SOF3）解码，语义蒙版用

enum LosslessJPEG {
    private struct Huff {
        var bits = [Int](repeating: 0, count: 17)
        var vals = [Int](repeating: 0, count: 256)
        var maxcode = [Int](repeating: -1, count: 18)
        var valptr = [Int](repeating: 0, count: 17)
        var mincode = [Int](repeating: 0, count: 17)

        mutating func build() {
            var code = 0, k = 0
            for l in 1...16 {
                valptr[l] = k; mincode[l] = code
                code += bits[l]; k += bits[l]
                maxcode[l] = bits[l] > 0 ? code - 1 : -1
                code <<= 1
            }
        }
    }

    static func decode(_ data: Data) -> (pixels: [UInt16], width: Int, height: Int)? {
        let d = [UInt8](data)
        guard d.count > 4, d[0] == 0xFF, d[1] == 0xD8 else { return nil }
        var huff = [Huff](repeating: Huff(), count: 4)
        var W = 0, H = 0, P = 8, C = 0, pred = 1, pt = 0
        var tbl = [0, 0, 0, 0]
        var pos = 2
        var foundScan = false
        while pos + 4 <= d.count {
            guard d[pos] == 0xFF else { pos += 1; continue }
            let m = d[pos + 1]; pos += 2
            let L = Int(d[pos]) << 8 | Int(d[pos + 1])
            if m == 0xC3 {
                P = Int(d[pos + 2]); H = Int(d[pos + 3]) << 8 | Int(d[pos + 4]); W = Int(d[pos + 5]) << 8 | Int(d[pos + 6]); C = Int(d[pos + 7])
                pos += L
            } else if m == 0xC4 {
                let end = pos + L; pos += 2
                while pos < end && pos < d.count {
                    let id = Int(d[pos] & 3); pos += 1
                    var n = 0
                    for i in 1...16 { huff[id].bits[i] = Int(d[pos]); n += Int(d[pos]); pos += 1 }
                    for i in 0..<n where pos < d.count { huff[id].vals[i] = Int(d[pos]); pos += 1 }
                    huff[id].build()
                }
            } else if m == 0xDA {
                let ns = Int(d[pos + 2])
                for i in 0..<min(ns, 4) { tbl[i] = Int(d[pos + 4 + i * 2] >> 4) }
                pred = Int(d[pos + 3 + ns * 2]); pt = Int(d[pos + 5 + ns * 2] & 15)
                pos += L
                foundScan = true
                break
            } else {
                pos += L
            }
        }
        guard foundScan, W > 0, H > 0, C > 0 else { return nil }

        var bitbuf: UInt32 = 0, bitcnt = 0
        func getbyte() -> UInt32 {
            guard pos < d.count else { return 0 }
            let c = d[pos]; pos += 1
            if c == 0xFF {
                if pos < d.count && d[pos] == 0 { pos += 1 } else { pos -= 1; return 0 }
            }
            return UInt32(c)
        }
        func getbits(_ n: Int) -> Int {
            while bitcnt < n { bitbuf = (bitbuf << 8) | getbyte(); bitcnt += 8 }
            let v = Int((bitbuf >> UInt32(bitcnt - n)) & ((1 << UInt32(n)) - 1))
            bitcnt -= n
            return v
        }
        func decodeSym(_ h: Huff) -> Int {
            var code = 0
            for l in 1...16 {
                code = (code << 1) | getbits(1)
                if h.bits[l] > 0 && code <= h.maxcode[l] { return h.vals[h.valptr[l] + code - h.mincode[l]] }
            }
            return 0
        }

        let outW = W * C
        var out = [UInt16](repeating: 0, count: outW * H)
        for y in 0..<H {
            for x in 0..<W {
                for c in 0..<C {
                    let t = decodeSym(huff[tbl[c]])
                    var diff = 0
                    if t == 16 { diff = -32768 }
                    else if t > 0 {
                        diff = getbits(t)
                        if diff & (1 << (t - 1)) == 0 { diff -= (1 << t) - 1 }
                    }
                    let idx = y * outW + x * C + c
                    var px: Int
                    if x == 0 && y == 0 { px = 1 << (P - pt - 1) }
                    else if y == 0 { px = Int(out[idx - C]) }
                    else if x == 0 { px = Int(out[idx - outW]) }
                    else {
                        let a = Int(out[idx - C]), b = Int(out[idx - outW]), cc = Int(out[idx - outW - C])
                        switch pred {
                        case 2: px = b
                        case 3: px = cc
                        case 4: px = a + b - cc
                        case 5: px = a + ((b - cc) >> 1)
                        case 6: px = b + ((a - cc) >> 1)
                        case 7: px = (a + b) >> 1
                        default: px = a
                        }
                    }
                    out[idx] = UInt16(truncatingIfNeeded: px + diff)
                }
            }
        }
        return (out, outW, H)
    }
}
