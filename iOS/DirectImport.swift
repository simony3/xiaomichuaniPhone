import AVFoundation
import CoreLocation
import Foundation
import ImageIO
import Photos

private struct SourceMetadata {
  var epoch: Double?
  var latitude: Double?
  var longitude: Double?
  static func read(_ file: URL, kind: String, timezone: TimeZone) async throws -> Self {
    var result = Self()
    if kind == "photo", let src = CGImageSourceCreateWithURL(file as CFURL, nil),
      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
    {
      if let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any],
        var lat = gps[kCGImagePropertyGPSLatitude as String] as? Double,
        var lon = gps[kCGImagePropertyGPSLongitude as String] as? Double
      {
        if gps[kCGImagePropertyGPSLatitudeRef as String] as? String == "S" { lat = -abs(lat) }
        if gps[kCGImagePropertyGPSLongitudeRef as String] as? String == "W" { lon = -abs(lon) }
        if (-90...90).contains(lat), (-180...180).contains(lon), lat != 0 || lon != 0 {
          result.latitude = lat
          result.longitude = lon
        }
      }
      if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any],
        let raw = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String
      {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timezone
        let offset = exif["OffsetTimeOriginal"] as? String ?? ""
        f.dateFormat = offset.isEmpty ? "yyyy:MM:dd HH:mm:ss" : "yyyy:MM:dd HH:mm:ssXXXXX"
        f.isLenient = false
        if let date = f.date(from: raw + offset) {
          let fraction = exif[kCGImagePropertyExifSubsecTimeOriginal as String] as? String ?? ""
          result.epoch =
            date.timeIntervalSince1970 + (Double("0." + fraction.filter(\.isNumber).prefix(9)) ?? 0)
        }
      }
    } else if kind == "video" {
      let media = AVURLAsset(url: file)
      if let creation = try? await media.load(.creationDate),
        let date = try? await creation.load(.dateValue)
      {
        result.epoch = date.timeIntervalSince1970
      }
      let metadata = try await media.load(.metadata)
      for tag in metadata {
        if tag.identifier == .quickTimeMetadataCreationDate
          || tag.commonKey == .commonKeyCreationDate
        {
          if let date = try? await tag.load(.dateValue) {
            result.epoch = date.timeIntervalSince1970
          }
        }
        if tag.identifier == .quickTimeMetadataLocationISO6709,
          let text = try? await tag.load(.stringValue),
          let regex = try? NSRegularExpression(
            pattern: "^([+-][0-9]+(?:\\.[0-9]+)?)([+-][0-9]+(?:\\.[0-9]+)?)"),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let a = Range(match.range(at: 1), in: text), let b = Range(match.range(at: 2), in: text),
          let lat = Double(text[a]), let lon = Double(text[b]), (-90...90).contains(lat),
          (-180...180).contains(lon), lat != 0 || lon != 0
        {
          result.latitude = lat
          result.longitude = lon
        }
      }
    }
    return result
  }
}

struct DirectReceipt: Codable {
  let source: String
  let item: Item
  let assetID: String
  let policy: String?
  let zone: String?
}

final class DirectImport {
  private let docs: URL
  let cache: URL
  private let receipts: URL
  private let importer: Importer
  private let converter: MotionConverter
  init() throws {
    let fm = FileManager.default
    docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    cache = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("PeerFiles")
    try fm.createDirectory(at: cache, withIntermediateDirectories: true)
    var root = cache
    var attrs = URLResourceValues()
    attrs.isExcludedFromBackup = true
    try root.setResourceValues(attrs)
    receipts = docs.appendingPathComponent("直传校验记录")
    try fm.createDirectory(at: receipts, withIntermediateDirectories: true)
    importer = try Importer(docs: docs)
    guard let template = Bundle.main.url(forResource: "LiveTemplate", withExtension: "plist") else {
      throw ImportFailure("缺少实况模板")
    }
    converter = try MotionConverter(templateURL: template)
  }
  func verified(
    _ source: PeerItem, keep: Bool, policy: String = "capture",
    timezone: TimeZone = TimeZone(secondsFromGMT: 28800)!
  ) throws -> Bool {
    let file = receipts.appendingPathComponent(source.id + ".json")
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    let receipt = try JSONDecoder().decode(DirectReceipt.self, from: Data(contentsOf: file))
    guard receipt.policy == policy, receipt.zone == timezone.identifier else { return false }
    guard receipt.item.source == source.path, receipt.item.key == source.id,
      let asset = PHAsset.fetchAssets(withLocalIdentifiers: [receipt.assetID], options: nil)
        .firstObject
    else { return false }
    if keep, source.kind == "photo", receipt.item.resources.count == 2 {
      let original = docs.appendingPathComponent("小米动态原件").appendingPathComponent(source.sha256)
        .appendingPathComponent(source.name)
      guard FileManager.default.fileExists(atPath: original.path) else { return false }
      let handle = try FileHandle(forReadingFrom: original)
      defer { try? handle.close() }
      guard
        try Package.stream(handle.fileDescriptor, offset: 0, size: try handle.seekToEnd())
          == source.sha256
      else { throw MediaIssue("本机动态归档哈希不符") }
    }
    try importer.verifyCached(receipt.item, asset: asset)
    return true
  }
  func save(_ source: PeerItem, file: URL, keep: Bool, policy: String, timezone: TimeZone)
    async throws
  {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let originalDir = dir.appendingPathComponent("input")
    let liveDir = dir.appendingPathComponent("live")
    for folder in [originalDir, liveDir] {
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let named = originalDir.appendingPathComponent(source.name)
    try fm.linkItem(at: file, to: named)
    let meta = try await SourceMetadata.read(named, kind: source.kind, timezone: timezone)
    let phone = source.takenMs > 0 ? Double(source.takenMs) / 1000 : nil
    if policy == "review", let e = meta.epoch, let p = phone, abs(e - p) > 2 {
      throw MediaIssue("原片和安卓图库的拍摄时间冲突")
    }
    guard let epoch = policy == "gallery" ? (phone ?? meta.epoch) : (meta.epoch ?? phone) else {
      throw MediaIssue("缺少可靠的拍摄时间")
    }
    var inputs: [(String, String, URL)] = [(source.name, source.kind, named)]
    var archived = false
    if source.kind == "photo" {
      if let live = try converter.convertIfNeeded(
        named, name: source.name, directory: liveDir,
        identifier: MotionConverter.pairID(source.sha256))
      {
        inputs = [
          (source.name, "photo", live.still),
          (((source.name as NSString).deletingPathExtension) + ".MOV", "pairedVideo", live.video),
        ]
        if keep {
          inputs.append((source.name, "original", named))
          archived = true
        }
      }
    }
    var resources = [Resource]()
    var offset: UInt64 = 0
    for (name, role, url) in inputs {
      let h = try FileHandle(forReadingFrom: url)
      defer { try? h.close() }
      let size = try h.seekToEnd()
      let sha = try Package.stream(h.fileDescriptor, offset: 0, size: size)
      if url == named && sha != source.sha256 { throw MediaIssue("原件校验失败") }
      resources.append(
        Resource(
          filename: name, offset: offset, size: size, sha256: sha, role: role,
          originalSuffixBytes: nil))
      offset += size
    }
    let archive = archived ? resources.removeLast() : nil
    let title = (source.album as NSString).lastPathComponent
    let item = Item(
      key: source.id, verifyOnly: nil, source: source.path, epoch: epoch, latitude: meta.latitude,
      longitude: meta.longitude, favorite: source.favorite, albums: [title.isEmpty ? "照片" : title],
      resources: resources, archive: archive, albumKeys: ["folder:" + source.album])
    let header = try JSONEncoder().encode(Manifest(version: 1, items: [item]))
    let pack = dir.appendingPathComponent("item.mpack")
    fm.createFile(atPath: pack.path, contents: Data("XMPACK01".utf8))
    let out = try FileHandle(forWritingTo: pack)
    do {
      try out.seekToEnd()
      var n = UInt64(header.count).bigEndian
      try withUnsafeBytes(of: &n) { try out.write(contentsOf: Data($0)) }
      try out.write(contentsOf: header)
      for (_, _, url) in inputs {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        _ = try Package.stream(
          h.fileDescriptor, offset: 0, size: try h.seekToEnd(), destination: out.fileDescriptor)
      }
      try out.close()
    } catch {
      try? out.close()
      throw error
    }
    _ = try importer.run([pack], checkPause: { try Task.checkCancellation() }) { _ in }
    let data = try Data(contentsOf: docs.appendingPathComponent("逐项校验.jsonl"))
    guard let line = data.split(separator: 10).first,
      let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
      let id = row["assetID"] as? String
    else { throw ImportFailure("缺少系统图库回执") }
    let receipt = DirectReceipt(
      source: source.path, item: item, assetID: id, policy: policy, zone: timezone.identifier)
    try JSONEncoder().encode(receipt).write(
      to: receipts.appendingPathComponent(source.id + ".json"), options: .atomic)
  }
}
