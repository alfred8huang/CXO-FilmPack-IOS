import Foundation
import CxoShared

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

struct FilmDescription: Decodable {
    var title: String?
    var manufacturer: String?
    var type: String?
    var introduced: String?
    var discontinued: String?
    var description: String?
}

struct FilmEntry: Identifiable, Hashable {
    let id: String
    let token: String
    let name: String
    let shortName: String
    let brand: String
    let category: String
    let experimental: Bool
    let choice: FilmChoice

    static func == (a: FilmEntry, b: FilmEntry) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Owns the Kotlin engine and static catalogues. All decoding, plan preparation and bands use RenderQueue.
final class FilmRuntime: @unchecked Sendable {
    let engine: FilmEngine
    let assetsRoot: String
    let films: [FilmEntry]
    let categories: [String]
    let brands: [String]
    let descriptions: [String: FilmDescription]
    let grainIdentifiers: [String]
    let edgeDefects: [EdgeDefectChoice]
    let queue = DispatchQueue(label: "cxo.engine")
    let engineLock = NSLock()

    init() throws {
        guard let resources = Bundle.main.resourcePath else { throw AppError.message("找不到应用资源") }
        let root = resources + "/Assets"
        let grainPack = root + "/native-grain8-v1.cxograinpack"
        let hasGrain = FileManager.default.fileExists(atPath: grainPack)
        engine = try IosBridgeKt.makeEngine(assetsRoot: root, grainPackPath: hasGrain ? grainPack : nil)
        assetsRoot = root

        let loadedDescriptions: [String: FilmDescription]
        if let data = try? Data(contentsOf: URL(fileURLWithPath: root + "/film-descriptions-zh.json")),
           let d = try? JSONDecoder().decode([String: FilmDescription].self, from: data) {
            loadedDescriptions = d
        } else {
            loadedDescriptions = [:]
        }
        descriptions = loadedDescriptions

        let all = IosBridgeKt.filmsOf(engine: engine)
        films = all.map { choice in
            let brand = Self.normalizeBrand(
                rawManufacturer: loadedDescriptions[choice.token]?.manufacturer,
                name: choice.name,
                token: choice.token,
                category: choice.category
            )
            let shortName = Self.makeShortName(name: choice.name)
            return FilmEntry(
                id: choice.id,
                token: choice.token,
                name: choice.name,
                shortName: shortName,
                brand: brand,
                category: choice.category,
                experimental: choice.experimental,
                choice: choice
            )
        }

        var seenCats = Set<String>(); var cats: [String] = []
        for f in films where seenCats.insert(f.category).inserted { cats.append(f.category) }
        categories = cats

        var brandCounts: [String: Int] = [:]
        for f in films { brandCounts[f.brand, default: 0] += 1 }
        brands = brandCounts.keys.sorted { a, b in
            let aTail = (a == "电影风格" || a == "其他")
            let bTail = (b == "电影风格" || b == "其他")
            if aTail != bTail { return !aTail }
            let ca = brandCounts[a] ?? 0
            let cb = brandCounts[b] ?? 0
            if ca != cb { return ca > cb }
            return a.localizedStandardCompare(b) == .orderedAscending
        }

        grainIdentifiers = engine.grainAvailable ? engine.grainIdentifiers() : []
        edgeDefects = engine.edgeDefects()
    }

    var grainAvailable: Bool { engine.grainAvailable }

    private static func normalizeBrand(rawManufacturer: String?, name: String, token: String, category: String) -> String {
        let m = (rawManufacturer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerM = m.lowercased()
        let lowerName = name.lowercased()
        let lowerToken = token.lowercased()

        if lowerM.contains("fuji") || lowerName.hasPrefix("fuji") || lowerToken.hasPrefix("fuji") { return "Fujifilm" }
        if lowerM.contains("kodak") || m.contains("柯达") || lowerName.hasPrefix("kodak") || lowerToken.hasPrefix("kodak") { return "Kodak" }
        if lowerM.contains("ilford") || m.contains("伊尔福") || m.contains("依尔福") || lowerName.hasPrefix("ilford") || lowerToken.hasPrefix("ilford") { return "Ilford" }
        if lowerM.contains("polaroid") || m.contains("宝丽来") || lowerM.contains("impossible") || lowerName.hasPrefix("polaroid") || lowerToken.hasPrefix("polaroid") || lowerToken.hasPrefix("impossible") { return "Polaroid" }
        if lowerM.contains("lomo") || lowerName.hasPrefix("lomo") || lowerToken.hasPrefix("lomo") { return "Lomography" }
        if lowerM.contains("agfa") || m.contains("爱克发") || lowerName.hasPrefix("agfa") || lowerToken.hasPrefix("agfa") { return "Agfa" }
        if lowerM.contains("rollei") || m.contains("禄来") || m.contains("䘵来") || lowerName.hasPrefix("rollei") || lowerToken.hasPrefix("rollei") { return "Rollei" }
        if lowerM.contains("foma") || m.contains("福尔玛") || lowerName.hasPrefix("foma") || lowerToken.hasPrefix("foma") { return "Foma" }
        if lowerM.contains("adox") || lowerName.hasPrefix("adox") || lowerToken.hasPrefix("adox") { return "Adox" }
        if lowerM.contains("bergger") || lowerName.hasPrefix("bergger") || lowerToken.hasPrefix("bergger") { return "Bergger" }
        if lowerToken.hasPrefix("cine") || category.contains("电影") || category.contains("创意") { return "电影风格" }
        if !m.isEmpty { return m }
        return "其他"
    }

    private static func makeShortName(name: String) -> String {
        let prefixes = [
            "Fujifilm ", "Fuji ", "Kodak ", "Ilford ", "Polaroid ",
            "Agfa ", "Rollei ", "Foma ", "Adox ",
            "Lomography ", "Lomo ", "Bergger ", "Impossible "
        ]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes {
            if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty && rest.rangeOfCharacter(from: .letters) != nil {
                    return rest
                }
            }
        }
        return trimmed
    }
}
