import Foundation
import CoreLocation
import ImageIO

/// 地名：照片里的 GPS → 反查地名（系统 CLGeocoder，要联网）。查到的存起来，同一个地方只查一次。
/// 不需要定位权限：只是拿照片自带的坐标去问。
final class PlaceNames {
    static let shared = PlaceNames()
    private let lock = NSLock()
    private var cache: [String: String]
    private var pending: Set<String> = []
    private let storeKey = "placeNames.v1"

    private init() {
        cache = UserDefaults.standard.dictionary(forKey: storeKey) as? [String: String] ?? [:]
    }

    static func coordinate(_ meta: [String: Any]) -> (lat: Double, lon: Double)? {
        guard let g = meta[kCGImagePropertyGPSDictionary as String] as? [String: Any],
              let lat = (g[kCGImagePropertyGPSLatitude as String] as? NSNumber)?.doubleValue,
              let lon = (g[kCGImagePropertyGPSLongitude as String] as? NSNumber)?.doubleValue else { return nil }
        let la = (g[kCGImagePropertyGPSLatitudeRef as String] as? String) == "S" ? -lat : lat
        let lo = (g[kCGImagePropertyGPSLongitudeRef as String] as? String) == "W" ? -lon : lon
        return (la, lo)
    }

    private static func id(_ lat: Double, _ lon: Double) -> String { String(format: "%.3f,%.3f", lat, lon) }

    func cached(lat: Double, lon: Double) -> String? {
        lock.lock(); defer { lock.unlock() }
        return cache[Self.id(lat, lon)]
    }

    /// 主线程调用：没查过就去查，查到以后回调（用来重画预览）
    func ensure(_ meta: [String: Any], then done: @escaping () -> Void) {
        guard let c = Self.coordinate(meta) else { return }
        let k = Self.id(c.lat, c.lon)
        lock.lock()
        let need = cache[k] == nil && !pending.contains(k)
        if need { pending.insert(k) }
        lock.unlock()
        guard need else { return }
        lookup(c.lat, c.lon, key: k) { found in if found { done() } }
    }

    /// 导出用：在后台线程里等最多几秒（不能在主线程调用）
    func resolveBlocking(_ meta: [String: Any], timeout: Double = 6) {
        guard !Thread.isMainThread, let c = Self.coordinate(meta), cached(lat: c.lat, lon: c.lon) == nil else { return }
        let k = Self.id(c.lat, c.lon)
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { self.lookup(c.lat, c.lon, key: k) { _ in sem.signal() } }
        _ = sem.wait(timeout: .now() + timeout)
    }

    private func lookup(_ lat: Double, _ lon: Double, key k: String, _ done: @escaping (Bool) -> Void) {
        CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: lat, longitude: lon)) { marks, _ in
            let name = marks?.first.flatMap { Self.format($0) }
            self.lock.lock()
            self.pending.remove(k)
            if let name { self.cache[k] = name }
            let snapshot = self.cache
            self.lock.unlock()
            if name != nil { UserDefaults.standard.set(snapshot, forKey: self.storeKey) }
            done(name != nil)
        }
    }

    /// 「金门国家游憩区, 旧金山」/「独克宗古城, 香格里拉市」：有景点用景点 + 城市，没有就城市 + 省
    private static func format(_ p: CLPlacemark) -> String? {
        let first = p.areasOfInterest?.first ?? p.locality ?? p.subAdministrativeArea
        let second = p.areasOfInterest?.first != nil ? (p.locality ?? p.administrativeArea) : (p.administrativeArea ?? p.country)
        var parts: [String] = []
        for s in [first, second].compactMap({ $0 }) where !s.isEmpty && !parts.contains(s) { parts.append(s) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
