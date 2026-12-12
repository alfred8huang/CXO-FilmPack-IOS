import Foundation
import simd

setbuf(stdout, nil)
struct Identity: TileModel {
  var channels = 4
  func run(_ x: [Float]) throws -> [Float] {
    precondition(x.count == 4 * 512 * 512 && abs(x.last! - 0.04) < 0.0001)
    return Array(x.prefix(3 * 512 * 512))
  }
}
let f = try LinearFrame(1300, 900)
for i in 0..<f.w * f.h { f[i] = RGB(Float(i % 1300) / 325, Float(i / 1300) / 225, 0.57) }
var cfg = DenoiseConfig()
for i in 0...2 {
  cfg.enabled = i > 0
  let v = try Noise.apply(
    f, cfg, camera: i != 1, interactive: i == 2, iso: 100, model: { fatalError() },
    progress: { _ in fatalError() })
  precondition(v === f)
}
print("disabled / RAW9 / interactive bypass OK")
var err: Float = 0
for i in 0...4000 {
  let x = Float(i) / 1000
  err = max(err, abs(Noise.decode(Noise.encode(x, 10, 4), 10, 4) - x))
}
print("log max", err)
precondition(err < 0.00001)
cfg.luma_strength = 1
cfg.chroma_strength = 1
var tiles = 0
let v = try Noise.apply(
  f, cfg, camera: true, interactive: false, iso: 1600, model: { Identity() },
  progress: { if $0 < 1 { tiles += 1 } })
var delta: Float = 0
for i in 0..<f.w * f.h { delta = max(delta, simd_reduce_max(abs(v[i] - f[i]))) }
print("tiles", tiles, "max", delta)
precondition(delta < 0.00001 && tiles == 6)
let grid = try LinearFrame(800, 600)
let angle = 8.0 * Double.pi / 180
for y in 0..<600 {
  for x in 0..<800 {
    let u = Double(x - 400)
    let z = Double(y - 300)
    let a = u * cos(angle) + z * sin(angle)
    let b = z * cos(angle) - u * sin(angle)
    let line = min(abs(a.remainder(dividingBy: 70)), abs(b.remainder(dividingBy: 70))) < 2
    grid[y * 800 + x] = RGB(repeating: line ? 0.2 : 0.92)
  }
}
let solver = Lines()
let pose = try solver.solve(Proxy(grid, mm: 35))
print(pose)
let warp = try Warp(grid, pose, PerspectiveConfig(mode: .full, strength: 1, aspect: 1.5))
let target = try LinearFrame(warp.w, warp.h)
for y in 0..<warp.h {
  for x in 0..<warp.w {
    let u = warp.back * V(Double(x), Double(y), 1)
    precondition(
      u.x / u.z >= -1e-6 && u.y / u.z >= -1e-6 && u.x / u.z <= 799.000001 && u.y / u.z <= 599.000001
    )
    target[y * warp.w + x] = warp.sample(grid, x, y)
    precondition(target[y * warp.w + x].x > 0)
  }
}
let result = try solver.solve(Proxy(target, mm: 35))
print("residual", result, "crop", warp.w, warp.h)
precondition(abs(pose.roll_deg - 8) < 0.5 && abs(result.roll_deg) < 0.5 && result.confidence > 0)
// Project an orthogonal plane through K R K^-1, independently of the solver.
let lens = Proxy(grid, mm: 35).focal
let K = Mat(columns: (V(lens, 0, 0), V(0, lens, 0), V(399.5, 299.5, 1)))
let rz = simd_quatd(angle: 0.06, axis: V(0, 0, 1))
let rx = simd_quatd(angle: 0.12, axis: V(1, 0, 0))
let ry = simd_quatd(angle: -0.09, axis: V(0, 1, 0))
let project = K * Mat(rz * rx * ry) * K.inverse
for y in 0..<600 {
  for x in 0..<800 {
    let q = project.inverse * V(Double(x), Double(y), 1)
    let line =
      min(abs((q.x / q.z).remainder(dividingBy: 85)), abs((q.y / q.z).remainder(dividingBy: 85)))
      < 2
    grid[y * 800 + x] = RGB(repeating: line ? 0.25 : 0.92)
  }
}
let est = try solver.solve(Proxy(grid, mm: 35))
let rect = try Warp(grid, est, PerspectiveConfig(mode: .full, strength: 1))
print("projective", est)
let correct = rect.H * project
for i in 0...1 {
  let p = correct * V(400, 300, 1)
  let q = correct * (V(400, 300, 1) + (i == 0 ? V(250, 0, 0) : V(0, 250, 0)))
  let d = q / q.z - p / p.z
  let error = abs(atan(d[1 - i] / d[i])) * 180 / Double.pi
  print("residual axis", i, error)
  precondition(error < 0.5)
}
struct Tint: TileModel {
  let channels = 3
  func run(_ x: [Float]) throws -> [Float] {
    var y = x
    for i in 0..<512 * 512 {
      y[i] = x[i] * 0.75 + 0.13
      y[i + 512 * 512] = x[i + 512 * 512] * 0.92
    }
    return y
  }
}
let mixed = try Noise.apply(
  f, DenoiseConfig(enabled: true), camera: true, interactive: false, iso: 100, model: { Tint() },
  progress: { _ in })
var mean = V.zero
for i in 0..<f.w * f.h { mean += V(mixed[i] - f[i]) }
print("channel mean drift", mean / Double(f.w * f.h))
precondition(length(mean) / Double(f.w * f.h) < 1e-6)
let flat = try LinearFrame(320, 200)
let none = try solver.solve(Proxy(flat, mm: 0))
precondition(none.confidence == 0)
let centered = try Warp(flat, none, PerspectiveConfig(mode: .auto, aspect: 1))
let mid = centered.back * V(99.5, 99.5, 1)
precondition(abs(mid.x / mid.z - 159.5) < 0.001)
print("flat scene + centered crop OK")

// Framing remains active when auto perspective is off or its strength is zero.
precondition(!PerspectiveConfig().appliesGeometry)
let cropOnly = PerspectiveConfig(aspect: 1)
precondition(cropOnly.appliesGeometry && !cropOnly.correctsPerspective)
let square = try Warp(grid, pose, cropOnly)
precondition(square.w == 600 && square.h == 600)
let rotated = PerspectiveConfig(mode: .auto, strength: 0, rotation_deg: 8, zoom: 1.5)
precondition(rotated.appliesGeometry && !rotated.correctsPerspective)
let framing = try Warp(grid, pose, rotated)
precondition(abs(atan2(framing.H[0].y, framing.H[0].x) - angle) < 1e-8)
precondition(framing.w < 534 && framing.h < 401)
print("independent crop and rotation OK")
