import CoreML
import Foundation
import Metal
import simd

enum HookError: Error {
  case invalid
  case missing(String)
  case shape, unsafeWarp, cancelled, storage
}
struct DenoiseConfig: Codable {
  var enabled = false
  var model = "nafnet_rgb_512"
  var sigma: Float? = nil
  var k: Float = 10
  var luma_strength: Float = 0.35
  var chroma_strength: Float = 0.85
  func active(camera: Bool, interactive: Bool) -> Bool {
    enabled && camera && !interactive && (luma_strength != 0 || chroma_strength != 0)
  }
}
typealias RGB = SIMD3<Float>
// Packed triples, not SIMD3's padded 16-byte layout. Back large working planes
// with an unlinked file so the kernel can evict completed pages during export.
final class LinearFrame {
  let w, h: Int
  let data: UnsafeMutablePointer<Float>
  private let bytes: Int
  init(_ w: Int, _ h: Int) throws {
    guard (2...65535).contains(w), (2...65535).contains(h), w * h <= 250_000_000 else {
      throw HookError.invalid
    }
    self.w = w
    self.h = h
    let size = w * h * 12
    let page = Int(getpagesize())
    bytes = size < 64 * 1024 * 1024 ? size : ((size + page - 1) / page) * page
    if bytes < 64 * 1024 * 1024 {
      data = .allocate(capacity: w * h * 3)
      data.initialize(repeating: 0, count: w * h * 3)
    } else {
      var path = (NSTemporaryDirectory() + "cxo-hook-XXXXXX").utf8CString
      let fd = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
      guard fd >= 0 else { throw HookError.storage }
      _ = path.withUnsafeBufferPointer { unlink($0.baseAddress!) }
      defer { close(fd) }
      var reservation = fstore_t(
        fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
        fst_length: off_t(bytes), fst_bytesalloc: 0)
      guard fcntl(fd, F_PREALLOCATE, &reservation) == 0, ftruncate(fd, off_t(bytes)) == 0,
        let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED
      else { throw HookError.storage }
      data = p.bindMemory(to: Float.self, capacity: w * h * 3)
    }
  }
  deinit { if bytes < 64 * 1024 * 1024 { data.deallocate() } else { munmap(data, bytes) } }
  subscript(i: Int) -> RGB {
    get { RGB(data[i * 3], data[i * 3 + 1], data[i * 3 + 2]) }
    set {
      data[i * 3] = newValue.x
      data[i * 3 + 1] = newValue.y
      data[i * 3 + 2] = newValue.z
    }
  }
}

struct ModelSpec: Decodable {
  let id: String, channels: Int, file: String
  static func inventory(_ root: URL) throws -> [String: Bool] {
    let list = try manifest()
    return Dictionary(
      uniqueKeysWithValues: list.map {
        ($0.id, FileManager.default.fileExists(atPath: root.appendingPathComponent($0.file).path))
      })
  }
  static func manifest() throws -> [ModelSpec] {
    let url = Bundle.main.bundleURL.appendingPathComponent("Assets/models_manifest.json")
    return try JSONDecoder().decode([ModelSpec].self, from: Data(contentsOf: url))
  }
}
protocol TileModel {
  var channels: Int { get }
  func run(_ x: [Float]) throws -> [Float]
}
final class CoreTile: TileModel {
  let model: MLModel, channels: Int
  private let compiledURL: URL
  deinit { try? FileManager.default.removeItem(at: compiledURL) }
  init(_ root: URL, _ id: String) throws {
    guard let s = try ModelSpec.manifest().first(where: { $0.id == id }),
      [3, 4].contains(s.channels)
    else { throw HookError.invalid }
    let url = root.appendingPathComponent(s.file)
    guard FileManager.default.fileExists(atPath: url.path) else { throw HookError.missing(id) }
    let compiled = try MLModel.compileModel(at: url)
    compiledURL = compiled
    let config = MLModelConfiguration()
    config.computeUnits = .all
    do { model = try MLModel(contentsOf: compiled, configuration: config) } catch {
      try? FileManager.default.removeItem(at: compiled)
      throw error
    }
    channels = s.channels
    guard
      model.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint?.shape.map({
        $0.intValue
      }) == [1, s.channels, 512, 512]
    else { throw HookError.shape }
  }
  func run(_ x: [Float]) throws -> [Float] {
    let a = try MLMultiArray(shape: [1, NSNumber(value: channels), 512, 512], dataType: .float32)
    guard x.count == a.count else { throw HookError.shape }
    x.withUnsafeBytes { a.dataPointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input": a]))
    guard let b = result.featureValue(for: "output")?.multiArrayValue, b.dataType == .float32,
      b.shape.map({ $0.intValue }) == [1, 3, 512, 512]
    else { throw HookError.shape }
    let s = b.strides.map { $0.intValue }
    let p = b.dataPointer.assumingMemoryBound(to: Float.self)
    var out = [Float](repeating: 0, count: b.count)
    for c in 0..<3 {
      for y in 0..<512 {
        for i in 0..<512 {
          out[(c * 512 + y) * 512 + i] = p[c * s[1] + y * s[2] + i * s[3]]
        }
      }
    }
    return out
  }
}

enum Noise {
  static func encode(_ x: Float, _ k: Float, _ peak: Float) -> Float {
    log1pf(k * max(x, 0)) / log1pf(k * peak)
  }
  static func decode(_ y: Float, _ k: Float, _ peak: Float) -> Float {
    expm1f(y * log1pf(k * peak)) / k
  }
  // Positive half-sample Hann weights. Normalize by separable weight sums,
  // including near image edges and for the last partially padded tile.
  static func axis(_ n: Int) -> ([Int], [Float], [Float]) {
    let starts = Array(stride(from: -32, to: max(0, n - 64), by: 448))
    let win = (0..<512).map { i -> Float in
      let t = sinf(.pi * (Float(i) + 0.5) / 512)
      return t * t
    }
    var sums = [Float](repeating: 0, count: n)
    for a in starts { for i in max(0, a)..<min(n, a + 512) { sums[i] += win[i - a] } }
    return (starts, win, sums)
  }
  static func apply(
    _ f: LinearFrame, _ c: DenoiseConfig, camera: Bool, interactive: Bool, iso: Float,
    model: () throws -> TileModel, progress: (Double) throws -> Void
  ) throws -> LinearFrame {
    guard c.active(camera: camera, interactive: interactive) else { return f }
    let sigma = c.sigma ?? min(1, 0.01 * sqrt(max(1, iso) / 100))
    guard c.k > 0, c.k.isFinite,
      [sigma, c.luma_strength, c.chroma_strength].allSatisfy({ (0...1).contains($0) })
    else { throw HookError.invalid }
    let m = try model()
    let n = f.w * f.h
    guard [3, 4].contains(m.channels) else { throw HookError.shape }
    var peak: Float = 0
    for i in 0..<n * 3 { peak = max(peak, f.data[i]) }
    if peak == 0 { return f }
    let dst = try LinearFrame(f.w, f.h)
    let (xs, win, wx) = axis(f.w)
    let (ys, _, wy) = axis(f.h)
    let area = 512 * 512
    var count = 0
    for y in ys {
      for x in xs {
        try progress(Double(count) / Double(xs.count * ys.count))
        try autoreleasepool {
          var input = [Float](repeating: sigma, count: area * m.channels)
          for j in 0..<512 {
            let row = min(f.h - 1, max(0, y + j)) * f.w
            for i in 0..<512 {
              let v = f[row + min(f.w - 1, max(0, x + i))]
              for k in 0..<3 { input[k * area + j * 512 + i] = encode(v[k], c.k, peak) }
            }
          }
          let out = try m.run(input)
          guard out.count == area * 3 else { throw HookError.shape }
          for j in max(0, y)..<min(f.h, y + 512) {
            for i in max(0, x)..<min(f.w, x + 512) {
              let t = (j - y) * 512 + i - x
              let w = (win[i - x] / wx[i]) * (win[j - y] / wy[j])
              let pos = j * f.w + i
              for k in 0..<3 {
                let value = decode(out[k * area + t], c.k, peak)
                guard value.isFinite else { throw HookError.shape }
                dst.data[3 * pos + k] += value * w
              }
            }
          }
        }
        count += 1
      }
    }
    var bias = SIMD3<Double>.zero
    for i in 0..<n { bias += SIMD3<Double>(dst[i] - f[i]) }
    let shift = RGB(bias / Double(n))
    // Inverse YCbCr of separately weighted differences reduces exactly to
    // chroma*d + (luma-chroma)*Y(d) for a linear, zero-offset transform.
    if try !NoiseGPU.mix(f, dst, shift, c) {
      for i in 0..<n {
        let d = dst[i] - f[i] - shift
        let y = simd_dot(d, RGB(0.2126, 0.7152, 0.0722))
        dst[i] =
          f[i] + d * c.chroma_strength + RGB(repeating: y * (c.luma_strength - c.chroma_strength))
      }
    }
    try progress(1)
    return dst
  }
}

enum NoiseGPU {
  private final class PipelineState: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState

    init?() {
      guard let device = MTLCreateSystemDefaultDevice(),
        let queue = device.makeCommandQueue(),
        let fn = device.makeDefaultLibrary()?.makeFunction(name: "cxoNoiseMix"),
        let pipeline = try? device.makeComputePipelineState(function: fn)
      else { return nil }
      self.device = device
      self.queue = queue
      self.pipeline = pipeline
    }
  }

  /// Phase 3: process-level lazy singleton (Swift static let uses dispatch_once, thread-safe).
  private static let shared = PipelineState()

  static func mix(_ a: LinearFrame, _ b: LinearFrame, _ shift: RGB, _ c: DenoiseConfig) throws
    -> Bool
  {
    let size = a.w * a.h * 12
    guard size >= 64 * 1024 * 1024, let state = shared, size <= state.device.maxBufferLength else {
      return false
    }
    // Bind mapped full-page spans only. The scalar path handles small frames.
    let page = Int(getpagesize())
    let length = (size + page - 1) / page * page
    guard
      let src = state.device.makeBuffer(
        bytesNoCopy: a.data, length: length, options: .storageModeShared, deallocator: nil),
      let dst = state.device.makeBuffer(
        bytesNoCopy: b.data, length: length, options: .storageModeShared, deallocator: nil),
      let command = state.queue.makeCommandBuffer(), let e = command.makeComputeCommandEncoder()
    else { return false }
    var params = [shift.x, shift.y, shift.z, c.luma_strength, c.chroma_strength]
    e.setComputePipelineState(state.pipeline)
    e.setBuffer(src, offset: 0, index: 0)
    e.setBuffer(dst, offset: 0, index: 1)
    e.setBytes(&params, length: 20, index: 2)
    e.dispatchThreads(
      MTLSize(width: a.w * a.h, height: 1, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
    e.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else { throw HookError.storage }
    return true
  }
}
