import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OutputFormat { case jpeg, tiff }

// Substitute only Kotlin's calibration lookup. Require the actual bundled model alias.
enum IosBridgeKt {
    static func rawSupportsCamera(engine: Int, model: String, make: String) throws -> Bool {
        let url = URL(fileURLWithPath: "Assets/raw/batch-generated/cameras.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let rows = root?["cameras"] as? [[String: Any]]
        return rows?.contains { row in
            row["id"] as? String == "body-20006" && (row["models"] as? [String])?.contains(model) == true
        } == true
    }
}

@main
struct ImportTest {
    static func main() throws {
        let original = URL(fileURLWithPath: CommandLine.arguments[1])
        let tmp = URL(fileURLWithPath: CommandLine.arguments[2])
        let runtime = FilmRuntime()
        let input = try SourceImage(url: original)
        precondition(SourceImage.isRawType("public.data", ext: "3FR"))
        precondition(!SourceImage.isRawType("public.jpeg", ext: "jpg"))
        precondition(input.fileBytes == 211_619_840 && SourceImage.hasRawPayload(original))
        precondition(input.pixelSize == (8842, 11904))
        let thumb = try input.makeBuffer(maxEdge: 360, runtime: runtime, pipeline: .original)
        precondition(thumb.cameraRaw != nil && thumb.height == 360)
        let limited = try input.makeBuffer(maxEdge: 4096, runtime: runtime, pipeline: .original)
        precondition((limited.width, limited.height) == input.estimatedSize(maxEdge: 4096))
        let full = try input.makeBuffer(maxEdge: Int.max, runtime: runtime, pipeline: .original)
        precondition(full.cacheBacked && (full.width, full.height) == input.estimatedSize(maxEdge: 0))
        print("PASS 3FR: \(input.fileBytes!) B, ImageIO \(input.imageIOSize), LibRaw \(full.width)x\(full.height), limited \(limited.width)x\(limited.height)")

        // IFD0 JPEG strip in this exact fixture. A misleading extension must not turn it into RAW.
        let file = try FileHandle(forReadingFrom: original)
        defer { try? file.close() }
        try file.seek(toOffset: 210_546_688)
        let jpeg = try file.read(upToCount: 1_073_152)!
        let preview = tmp.appendingPathComponent("preview.3fr")
        try jpeg.write(to: preview)
        precondition(SourceImage.deliveredExtension(preview) == "jpg" && !SourceImage.hasRawPayload(preview))
        let old = try SourceImage(url: preview)
        precondition(!old.isRaw && old.pixelSize == (3888, 2918))
        let bitmap = try old.makeBuffer(maxEdge: Int.max, runtime: runtime, pipeline: .original)
        precondition((bitmap.width, bitmap.height) == old.pixelSize)

        // Isolate encoder dimensions from film processing with a synthetic full-size display buffer.
        let display = PixelBuffer(width: full.width, height: full.height,
                                  data: Data(count: full.width * full.height * 4), is16: false)
        for (name, buffer) in [("preview", bitmap), ("full", display)] {
            let url = tmp.appendingPathComponent(name + ".jpg")
            try Encoder.encode(buffer, to: url, format: .jpeg, quality: 98, properties: input.properties)
            guard let size = Encoder.encodedSize(url) else { fatalError("Missing JPEG dimensions") }
            precondition(size == (buffer.width, buffer.height))
            print("PASS encoded \(name): \(size.width)x\(size.height)")
        }
    }
}
