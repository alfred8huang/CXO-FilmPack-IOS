import Foundation
import Metal
import CryptoKit

// Used only on RenderQueue's serial worker. Share buffers across jobs and keep
// two bounded Q15 tiles resident. The CPU path handles edge overlays and errors.
final class MetalOutput {
    static let shared = MetalOutput()
    static let limit = 262144
    private let pipeline: MTLComputePipelineState
    private let filmPipeline: MTLComputePipelineState?
    private let queue: MTLCommandQueue
    private let table, output: MTLBuffer
    // Separate resources allow CPU access to the next tile during GPU reads.
    private lazy var nextInput = queue.device.makeBuffer(length: Self.limit*6, options: .storageModeShared)
    private lazy var nextOutput = queue.device.makeBuffer(length: Self.limit*4, options: .storageModeShared)
    let input: MTLBuffer
    private var failed = false

    init?(root: URL = Bundle.main.bundleURL.appendingPathComponent("Assets"),
          library: MTLLibrary? = nil) {
        let url = root.appendingPathComponent("films/output-cmm/widegamut-to-srgb.lcmsbin")
        guard let device = MTLCreateSystemDefaultDevice(),
              let function = (library ?? device.makeDefaultLibrary())?.makeFunction(name: "cxoOutput"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let queue = device.makeCommandQueue(),
              let bytes = try? Data(contentsOf: url), bytes.count == 44 + 33*33*33*6,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() ==
                "5fd87a9b8e7788aa5036343eef70281121c543ad0c030b3b13178a0c3497b21c",
              let table = bytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!.advanced(by: 44), length: bytes.count-44, options: .storageModeShared) }),
              let input = device.makeBuffer(length: Self.limit*12, options: .storageModeShared),
              let output = device.makeBuffer(length: Self.limit*4, options: .storageModeShared)
        else { return nil }
        filmPipeline = (library ?? device.makeDefaultLibrary())?.makeFunction(name: "cxoFilm").flatMap {
            try? device.makeComputePipelineState(function: $0)
        }
        self.pipeline = pipeline
        self.queue = queue
        self.table = table
        self.input = input
        self.output = output
        guard verifyKernel() else { return nil }
    }

    // Once per process, compare corners and deterministic Q15 vectors against
    // the bundled LCMS table. A driver mismatch leaves all jobs on the CPU.
    private func verifyKernel() -> Bool {
        var state: UInt32 = 1
        let src = input.contents().bindMemory(to: Float.self, capacity: Self.limit*3)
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
        guard data.withUnsafeMutableBytes({ convert(count: 4096, to: $0.baseAddress!) }) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() ==
            "bcdf99ea65087b2a378ee033c24dafe4e449b121459fbc8c3d219b90cac62b33"
    }

    var available: Bool { !failed }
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

    private func submit(_ count: Int, _ params: MTLBuffer?, _ slot: Int,
                        _ grain: MTLBuffer?, _ origin: Int) -> MTLCommandBuffer? {
        guard count > 0, count <= Self.limit, !failed,
              origin >= 0, origin <= Int(UInt32.max) - count,
              let pipe = params == nil ? pipeline : filmPipeline,
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { return nil }
        encoder.setComputePipelineState(pipe)
        encoder.setBuffer(slot == 0 ? input : nextInput, offset: 0, index: 0)
        encoder.setBuffer(table, offset: 0, index: 1)
        encoder.setBuffer(slot == 0 ? output : nextOutput, offset: 0, index: 2)
        if let params { encoder.setBuffer(params, offset: 0, index: 3) }
        if let grain { encoder.setBuffer(grain, offset: 0, index: 4) }
        else {
            var disabled: UInt32 = 0
            encoder.setBytes(&disabled, length: 4, index: 4)
        }
        var start = UInt32(origin)
        encoder.setBytes(&start, length: 4, index: 5)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(256,pipe.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        return command
    }

    private func finish(_ command: MTLCommandBuffer) -> Bool {
        command.waitUntilCompleted()
        if command.status != .completed { failed = true }
        return !failed
    }

    func convert(count: Int, grain: MTLBuffer? = nil, origin: Int = 0, to dest: UnsafeMutableRawPointer) -> Bool {
        guard let command = submit(count,nil,0,grain,origin), finish(command) else { return false }
        memcpy(dest, output.contents(), count*4)
        return true
    }

    // CPU fills slot 1 while Metal shades slot 0. No borrowed Swift pointer escapes.
    // Always drain submitted work before the serial worker reuses either slot.
    func shade(_ params: MTLBuffer, first: Int, second: Int, grain: MTLBuffer?, origin: Int,
               to dest: UnsafeMutableRawPointer,
               prepare: (Int, UnsafeMutableRawPointer) throws -> Void) rethrows -> Bool {
        guard (1...Self.limit).contains(first), (0...Self.limit).contains(second) else { return false }
        try prepare(0, input.contents())
        guard let a = submit(first,params,0,grain,origin) else { return false }
        if second > 0 {
            guard let nextInput, let nextOutput else { _ = finish(a); return false }
            do { try prepare(1, nextInput.contents()) }
            catch { _ = finish(a); throw error }
            guard let b = submit(second,params,1,grain,origin+first) else { _ = finish(a); return false }
            let ok = finish(a)
            if ok { memcpy(dest, output.contents(), first*4) }
            guard finish(b), ok else { return false }
            memcpy(dest.advanced(by: first*4),nextOutput.contents(),second*4)
        } else {
            guard finish(a) else { return false }
            memcpy(dest,output.contents(),first*4)
        }
        return true
    }
}
