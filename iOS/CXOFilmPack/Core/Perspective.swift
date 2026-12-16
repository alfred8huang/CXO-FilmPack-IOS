import CoreML
import Foundation
import simd

typealias V = SIMD3<Double>
typealias Mat = simd_double3x3
private let deg = Double.pi / 180
struct PerspectiveConfig: Codable {
  enum Mode: String, Codable { case off, vertical, horizontal, full, auto, manual }
  var mode: Mode = .off
  var strength = 0.85
  var manual_pitch: Double? = nil, manual_roll: Double? = nil, manual_yaw: Double? = nil
  var rotation_deg = 0.0
  var quarter_turns = 0
  var auto_crop = true
  var aspect: Double? = nil
  var zoom = 1.0, pan_x = 0.0, pan_y = 0.0

  enum CodingKeys: String, CodingKey {
    case mode, strength, manual_pitch, manual_roll, manual_yaw
    case rotation_deg, quarter_turns, auto_crop, aspect, zoom, pan_x, pan_y
  }

  init(
    mode: Mode = .off,
    strength: Double = 0.85,
    manual_pitch: Double? = nil,
    manual_roll: Double? = nil,
    manual_yaw: Double? = nil,
    rotation_deg: Double = 0.0,
    quarter_turns: Int = 0,
    auto_crop: Bool = true,
    aspect: Double? = nil,
    zoom: Double = 1.0,
    pan_x: Double = 0.0,
    pan_y: Double = 0.0
  ) {
    self.mode = mode
    self.strength = strength
    self.manual_pitch = manual_pitch
    self.manual_roll = manual_roll
    self.manual_yaw = manual_yaw
    self.rotation_deg = rotation_deg
    self.quarter_turns = quarter_turns
    self.auto_crop = auto_crop
    self.aspect = aspect
    self.zoom = zoom
    self.pan_x = pan_x
    self.pan_y = pan_y
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .off
    strength = try c.decodeIfPresent(Double.self, forKey: .strength) ?? 0.85
    manual_pitch = try c.decodeIfPresent(Double.self, forKey: .manual_pitch)
    manual_roll = try c.decodeIfPresent(Double.self, forKey: .manual_roll)
    manual_yaw = try c.decodeIfPresent(Double.self, forKey: .manual_yaw)
    rotation_deg = try c.decodeIfPresent(Double.self, forKey: .rotation_deg) ?? 0.0
    quarter_turns = try c.decodeIfPresent(Int.self, forKey: .quarter_turns) ?? 0
    auto_crop = try c.decodeIfPresent(Bool.self, forKey: .auto_crop) ?? true
    aspect = try c.decodeIfPresent(Double.self, forKey: .aspect)
    zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1.0
    pan_x = try c.decodeIfPresent(Double.self, forKey: .pan_x) ?? 0.0
    pan_y = try c.decodeIfPresent(Double.self, forKey: .pan_y) ?? 0.0
  }

  var normalizedQuarterTurns: Int {
    ((quarter_turns % 4) + 4) % 4
  }

  var hasManualAngles: Bool {
    (manual_pitch ?? 0) != 0 || (manual_roll ?? 0) != 0 || (manual_yaw ?? 0) != 0
  }

  var correctsPerspective: Bool {
    switch mode {
    case .off: return false
    case .manual: return hasManualAngles
    case .vertical, .horizontal, .full, .auto: return strength != 0
    }
  }

  var needsPoseAnalysis: Bool {
    guard correctsPerspective, mode != .manual else { return false }
    let needsPitch = mode != .horizontal && manual_pitch == nil
    let needsYaw = mode != .vertical && manual_yaw == nil
    let needsRoll = manual_roll == nil
    return needsPitch || needsYaw || needsRoll
  }

  var appliesGeometry: Bool {
    correctsPerspective || rotation_deg != 0 || normalizedQuarterTurns != 0
      || aspect != nil || zoom != 1 || pan_x != 0 || pan_y != 0
  }
}
struct Pose {
  var pitch_deg = 0.0, roll_deg = 0.0, yaw_deg = 0.0, focal_length_px = 0.0, confidence = 0.0
}
struct Proxy {
  let w, h: Int, pixels: [Float], focal: Double
  init(_ f: LinearFrame, mm: Double) {
    let scale = min(1, 1024 / Double(max(f.w, f.h)))
    w = max(2, Int((Double(f.w) * scale).rounded()))
    h = max(2, Int((Double(f.h) * scale).rounded()))
    focal = hypot(Double(w), Double(h)) * (mm > 0 ? mm : 35) / hypot(36, 24)
    var a = [Float]()
    a.reserveCapacity(w * h)
    for y in 0..<h {
      let j0 = min(f.h - 1, y * f.h / h)
      let j1 = max(j0 + 1, min(f.h, (y + 1) * f.h / h))
      for x in 0..<w {
        let i0 = min(f.w - 1, x * f.w / w)
        let i1 = max(i0 + 1, min(f.w, (x + 1) * f.w / w))
        var sum: Float = 0
        var count: Float = 0
        for j in j0..<j1 {
          for i in i0..<i1 {
            sum += dot(f[j * f.w + i], RGB(0.2126, 0.7152, 0.0722))
            count += 1
          }
        }
        a.append(count > 0 ? sum / count : 0)
      }
    }
    pixels = a
  }
}
protocol PerspectiveSolver { func solve(_ p: Proxy) throws -> Pose }
// Adapter for a converted GeoCalib wrapper with normalized NCHW proxy input
// and a four-element [pitch,roll,yaw,confidence] output in CXO coordinates.
struct GeoCalib: PerspectiveSolver {
  let model: MLModel
  func solve(_ p: Proxy) throws -> Pose {
    let a = try MLMultiArray(shape: [1, 3, 512, 512], dataType: .float32)
    let ptr = a.dataPointer.assumingMemoryBound(to: Float.self)
    for y in 0..<512 {
      for x in 0..<512 {
        for c in 0..<3 {
          ptr[(c * 512 + y) * 512 + x] = p.pixels[(y * p.h / 512) * p.w + x * p.w / 512]
        }
      }
    }
    let input = try MLDictionaryFeatureProvider(dictionary: ["input": a])
    guard let b = try model.prediction(from: input).featureValue(for: "pose")?.multiArrayValue,
      b.count == 4
    else { throw HookError.shape }
    return Pose(
      pitch_deg: b[0].doubleValue, roll_deg: b[1].doubleValue, yaw_deg: b[2].doubleValue,
      focal_length_px: p.focal, confidence: b[3].doubleValue)
  }
}

struct Lines: PerspectiveSolver {
  var fallback: PerspectiveSolver? = nil
  // LSD variant. Grow aligned level-line regions in descending contrast
  // order, fit their inertia axes, reject sparse and insignificant rectangles.
  func segments(_ p: Proxy) -> [V] {
    let w = p.w
    let h = p.h
    var a = p.pixels
    for step in [1, w, 1, w] {
      let src = a
      for y in 1..<h - 1 {
        for x in 1..<w - 1 {
          let i = y * w + x
          a[i] = (src[i - step] + 2 * src[i] + src[i + step]) * 0.25
        }
      }
    }
    var normal = [SIMD2<Double>](repeating: .zero, count: w * h)
    var seeds = [(Int, Double)]()
    for y in 0..<h - 1 {
      for x in 0..<w - 1 {
        let i = y * w + x
        let d = Double(a[i + w + 1] - a[i])
        let e = Double(a[i + 1] - a[i + w])
        let g = SIMD2(d + e, d - e)
        let mag = length(g)
        if mag > 0.035 {
          normal[i] = g / mag
          seeds.append((i, mag))
        }
      }
    }
    seeds.sort { $0.1 > $1.1 }
    var lines = [(Double, V)]()
    for (s, _) in seeds where normal[s] != .zero {
      var region = [s]
      var k = 0
      var n = normal[s]
      normal[s] = .zero
      while k < region.count {
        let i = region[k]
        let x = i % w
        let y = i / w
        let dir = normalize(n)
        k += 1
        for j in max(0, y - 1)...min(h - 1, y + 1) {
          for u in max(0, x - 1)...min(w - 1, x + 1) {
            let r = j * w + u
            if dot(normal[r], dir) > 0.9238795 {
              n += normal[r]
              normal[r] = .zero
              region.append(r)
            }
          }
        }
      }
      if region.count < 16 { continue }
      var center = SIMD2<Double>.zero
      func pt(_ i: Int) -> SIMD2<Double> { SIMD2(Double(i % w) + 0.5, Double(i / w) + 0.5) }
      for i in region { center += pt(i) }
      center /= Double(region.count)
      var xx = 0.0
      var yy = 0.0
      var xy = 0.0
      for i in region {
        let v = pt(i) - center
        xx += v.x * v.x
        yy += v.y * v.y
        xy += v.x * v.y
      }
      let angle = 0.5 * atan2(2 * xy, xx - yy)
      let t = SIMD2(cos(angle), sin(angle))
      let r = SIMD2(-t.y, t.x)
      var low = 0.0
      var high = 0.0
      var radius = 0.0
      for i in region {
        let v = pt(i) - center
        let z = dot(v, t)
        low = min(low, z)
        high = max(high, z)
        radius = max(radius, abs(dot(v, r)))
      }
      let len = high - low
      let area = len * max(1, 2 * radius)
      let density = min(1, Double(region.count) / area)
      let score = Double(region.count) * log(density / 0.125) - 2.5 * log(Double(w * h))
      if len < max(16, Double(max(w, h)) * 0.035) || density < 0.45 || score < 0
        || radius > len * 0.06
      {
        continue
      }
      let c = center - SIMD2(Double(w - 1) / 2, Double(h - 1) / 2)
      lines.append((len, V(r.x, r.y, -dot(c, r) / p.focal)))
    }
    return lines.sorted { $0.0 > $1.0 }.prefix(256).map { $0.1 }
  }
  func vp(_ lines: [V], axis: Int) -> (V, Double)? {
    guard lines.count >= 2 else { return nil }
    var best = [V]()
    var seed: UInt64 = 17
    func pick() -> V {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1
      return lines[Int(seed >> 32) % lines.count]
    }
    for _ in 0..<384 {
      let a = pick()
      let b = pick()
      let d = cross(a, b)
      if length(d) < 0.025 { continue }
      let v = normalize(d)
      if abs(v[axis]) < 0.62 { continue }
      let group = lines.filter { abs(dot($0, v)) < 0.012 }
      if group.count > best.count { best = group }
    }
    guard best.count >= 2 else { return nil }
    // Least squares in the homogeneous chart v[axis] = 1 (infinite VPs included).
    var aa = 0.0
    var ab = 0.0
    var bb = 0.0
    var ac = 0.0
    var bc = 0.0
    for l in best {
      let a = l[1 - axis]
      let b = l.z
      let c = l[axis]
      aa += a * a
      ab += a * b
      bb += b * b
      ac += a * c
      bc += b * c
    }
    let det = aa * bb - ab * ab
    guard det > 1e-8 else { return nil }
    var v = V.zero
    v[axis] = 1
    v[1 - axis] = (ab * bc - bb * ac) / det
    v.z = (ab * ac - aa * bc) / det
    return (normalize(v), Double(best.count) / Double(max(4, lines.count)))
  }
  func solve(_ p: Proxy) throws -> Pose {
    let l = segments(p)
    let vertical = vp(l.filter { abs($0.x) > 0.75 }, axis: 1)
    let horizontal = vp(l.filter { abs($0.y) > 0.75 }, axis: 0)
    if l.count < 4 || (vertical == nil && horizontal == nil), let fallback {
      return try fallback.solve(p)
    }
    var result = Pose(focal_length_px: p.focal)
    var roll = 0.0
    var pitch = 0.0
    if let (v, c) = vertical {
      roll = atan2(-v.x, v.y)
      pitch = asin(v.z)
      result.confidence = c
    } else if let (v, _) = horizontal {
      roll = atan2(v.y, v.x)
    }
    if let (v, c) = horizontal {
      let a = rotation(0, pitch, roll).transpose * v
      result.yaw_deg = atan2(-a.z, a.x) / deg
      result.confidence = vertical == nil ? c : (c + result.confidence) / 2
    }
    result.roll_deg = roll / deg
    result.pitch_deg = pitch / deg
    return result
  }
}
private func rotation(_ yaw: Double, _ pitch: Double, _ roll: Double) -> Mat {
  let z = simd_quatd(angle: roll, axis: V(0, 0, 1))
  let x = simd_quatd(angle: pitch, axis: V(1, 0, 0))
  let y = simd_quatd(angle: yaw, axis: V(0, 1, 0))
  return Mat(z * x * y)
}
struct Warp {
  let H: Mat, back: Mat
  let w, h: Int

  struct FrameLayout {
    let homography: Mat
    let rotBack: Mat
    let rotWidth: Double
    let rotHeight: Double
    let aspect: Double
    let best: V
    let A: [V]
    let b: [Double]
    let autoCrop: Bool
  }

  static func computeLayout(
    width rawWidth: Double, height rawHeight: Double, _ pose: Pose, _ c: PerspectiveConfig
  ) throws -> FrameLayout {
    let qt = c.normalizedQuarterTurns
    let width = (qt % 2 == 1) ? rawHeight : rawWidth
    let height = (qt % 2 == 1) ? rawWidth : rawHeight
    let aspect = c.aspect ?? width / height
    guard (0...1).contains(c.strength), (0.05...20).contains(aspect), (1...50).contains(c.zoom),
      [c.pan_x, c.pan_y].allSatisfy({ abs($0) <= 1 }), pose.focal_length_px > 0
    else { throw HookError.invalid }

    let (posePitch, poseYaw, poseRoll): (Double, Double, Double) = {
      switch qt {
      case 1: return (-pose.yaw_deg, pose.pitch_deg, pose.roll_deg)
      case 2: return (-pose.pitch_deg, -pose.yaw_deg, pose.roll_deg)
      case 3: return (pose.yaw_deg, -pose.pitch_deg, pose.roll_deg)
      default: return (pose.pitch_deg, pose.yaw_deg, pose.roll_deg)
      }
    }()

    let pitch = c.correctsPerspective
      ? (c.manual_pitch ?? ((c.mode == .horizontal || c.mode == .manual) ? 0 : posePitch)) : 0
    let yaw = c.correctsPerspective
      ? (c.manual_yaw ?? ((c.mode == .vertical || c.mode == .manual) ? 0 : poseYaw)) : 0
    let roll = c.correctsPerspective
      ? (c.manual_roll ?? (c.mode == .manual ? 0 : poseRoll)) : 0
    guard [pitch, yaw, roll, c.rotation_deg].allSatisfy({ abs($0) <= 45 }) else {
      throw HookError.unsafeWarp
    }

    let t = (c.mode == .manual ? 1.0 : c.strength) * deg
    let R = rotation(0, 0, c.rotation_deg * deg) * rotation(yaw * t, pitch * t, roll * t).transpose
    let k = Mat(
      columns: (
        V(pose.focal_length_px, 0, 0), V(0, pose.focal_length_px, 0),
        V((width - 1) / 2, (height - 1) / 2, 1)
      ))
    let m = k * R * k.inverse
    var quad = [V]()
    for p in [V(0, 0, 1), V(width - 1, 0, 1), V(width - 1, height - 1, 1), V(0, height - 1, 1)] {
      let a = m * p
      guard a.z > 0.05 else { throw HookError.unsafeWarp }
      quad.append(a / a.z)
    }
    // LP variables (center x, center y, half height). Each side bounds
    // the support function of the aspect-locked rectangle. Enumerate vertices.
    var A = [V]()
    var b = [Double]()
    for i in 0..<4 {
      let p = quad[i]
      let d = quad[(i + 1) % 4] - p
      A.append(V(d.y, -d.x, abs(d.y) * aspect + abs(d.x)))
      b.append(d.y * p.x - d.x * p.y)
    }
    var best = V.zero
    if c.auto_crop {
      var vertices = [V]()
      for i in 0..<4 {
        let j = (i + 1) % 4
        let l = (i + 2) % 4
        let a = Mat(rows: [A[i], A[j], A[l]])
        if abs(a.determinant) < 1e-8 { continue }
        let v = a.inverse * V(b[i], b[j], b[l])
        if v.z > 0 && (0..<4).allSatisfy({ dot(A[$0], v) <= b[$0] + 1e-6 }) { vertices.append(v) }
      }
      if let largest = vertices.map({ $0.z }).max() {
        let ties = vertices.filter { abs($0.z - largest) < 1e-7 }
        best = ties.reduce(V.zero, +) / Double(ties.count)
      }
    } else {
      best = V((width - 1) / 2, (height - 1) / 2, min(height - 1, (width - 1) / aspect) / 2)
    }
    guard best.z > 0 else { throw HookError.unsafeWarp }

    let rotBack: Mat
    switch qt {
    case 1:
      rotBack = Mat(columns: (V(0, -1, 0), V(1, 0, 0), V(0, rawHeight - 1, 1)))
    case 2:
      rotBack = Mat(columns: (V(-1, 0, 0), V(0, -1, 0), V(rawWidth - 1, rawHeight - 1, 1)))
    case 3:
      rotBack = Mat(columns: (V(0, 1, 0), V(-1, 0, 0), V(rawWidth - 1, 0, 1)))
    default:
      rotBack = matrix_identity_double3x3
    }
    return FrameLayout(
      homography: m, rotBack: rotBack, rotWidth: width, rotHeight: height, aspect: aspect,
      best: best, A: A, b: b, autoCrop: c.auto_crop
    )
  }

  private static func xPanBounds(layout: FrameLayout, half: Double, atY y: Double) -> (Double, Double) {
    if layout.autoCrop {
      var minX = -Double.greatestFiniteMagnitude
      var maxX = Double.greatestFiniteMagnitude
      for i in 0..<4 {
        let rhs = layout.b[i] - layout.A[i].z * half - layout.A[i].y * y
        let ax = layout.A[i].x
        if ax > 1e-8 {
          maxX = min(maxX, rhs / ax)
        } else if ax < -1e-8 {
          minX = max(minX, rhs / ax)
        }
      }
      return (min(minX, layout.best.x), max(maxX, layout.best.x))
    } else {
      let halfW = half * layout.aspect
      return (min(layout.best.x, halfW), max(layout.best.x, (layout.rotWidth - 1) - halfW))
    }
  }

  private static func yPanBounds(layout: FrameLayout, half: Double, atX x: Double) -> (Double, Double) {
    if layout.autoCrop {
      var minY = -Double.greatestFiniteMagnitude
      var maxY = Double.greatestFiniteMagnitude
      for i in 0..<4 {
        let rhs = layout.b[i] - layout.A[i].z * half - layout.A[i].x * x
        let ay = layout.A[i].y
        if ay > 1e-8 {
          maxY = min(maxY, rhs / ay)
        } else if ay < -1e-8 {
          minY = max(minY, rhs / ay)
        }
      }
      return (min(minY, layout.best.y), max(maxY, layout.best.y))
    } else {
      return (min(layout.best.y, half), max(layout.best.y, (layout.rotHeight - 1) - half))
    }
  }

  static func resolveCenter(
    layout: FrameLayout, half: Double, panX: Double, panY: Double
  ) -> (cx: Double, cy: Double) {
    let (minX, maxX) = xPanBounds(layout: layout, half: half, atY: layout.best.y)
    let cx = panX >= 0
      ? layout.best.x + (maxX - layout.best.x) * panX
      : layout.best.x + (layout.best.x - minX) * panX
    let (minY, maxY) = yPanBounds(layout: layout, half: half, atX: cx)
    let cy = panY >= 0
      ? layout.best.y + (maxY - layout.best.y) * panY
      : layout.best.y + (layout.best.y - minY) * panY
    return (cx, cy)
  }

  private static func solvePan(
    layout: FrameLayout, half: Double, targetCX: Double, targetCY: Double
  ) -> (panX: Double, panY: Double) {
    let (minX, maxX) = xPanBounds(layout: layout, half: half, atY: layout.best.y)
    let rawPanX: Double
    if targetCX >= layout.best.x {
      rawPanX = (maxX - layout.best.x > 1e-6) ? (targetCX - layout.best.x) / (maxX - layout.best.x) : 0
    } else {
      rawPanX = (layout.best.x - minX > 1e-6) ? (targetCX - layout.best.x) / (layout.best.x - minX) : 0
    }
    let panX = min(1.0, max(-1.0, rawPanX))
    let resolvedCX = panX >= 0
      ? layout.best.x + (maxX - layout.best.x) * panX
      : layout.best.x + (layout.best.x - minX) * panX
    let (minY, maxY) = yPanBounds(layout: layout, half: half, atX: resolvedCX)
    let rawPanY: Double
    if targetCY >= layout.best.y {
      rawPanY = (maxY - layout.best.y > 1e-6) ? (targetCY - layout.best.y) / (maxY - layout.best.y) : 0
    } else {
      rawPanY = (layout.best.y - minY > 1e-6) ? (targetCY - layout.best.y) / (layout.best.y - minY) : 0
    }
    let panY = min(1.0, max(-1.0, rawPanY))
    return (panX, panY)
  }

  /// Maps an existing cropped `PerspectiveConfig` into a normalized `(x, y, width, height)` crop box
  /// inside the uncropped (perspective-corrected & rotated) canvas `[0, 1] x [0, 1]`.
  static func cropBoxInUncroppedFrame(
    sourceSize: (width: Double, height: Double),
    pose: Pose,
    config: PerspectiveConfig
  ) -> (x: Double, y: Double, width: Double, height: Double) {
    var effectivePose = pose
    if effectivePose.focal_length_px <= 0 {
      effectivePose.focal_length_px = hypot(sourceSize.width, sourceSize.height) * 35.0 / hypot(36.0, 24.0)
    }
    var baseConfig = config
    baseConfig.aspect = nil
    baseConfig.zoom = 1.0
    baseConfig.pan_x = 0.0
    baseConfig.pan_y = 0.0

    guard
      let baseLayout = try? computeLayout(width: sourceSize.width, height: sourceSize.height, effectivePose, baseConfig),
      let cropLayout = try? computeLayout(width: sourceSize.width, height: sourceSize.height, effectivePose, config)
    else {
      return (0, 0, 1, 1)
    }

    let baseHalfH = baseLayout.best.z
    let baseHalfW = baseHalfH * baseLayout.aspect
    let baseMinX = baseLayout.best.x - baseHalfW
    let baseMinY = baseLayout.best.y - baseHalfH

    let cropHalfH = cropLayout.best.z / max(1.0, config.zoom)
    let cropHalfW = cropHalfH * cropLayout.aspect
    let center = resolveCenter(layout: cropLayout, half: cropHalfH, panX: config.pan_x, panY: config.pan_y)

    let nw = min(1.0, max(0.05, cropHalfW / max(1e-6, baseHalfW)))
    let nh = min(1.0, max(0.05, cropHalfH / max(1e-6, baseHalfH)))
    let nx = min(1.0 - nw, max(0.0, ((center.cx - cropHalfW) - baseMinX) / max(1e-6, 2.0 * baseHalfW)))
    let ny = min(1.0 - nh, max(0.0, ((center.cy - cropHalfH) - baseMinY) / max(1e-6, 2.0 * baseHalfH)))
    return (nx, ny, nw, nh)
  }

  /// Exact inverse solver mapping a normalized crop box (in the uncropped or currently rendered image
  /// coordinates) back to `PerspectiveConfig`'s `(aspect, zoom, pan_x, pan_y)` parameters.
  static func solveCrop(
    box: (midX: Double, midY: Double, width: Double, height: Double),
    sourceSize: (width: Double, height: Double),
    pose: Pose,
    current: PerspectiveConfig,
    explicitAspect: Double?,
    isFreeAspect: Bool
  ) -> (aspect: Double?, zoom: Double, panX: Double, panY: Double) {
    let bw = max(0.05, min(1.0, box.width))
    let bh = max(0.05, min(1.0, box.height))
    let ox = box.midX - 0.5
    let oy = box.midY - 0.5

    var effectivePose = pose
    if effectivePose.focal_length_px <= 0 {
      effectivePose.focal_length_px = hypot(sourceSize.width, sourceSize.height) * 35.0 / hypot(36.0, 24.0)
    }

    if let oldLayout = try? computeLayout(width: sourceSize.width, height: sourceSize.height, effectivePose, current) {
      let oldAspect = oldLayout.aspect
      let oldHalf = oldLayout.best.z / max(1.0, current.zoom)
      let oldCenter = resolveCenter(layout: oldLayout, half: oldHalf, panX: current.pan_x, panY: current.pan_y)

      let targetCX = oldCenter.cx + ox * (2.0 * oldHalf * oldAspect)
      let targetCY = oldCenter.cy + oy * (2.0 * oldHalf)
      let targetHalfH = oldHalf * bh
      let boxAspect = min(20.0, max(0.05, (bw * oldAspect) / bh))
      let newAspectOpt: Double?
      if let explicit = explicitAspect {
        newAspectOpt = explicit
      } else if isFreeAspect {
        newAspectOpt = abs(boxAspect - oldAspect) < 0.004 ? nil : boxAspect
      } else {
        newAspectOpt = current.aspect
      }

      var nextConfig = current
      nextConfig.aspect = newAspectOpt
      if let newLayout = try? computeLayout(width: sourceSize.width, height: sourceSize.height, effectivePose, nextConfig) {
        let nextZoom = min(50.0, max(1.0, newLayout.best.z / max(1e-6, targetHalfH)))
        let newHalf = newLayout.best.z / nextZoom
        let pan = solvePan(layout: newLayout, half: newHalf, targetCX: targetCX, targetCY: targetCY)
        return (newAspectOpt, nextZoom, pan.panX, pan.panY)
      }
    }

    let scale = min(bw, bh)
    let oldZoom = max(1.0, current.zoom)
    let nextZoom = min(50.0, max(1.0, oldZoom / scale))
    let denom = 1.0 - 1.0 / nextZoom
    let oldSpan = 1.0 - 1.0 / oldZoom
    let panX = denom > 1e-6 ? min(1.0, max(-1.0, (oldSpan * current.pan_x + 2.0 * ox / oldZoom) / denom)) : 0.0
    let panY = denom > 1e-6 ? min(1.0, max(-1.0, (oldSpan * current.pan_y + 2.0 * oy / oldZoom) / denom)) : 0.0
    return (explicitAspect ?? current.aspect, nextZoom, panX, panY)
  }

  init(_ f: LinearFrame, _ pose: Pose, _ c: PerspectiveConfig) throws {
    let layout = try Self.computeLayout(width: Double(f.w), height: Double(f.h), pose, c)
    H = layout.homography
    let aspect = layout.aspect
    let half = layout.best.z / c.zoom
    let center = Self.resolveCenter(layout: layout, half: half, panX: c.pan_x, panY: c.pan_y)
    let scale = min(2 * half, min(layout.rotHeight - 1, (layout.rotWidth - 1) / aspect))
    w = max(2, Int((scale * aspect).rounded()) + 1)
    h = max(2, Int(scale.rounded()) + 1)
    let x = center.cx - half * aspect
    let y = center.cy - half
    back =
      layout.rotBack
      * layout.homography.inverse
      * Mat(
        columns: (
          V(2 * half * aspect / Double(w - 1), 0, 0), V(0, 2 * half / Double(h - 1), 0), V(x, y, 1)
        ))
  }
  func sample(_ f: LinearFrame, _ x: Int, _ y: Int) -> RGB {
    let u = back * V(Double(x), Double(y), 1)
    let a = min(Double(f.w - 1), max(0, u.x / u.z))
    let b = min(Double(f.h - 1), max(0, u.y / u.z))
    let i = Int(a)
    let j = Int(b)
    func weights(_ t: Float) -> SIMD4<Float> {
      let s = t * t
      let r = s * t
      return SIMD4(
        -0.5 * t + s - 0.5 * r, 1 - 2.5 * s + 1.5 * r, 0.5 * t + 2 * s - 1.5 * r, 0.5 * r - 0.5 * s)
    }
    let wx = weights(Float(a - Double(i)))
    let wy = weights(Float(b - Double(j)))
    var v = RGB.zero
    for k in 0..<4 {
      let row = min(f.h - 1, max(0, j + k - 1)) * f.w
      for l in 0..<4 { v += f[row + min(f.w - 1, max(0, i + l - 1))] * (wx[l] * wy[k]) }
    }
    return simd_clamp(v, .zero, RGB(repeating: 1))
  }
}
