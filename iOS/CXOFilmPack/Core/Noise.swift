import Compression
import CoreML
import CryptoKit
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
  var byteCount: Int { bytes }

  /// Allocates an independent mutable `LinearFrame` containing an exact copy of this frame's pixels.
  func makeMutableCopy() throws -> LinearFrame {
    let copy = try LinearFrame(w, h)
    memcpy(copy.data, data, w * h * 12)
    return copy
  }

  /// Publishes an immutable, read-only snapshot suitable for stage caching without sharing mutable pointers.
  func snapshot() throws -> FrozenLinearFrame {
    try FrozenLinearFrame(copying: self)
  }

  subscript(i: Int) -> RGB {
    get { RGB(data[i * 3], data[i * 3 + 1], data[i * 3 + 2]) }
    set {
      data[i * 3] = newValue.x
      data[i * 3 + 1] = newValue.y
      data[i * 3 + 2] = newValue.z
    }
  }
}

/// Immutable, read-only snapshot of a `LinearFrame` for stage caching.
/// Never exposes an `UnsafeMutablePointer` so downstream in-place writes cannot pollute cached stages.
final class FrozenLinearFrame: @unchecked Sendable {
  let w: Int
  let h: Int
  let byteCount: Int
  private let storage: UnsafePointer<Float>
  private let isMapped: Bool

  init(copying frame: LinearFrame) throws {
    let pixelBytes = frame.w * frame.h * 12
    let page = Int(getpagesize())
    let allocBytes = pixelBytes < 64 * 1024 * 1024 ? pixelBytes : ((pixelBytes + page - 1) / page) * page
    let rawPtr: UnsafeMutablePointer<Float>
    let mapped: Bool
    if allocBytes < 64 * 1024 * 1024 {
      rawPtr = .allocate(capacity: frame.w * frame.h * 3)
      mapped = false
    } else {
      var path = (NSTemporaryDirectory() + "cxo-stage-XXXXXX").utf8CString
      let fd = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
      guard fd >= 0 else { throw HookError.storage }
      _ = path.withUnsafeBufferPointer { unlink($0.baseAddress!) }
      defer { close(fd) }
      var reservation = fstore_t(
        fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
        fst_length: off_t(allocBytes), fst_bytesalloc: 0)
      guard fcntl(fd, F_PREALLOCATE, &reservation) == 0, ftruncate(fd, off_t(allocBytes)) == 0,
        let p = mmap(nil, allocBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED
      else { throw HookError.storage }
      rawPtr = p.bindMemory(to: Float.self, capacity: frame.w * frame.h * 3)
      mapped = true
    }
    memcpy(rawPtr, frame.data, pixelBytes)
    self.w = frame.w
    self.h = frame.h
    self.byteCount = allocBytes
    self.storage = UnsafePointer(rawPtr)
    self.isMapped = mapped
  }

  deinit {
    let mutable = UnsafeMutablePointer(mutating: storage)
    if isMapped {
      munmap(mutable, byteCount)
    } else {
      mutable.deallocate()
    }
  }

  /// Creates an independent writable `LinearFrame` from this read-only snapshot.
  func makeMutableCopy() throws -> LinearFrame {
    let copy = try LinearFrame(w, h)
    memcpy(copy.data, storage, w * h * 12)
    return copy
  }

  /// Read-only indexed pixel access for verification and diagnostics.
  subscript(i: Int) -> RGB {
    RGB(storage[i * 3], storage[i * 3 + 1], storage[i * 3 + 2])
  }
}

enum ModelSource: String, Equatable, Sendable {
  case external
  case bundled
  case missing

  var isInstalled: Bool { self != .missing }

  var displayLabel: String {
    switch self {
    case .external: "已外置"
    case .bundled: "内置"
    case .missing: "未安装"
    }
  }
}

struct ModelSpec: Decodable, Equatable, Sendable {
  let id: String
  let channels: Int
  let file: String
  let kind: String?
  let version: String?
  let url: String?
  let sha256: String?

  init(
    id: String,
    channels: Int,
    file: String,
    kind: String? = nil,
    version: String? = nil,
    url: String? = nil,
    sha256: String? = nil
  ) {
    self.id = id
    self.channels = channels
    self.file = file
    self.kind = kind
    self.version = version
    self.url = url
    self.sha256 = sha256
  }

  var downloadURL: URL? {
    guard let url, !url.isEmpty else { return nil }
    return URL(string: url)
  }

  var isDepthModel: Bool {
    if let kind { return kind.lowercased() == "depth" }
    return id.lowercased().contains("depth")
  }

  var isFaceParsingModel: Bool {
    if let kind { return kind.lowercased() == "face_parsing" || kind.lowercased() == "portrait" }
    return id.lowercased().contains("face_parsing")
  }

  var isSkinRetouchModel: Bool {
    if let kind { return kind.lowercased() == "skin_retouch" }
    return id.lowercased().contains("skin_retouch")
  }

  var isSuperResModel: Bool {
    if let kind { return kind.lowercased() == "super_res" }
    return id.lowercased().contains("sr_") || id.lowercased().contains("super_res")
  }

  var isDenoiseModel: Bool {
    !isDepthModel && !isFaceParsingModel && !isSkinRetouchModel && !isSuperResModel
  }

  /// User-accessible `Documents/Models/` directory exposed in Files app.
  static var externalModelsDirectory: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    return docs.appendingPathComponent("Models", isDirectory: true)
  }

  /// App bundle `Assets/` directory containing manifest and optional embedded models.
  static var bundledModelsDirectory: URL {
    Bundle.main.bundleURL.appendingPathComponent("Assets", isDirectory: true)
  }

  /// Ensures `Documents/Models/` exists so it is visible in Files -> On My iPhone/iPad -> CXO FilmPack -> Models.
  @discardableResult
  static func ensureExternalDirectoryExists() -> URL {
    let dir = externalModelsDirectory
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Candidate filenames for a manifest entry, accepting both `.mlpackage` and pre-compiled `.mlmodelc`.
  static func candidateFilenames(for file: String) -> [String] {
    let ns = file as NSString
    let ext = ns.pathExtension.lowercased()
    let stem = ext.isEmpty ? file : ns.deletingPathExtension
    var result: [String] = []
    func appendUnique(_ name: String) {
      if !name.isEmpty && !result.contains(name) { result.append(name) }
    }
    appendUnique(file)
    if ext == "mlpackage" {
      appendUnique(stem + ".mlmodelc")
    } else if ext == "mlmodelc" {
      appendUnique(stem + ".mlpackage")
    } else if !stem.isEmpty {
      appendUnique(stem + ".mlpackage")
      appendUnique(stem + ".mlmodelc")
    }
    return result
  }

  /// Priority lookup: `Documents/Models/<file>` > `Bundle.main/Assets/<file>` (compatible with `.mlpackage` and `.mlmodelc`).
  static func resolve(
    file: String,
    externalRoot: URL = externalModelsDirectory,
    bundledRoot: URL = bundledModelsDirectory
  ) -> (url: URL, source: ModelSource)? {
    let fm = FileManager.default
    let candidates = candidateFilenames(for: file)
    for name in candidates {
      let extURL = externalRoot.appendingPathComponent(name)
      if fm.fileExists(atPath: extURL.path) {
        return (extURL, .external)
      }
    }
    for name in candidates {
      let bunURL = bundledRoot.appendingPathComponent(name)
      if fm.fileExists(atPath: bunURL.path) {
        return (bunURL, .bundled)
      }
    }
    return nil
  }

  static func resolve(
    id: String,
    externalRoot: URL = externalModelsDirectory,
    bundledRoot: URL = bundledModelsDirectory
  ) throws -> (spec: ModelSpec, url: URL, source: ModelSource)? {
    guard let spec = try manifest().first(where: { $0.id == id }) else { return nil }
    guard let hit = resolve(file: spec.file, externalRoot: externalRoot, bundledRoot: bundledRoot) else {
      return nil
    }
    return (spec, hit.url, hit.source)
  }

  static func inventoryStatuses(
    externalRoot: URL = externalModelsDirectory,
    bundledRoot: URL = bundledModelsDirectory
  ) throws -> [String: ModelSource] {
    let list = try manifest()
    return Dictionary(
      uniqueKeysWithValues: list.map { spec in
        let src = resolve(file: spec.file, externalRoot: externalRoot, bundledRoot: bundledRoot)?.source ?? .missing
        return (spec.id, src)
      }
    )
  }

  static func inventory(_ root: URL) throws -> [String: Bool] {
    let statuses = try inventoryStatuses(externalRoot: externalModelsDirectory, bundledRoot: root)
    return statuses.mapValues(\.isInstalled)
  }

  static func manifest() throws -> [ModelSpec] {
    let url = Bundle.main.bundleURL.appendingPathComponent("Assets/models_manifest.json")
    return try JSONDecoder().decode([ModelSpec].self, from: Data(contentsOf: url))
  }
}

enum ModelStoreError: LocalizedError {
  case accessDenied
  case unsupportedFile(String)
  case invalidArchive(String)
  case noModelFoundInArchive
  case checksumMismatch(expected: String, actual: String)
  case archiveTooLarge(UInt64)

  var errorDescription: String? {
    switch self {
    case .accessDenied:
      return "无法读取所选文件，请重试或在「文件」App 中授权访问"
    case .unsupportedFile(let name):
      return "不支持的模型文件：\(name)（仅支持 .mlpackage、.mlmodelc 或包含它们的 .zip）"
    case .invalidArchive(let detail):
      return "压缩包解析失败：\(detail)"
    case .noModelFoundInArchive:
      return "压缩包内未找到有效的 .mlpackage 或 .mlmodelc 模型目录"
    case .checksumMismatch(let expected, let actual):
      return "模型校验失败（SHA-256 不匹配：期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…），已取消安装"
    case .archiveTooLarge(let limitBytes):
      let limitText = ByteCountFormatter.string(fromByteCount: Int64(limitBytes), countStyle: .file)
      return "模型压缩包解压体积超过上限（\(limitText)），已终止解压"
    }
  }
}

/// Manages user-imported external CoreML models in `Documents/Models/`.
enum ModelStore {
  /// Guard against corrupted archives or ZIP bombs (1 GiB total uncompressed limit).
  private static let maxUncompressedArchiveBytes: UInt64 = 1024 * 1024 * 1024

  /// Computes lowercase hex SHA-256 of a file using streaming 64 KiB reads.
  static func sha256Hex(of fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      guard let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty else { break }
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func importModel(from sourceURL: URL) throws -> [String] {
    let scoped = sourceURL.startAccessingSecurityScopedResource()
    defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

    let modelsDir = ModelSpec.ensureExternalDirectoryExists()
    let ext = sourceURL.pathExtension.lowercased()
    let fm = FileManager.default

    if ext == "mlpackage" || ext == "mlmodelc" {
      guard fm.fileExists(atPath: sourceURL.path) else { throw ModelStoreError.accessDenied }
      let dest = modelsDir.appendingPathComponent(sourceURL.lastPathComponent)
      try replaceItem(from: sourceURL, to: dest)
      return [sourceURL.lastPathComponent]
    }

    if ext == "zip" {
      return try importZipArchive(sourceURL, into: modelsDir)
    }

    // If user picked a folder containing one or more .mlpackage/.mlmodelc subdirectories.
    var isDir: ObjCBool = false
    if fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue {
      let found = findModelBundles(in: sourceURL)
      if !found.isEmpty {
        var imported: [String] = []
        for bundle in found {
          let dest = modelsDir.appendingPathComponent(bundle.lastPathComponent)
          try replaceItem(from: bundle, to: dest)
          imported.append(bundle.lastPathComponent)
        }
        return imported
      }
    }

    throw ModelStoreError.unsupportedFile(sourceURL.lastPathComponent)
  }

  static func deleteExternalModel(for spec: ModelSpec) throws {
    let fm = FileManager.default
    let dir = ModelSpec.externalModelsDirectory
    for name in ModelSpec.candidateFilenames(for: spec.file) {
      let target = dir.appendingPathComponent(name)
      if fm.fileExists(atPath: target.path) {
        try fm.removeItem(at: target)
      }
    }
  }

  static func externalModelSizeBytes(for spec: ModelSpec) -> Int64? {
    let fm = FileManager.default
    let dir = ModelSpec.externalModelsDirectory
    for name in ModelSpec.candidateFilenames(for: spec.file) {
      let target = dir.appendingPathComponent(name)
      if fm.fileExists(atPath: target.path) {
        return directorySizeBytes(target)
      }
    }
    return nil
  }

  private static func replaceItem(from src: URL, to dst: URL) throws {
    let fm = FileManager.default
    let stage = dst.deletingLastPathComponent()
      .appendingPathComponent(".import-\(UUID().uuidString)-\(dst.lastPathComponent)")
    defer { try? fm.removeItem(at: stage) }
    try fm.copyItem(at: src, to: stage)
    if fm.fileExists(atPath: dst.path) {
      try fm.removeItem(at: dst)
    }
    try fm.moveItem(at: stage, to: dst)
  }

  private static func directorySizeBytes(_ url: URL) -> Int64 {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) else { return 0 }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
         values.isRegularFile == true,
         let size = values.fileSize {
        total += Int64(size)
      }
    }
    return total
  }

  private static func findModelBundles(in root: URL) -> [URL] {
    let fm = FileManager.default
    var found: [URL] = []
    guard let enumerator = fm.enumerator(
      at: root,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else { return [] }
    for case let item as URL in enumerator {
      let name = item.lastPathComponent
      if name == "__MACOSX" || name.hasPrefix("._") {
        enumerator.skipDescendants()
        continue
      }
      let ext = item.pathExtension.lowercased()
      if ext == "mlpackage" || ext == "mlmodelc" {
        found.append(item)
        enumerator.skipDescendants()
      }
    }
    return found
  }

  // MARK: - Streaming ZIP Extractor (Zero third-party dependencies, Apple Compression framework)

  private static func importZipArchive(_ zipURL: URL, into modelsDir: URL) throws -> [String] {
    let fm = FileManager.default
    let staging = fm.temporaryDirectory.appendingPathComponent("cxo-model-unzip-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: staging) }

    try extractZip(at: zipURL, to: staging)
    let bundles = findModelBundles(in: staging)
    guard !bundles.isEmpty else { throw ModelStoreError.noModelFoundInArchive }

    var imported: [String] = []
    for bundle in bundles {
      let dest = modelsDir.appendingPathComponent(bundle.lastPathComponent)
      if fm.fileExists(atPath: dest.path) {
        try fm.removeItem(at: dest)
      }
      try fm.moveItem(at: bundle, to: dest)
      imported.append(bundle.lastPathComponent)
    }
    return imported
  }

  private static func readLE16(_ data: Data, _ offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
  }

  private static func readLE32(_ data: Data, _ offset: Int) -> UInt32 {
    UInt32(data[offset])
      | (UInt32(data[offset + 1]) << 8)
      | (UInt32(data[offset + 2]) << 16)
      | (UInt32(data[offset + 3]) << 24)
  }

  private static func extractZip(at zipURL: URL, to destinationDir: URL) throws {
    let handle = try FileHandle(forReadingFrom: zipURL)
    defer { try? handle.close() }

    let fileSize = try handle.seekToEnd()
    guard fileSize >= 22 else { throw ModelStoreError.invalidArchive("文件过小") }

    // Locate End of Central Directory (EOCD: 0x06054b50) within trailing 64KB + 22 bytes.
    let tailWindow = min(fileSize, UInt64(65557))
    try handle.seek(toOffset: fileSize - tailWindow)
    guard let tail = try handle.read(upToCount: Int(tailWindow)), tail.count >= 22 else {
      throw ModelStoreError.invalidArchive("无法读取 ZIP 目录")
    }

    var eocdIndex: Int?
    for i in stride(from: tail.count - 22, through: 0, by: -1) {
      if readLE32(tail, i) == 0x06054b50 {
        eocdIndex = i
        break
      }
    }
    guard let eocd = eocdIndex else {
      throw ModelStoreError.invalidArchive("未找到 ZIP 结束目录标记")
    }

    let entryCount = Int(readLE16(tail, eocd + 10))
    let cdSize = Int(readLE32(tail, eocd + 12))
    let cdOffset = UInt64(readLE32(tail, eocd + 16))
    guard cdOffset + UInt64(cdSize) <= fileSize else {
      throw ModelStoreError.invalidArchive("中央目录越界")
    }

    try handle.seek(toOffset: cdOffset)
    guard let cdData = try handle.read(upToCount: cdSize), cdData.count == cdSize else {
      throw ModelStoreError.invalidArchive("无法读取中央目录")
    }

    let fm = FileManager.default
    var rootCanonical = destinationDir.resolvingSymlinksInPath().standardizedFileURL.path
    while rootCanonical.count > 1 && rootCanonical.hasSuffix("/") {
      rootCanonical.removeLast()
    }
    let rootURL = URL(fileURLWithPath: rootCanonical, isDirectory: true)
    var cursor = 0
    var writtenAccumulator: UInt64 = 0
    for _ in 0..<entryCount {
      guard cursor + 46 <= cdData.count, readLE32(cdData, cursor) == 0x02014b50 else {
        throw ModelStoreError.invalidArchive("中央目录条目损坏")
      }
      let method = readLE16(cdData, cursor + 10)
      let compSize = UInt64(readLE32(cdData, cursor + 20))
      let nameLen = Int(readLE16(cdData, cursor + 28))
      let extraLen = Int(readLE16(cdData, cursor + 30))
      let commentLen = Int(readLE16(cdData, cursor + 32))
      let localOffset = UInt64(readLE32(cdData, cursor + 42))
      let nameStart = cursor + 46
      guard nameStart + nameLen + extraLen + commentLen <= cdData.count else {
        throw ModelStoreError.invalidArchive("文件名越界")
      }
      let nameBytes = cdData.subdata(in: nameStart..<(nameStart + nameLen))
      cursor = nameStart + nameLen + extraLen + commentLen

      guard let rawName = String(data: nameBytes, encoding: .utf8), !rawName.isEmpty else { continue }
      if rawName.hasPrefix("__MACOSX/") || rawName.contains("/._") || rawName.hasPrefix("._") {
        continue
      }

      // Reject absolute paths or parent-directory traversal (Zip Slip) cleanly.
      let normalizedName = rawName.replacingOccurrences(of: "\\", with: "/")
      if normalizedName.hasPrefix("/") || normalizedName.split(separator: "/").contains("..") {
        throw ModelStoreError.invalidArchive("非法路径：\(rawName)")
      }
      let outURL = rootURL.appendingPathComponent(normalizedName).standardizedFileURL
      var outPath = outURL.path
      while outPath.count > 1 && outPath.hasSuffix("/") {
        outPath.removeLast()
      }
      guard outPath == rootCanonical || outPath.hasPrefix(rootCanonical + "/") else {
        throw ModelStoreError.invalidArchive("非法路径：\(rawName)")
      }

      if rawName.hasSuffix("/") {
        try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
        continue
      }

      try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

      try handle.seek(toOffset: localOffset)
      guard let localHeader = try handle.read(upToCount: 30),
            localHeader.count == 30,
            readLE32(localHeader, 0) == 0x04034b50 else {
        throw ModelStoreError.invalidArchive("本地文件头损坏")
      }
      let localNameLen = UInt64(readLE16(localHeader, 26))
      let localExtraLen = UInt64(readLE16(localHeader, 28))
      let dataStart = localOffset + 30 + localNameLen + localExtraLen
      try handle.seek(toOffset: dataStart)

      fm.createFile(atPath: outURL.path, contents: nil)
      let outHandle = try FileHandle(forWritingTo: outURL)
      defer { try? outHandle.close() }

      switch method {
      case 0:
        try copyStoredStream(from: handle, to: outHandle, byteCount: compSize, totalWritten: &writtenAccumulator, maxBytes: maxUncompressedArchiveBytes)
      case 8:
        try inflateDeflateStream(from: handle, to: outHandle, compressedBytes: compSize, totalWritten: &writtenAccumulator, maxBytes: maxUncompressedArchiveBytes)
      default:
        throw ModelStoreError.invalidArchive("不支持的压缩算法（method \(method)）")
      }
    }
  }

  private static func copyStoredStream(from input: FileHandle, to output: FileHandle, byteCount: UInt64, totalWritten: inout UInt64, maxBytes: UInt64) throws {
    var remaining = byteCount
    let chunkSize = 65536
    while remaining > 0 {
      let want = Int(min(remaining, UInt64(chunkSize)))
      guard let chunk = try input.read(upToCount: want), !chunk.isEmpty else {
        throw ModelStoreError.invalidArchive("存储数据提前结束")
      }
      let added = UInt64(chunk.count)
      if totalWritten > maxBytes || added > maxBytes - totalWritten {
        throw ModelStoreError.archiveTooLarge(maxBytes)
      }
      totalWritten += added
      try output.write(contentsOf: chunk)
      remaining -= added
    }
  }

  private static func inflateDeflateStream(from input: FileHandle, to output: FileHandle, compressedBytes: UInt64, totalWritten: inout UInt64, maxBytes: UInt64) throws {
    let dummySrc = UnsafePointer<UInt8>(bitPattern: 1)!
    let dummyDst = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
    var stream = compression_stream(
      dst_ptr: dummyDst, dst_size: 0, src_ptr: dummySrc, src_size: 0, state: nil
    )
    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
      throw ModelStoreError.invalidArchive("无法初始化解压流")
    }
    defer { compression_stream_destroy(&stream) }

    let outCap = 65536
    let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
    defer { outBuf.deallocate() }

    var remaining = compressedBytes
    var inChunk = Data()
    var inOffset = 0
    var finished = false
    while !finished {
      if inOffset >= inChunk.count && remaining > 0 {
        let want = Int(min(remaining, 65536))
        guard let read = try input.read(upToCount: want), !read.isEmpty else {
          throw ModelStoreError.invalidArchive("压缩数据提前结束")
        }
        inChunk = read
        inOffset = 0
        remaining -= UInt64(read.count)
      }
      let availableIn = max(0, inChunk.count - inOffset)
      let flags = (remaining == 0 && availableIn == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
      var status = COMPRESSION_STATUS_OK
      inChunk.withUnsafeBytes { rawIn in
        if availableIn > 0, let base = rawIn.bindMemory(to: UInt8.self).baseAddress {
          stream.src_ptr = base.advanced(by: inOffset)
          stream.src_size = availableIn
        } else {
          stream.src_ptr = dummySrc
          stream.src_size = 0
        }
        stream.dst_ptr = outBuf
        stream.dst_size = outCap
        status = compression_stream_process(&stream, flags)
      }
      let consumed = availableIn - stream.src_size
      inOffset += consumed
      let produced = outCap - stream.dst_size
      if produced > 0 {
        let added = UInt64(produced)
        if totalWritten > maxBytes || added > maxBytes - totalWritten {
          throw ModelStoreError.archiveTooLarge(maxBytes)
        }
        totalWritten += added
        try output.write(contentsOf: Data(bytesNoCopy: outBuf, count: produced, deallocator: .none))
      }
      switch status {
      case COMPRESSION_STATUS_OK:
        if remaining == 0 && inOffset >= inChunk.count && produced == 0 {
          // One final finalize pass if needed.
          if flags != 0 { finished = true }
        }
      case COMPRESSION_STATUS_END:
        finished = true
      default:
        throw ModelStoreError.invalidArchive("Deflate 解压数据错误")
      }
    }
  }
}

/// Streaming on-disk downloader for one-click in-app AI model installation into `Documents/Models/`.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private var session: URLSession?
  private var task: URLSessionDownloadTask?
  private var onProgress: ((Double, Int64, Int64) -> Void)?
  private var onCompletion: ((Result<[String], Error>) -> Void)?
  private var expectedFilename: String = "model.zip"
  private var expectedSHA256: String?
  private let lock = NSLock()

  func start(
    url: URL,
    expectedSHA256: String? = nil,
    onProgress: @escaping (Double, Int64, Int64) -> Void,
    onCompletion: @escaping (Result<[String], Error>) -> Void
  ) {
    cancel()
    lock.lock()
    self.onProgress = onProgress
    self.onCompletion = onCompletion
    self.expectedFilename = url.lastPathComponent.isEmpty ? "model.zip" : url.lastPathComponent
    let normalizedHash = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    self.expectedSHA256 = (normalizedHash?.isEmpty == false) ? normalizedHash : nil
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = true
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 1800
    let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    let t = s.downloadTask(with: url)
    self.session = s
    self.task = t
    lock.unlock()
    t.resume()
  }

  func cancel() {
    lock.lock()
    let t = task
    let s = session
    task = nil
    session = nil
    onProgress = nil
    onCompletion = nil
    expectedSHA256 = nil
    lock.unlock()
    t?.cancel()
    s?.invalidateAndCancel()
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    lock.lock()
    let cb = onProgress
    lock.unlock()
    let fraction: Double
    if totalBytesExpectedToWrite > 0 {
      fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    } else {
      fraction = 0
    }
    cb?(fraction, totalBytesWritten, totalBytesExpectedToWrite)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
    guard (200...299).contains(statusCode) else {
      finish(.failure(ModelStoreError.invalidArchive("服务器返回 HTTP \(statusCode)，请确认 Release 已上传该模型包")))
      return
    }
    lock.lock()
    let filename = expectedFilename
    let expectedHash = expectedSHA256
    lock.unlock()
    let fm = FileManager.default
    let staged = fm.temporaryDirectory.appendingPathComponent("cxo-dl-\(UUID().uuidString)-\(filename)")
    defer { try? fm.removeItem(at: staged) }
    do {
      try fm.moveItem(at: location, to: staged)
      if let expectedHash {
        let actualHash = try ModelStore.sha256Hex(of: staged)
        guard actualHash == expectedHash else {
          throw ModelStoreError.checksumMismatch(expected: expectedHash, actual: actualHash)
        }
      }
      let imported = try ModelStore.importModel(from: staged)
      finish(.success(imported))
    } catch {
      finish(.failure(error))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error else { return }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
      finish(.failure(HookError.cancelled))
    } else {
      finish(.failure(error))
    }
  }

  private func finish(_ result: Result<[String], Error>) {
    lock.lock()
    let cb = onCompletion
    let s = session
    onCompletion = nil
    onProgress = nil
    task = nil
    session = nil
    lock.unlock()
    s?.finishTasksAndInvalidate()
    cb?(result)
  }
}

protocol TileModel {
  var channels: Int { get }
  func run(_ x: [Float]) throws -> [Float]
}
final class CoreTile: TileModel {
  let model: MLModel, channels: Int
  private let compiledURL: URL?
  deinit {
    if let compiledURL { try? FileManager.default.removeItem(at: compiledURL) }
  }
  init(_ root: URL, _ id: String) throws {
    guard let s = try ModelSpec.manifest().first(where: { $0.id == id }),
      s.isDenoiseModel, [3, 4].contains(s.channels)
    else { throw HookError.invalid }
    guard let resolved = ModelSpec.resolve(file: s.file, externalRoot: ModelSpec.externalModelsDirectory, bundledRoot: root) else {
      throw HookError.missing(id)
    }
    let config = MLModelConfiguration()
    config.computeUnits = .all
    let loadURL: URL
    if resolved.url.pathExtension.lowercased() == "mlmodelc" {
      loadURL = resolved.url
      compiledURL = nil
    } else {
      let compiled = try MLModel.compileModel(at: resolved.url)
      loadURL = compiled
      compiledURL = compiled
    }
    do {
      model = try MLModel(contentsOf: loadURL, configuration: config)
    } catch {
      if let compiledURL { try? FileManager.default.removeItem(at: compiledURL) }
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
