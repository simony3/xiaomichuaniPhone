import CryptoKit
import Foundation
import ImageIO

struct MediaIssue: LocalizedError {
  let reason: String
  init(_ reason: String) { self.reason = reason }
  var errorDescription: String? { reason }
}

extension Data {
  fileprivate func number(_ p: Int, _ n: Int, little: Bool = false) throws -> Int {
    guard p >= 0, n > 0, n <= 8, p <= count - n else { throw MediaIssue("媒体元数据越界") }
    var v: UInt64 = 0
    for i in 0..<n { v = (v << 8) | UInt64(self[p + (little ? n - 1 - i : i)]) }
    guard v <= UInt64(Int.max) else { throw MediaIssue("媒体偏移过大") }
    return Int(v)
  }
  fileprivate mutating func setNumber(_ p: Int, _ n: Int, _ v: Int, little: Bool = false) throws {
    guard v >= 0, p >= 0, p <= count - n, n > 0, n <= 8,
      n == 8 || UInt64(v) < (UInt64(1) << (n * 8))
    else { throw MediaIssue("媒体长度超出格式范围") }
    for i in 0..<n {
      self[p + (little ? i : n - 1 - i)] = UInt8(truncatingIfNeeded: UInt64(v) >> (i * 8))
    }
  }
  fileprivate func replacingID(_ id: String) throws -> Data {
    let marker = Data("11111111-2222-4333-8444-555555555555".utf8)
    let replacement = Data(id.utf8)
    guard replacement.count == marker.count, let range = self.range(of: marker) else {
      throw MediaIssue("配对模板无效")
    }
    var result = self
    result.replaceSubrange(range, with: replacement)
    return result
  }
}

private struct Box {
  let type: String
  let start, body, end: Int
  static func children(_ d: Data, _ range: Range<Int>) throws -> [Box] {
    var result = [Box]()
    var p = range.lowerBound
    guard range.upperBound <= d.count else { throw MediaIssue("容器范围无效") }
    while p < range.upperBound {
      guard range.upperBound - p >= 8 else { throw MediaIssue("不完整的媒体容器") }
      var n = try d.number(p, 4)
      var header = 8
      if n == 1 {
        n = try d.number(p + 8, 8)
        header = 16
      }
      if n == 0 { n = range.upperBound - p }
      guard n >= header, n <= range.upperBound - p else { throw MediaIssue("不完整的媒体区段") }
      result.append(
        Box(
          type: String(decoding: d[(p + 4)..<(p + 8)], as: UTF8.self), start: p, body: p + header,
          end: p + n))
      p += n
    }
    return result
  }
  func child(_ t: String, _ d: Data) throws -> Box {
    guard let b = try Self.children(d, body..<end).first(where: { $0.type == t }) else {
      throw MediaIssue("媒体缺少 " + t)
    }
    return b
  }
  static func make(_ t: String, _ contents: Data) throws -> Data {
    var h = Data(count: 4)
    try h.setNumber(0, 4, contents.count + 8)
    h.append(contentsOf: t.utf8)
    h.append(contents)
    return h
  }
}

private struct JPEGSegment {
  let code: UInt8
  let start, body, end: Int
}
private func segments(_ data: Data) throws -> [JPEGSegment] {
  guard data.starts(with: [0xff, 0xd8]) else { return [] }
  var result = [JPEGSegment]()
  var p = 2
  while p < data.count {
    guard data[p] == 0xff else { throw MediaIssue("JPEG 标记无效") }
    while p < data.count && data[p] == 0xff { p += 1 }
    guard p < data.count else { break }
    let code = data[p]
    let start = p - 1
    p += 1
    if code == 0xda || code == 0xd9 { break }
    if code == 1 || (0xd0...0xd7).contains(code) { continue }
    let n = try data.number(p, 2)
    guard n >= 2, n <= data.count - p else { throw MediaIssue("JPEG 元数据不完整") }
    result.append(JPEGSegment(code: code, start: start, body: p + 2, end: p + n))
    p += n
  }
  return result
}

private final class MotionXMP: NSObject, XMLParserDelegate {
  var marked = false
  var offset: Int?, anchor: Int?, length: Int?
  var entries = [(semantic: String, length: Int, padding: Int)]()
  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String]
  ) {
    func local(_ s: String) -> String { s.components(separatedBy: ":").last ?? s }
    var values = [String: String]()
    for (k, v) in attributes { values[local(k)] = v }
    if values["MotionPhoto"] == "1" || values["MicroVideo"] == "1" { marked = true }
    if let v = values["MicroVideoOffset"].flatMap(Int.init) { offset = v }
    if let v =
      (values["MotionPhotoPresentationTimestampUs"] ?? values["MicroVideoPresentationTimestampUs"])
      .flatMap(Int.init)
    {
      anchor = v
    }
    if let sem = values["Semantic"] {
      entries.append((sem, Int(values["Length"] ?? "0") ?? -1, Int(values["Padding"] ?? "0") ?? -1))
      if sem == "MotionPhoto" { marked = true }
    }
  }
  func clipRange(_ count: Int) throws -> Range<Int> {
    var end = count
    for item in entries.reversed() {
      guard item.length >= 0, item.padding >= 0, item.padding <= end else {
        throw MediaIssue("实况资源目录无效")
      }
      end -= item.padding
      guard item.length <= end else { throw MediaIssue("实况视频长度无效") }
      if item.semantic == "MotionPhoto" && item.length > 0 { return end - item.length..<end }
      end -= item.length
    }
    if let offset, offset > 0, offset < count { return count - offset..<count }
    throw MediaIssue("照片有动态标记，但缺少可定位的视频")
  }
}

struct MotionResources {
  let still, video: URL
  let anchorAdjustment: Bool
}

struct MotionConverter {
  // UUIDv5 is used as an identifier; integrity and authentication use SHA-256.
  static func pairID(_ sha: String) -> String {
    var namespace = UUID(uuidString: "6ba7b811-9dad-11d1-80b4-00c04fd430c8")!.uuid
    var bytes = withUnsafeBytes(of: &namespace) { Data($0) }
    bytes.append(Data(("photoport:" + sha).utf8))
    var digest = Array(Insecure.SHA1.hash(data: bytes).prefix(16))
    digest[6] = (digest[6] & 0x0f) | 0x50
    digest[8] = (digest[8] & 0x3f) | 0x80
    return [0..<4, 4..<6, 6..<8, 8..<10, 10..<16].map { range in
      digest[range].map { String(format: "%02X", $0) }.joined()
    }.joined(separator: "-")
  }
  private struct Template: Decodable { let track, sample, metadata, maker: Data }
  private let template: Template
  init(templateURL: URL) throws {
    template = try PropertyListDecoder().decode(Template.self, from: Data(contentsOf: templateURL))
  }

  func convertIfNeeded(
    _ source: URL, name: String, directory: URL, identifier: String, verificationClip: URL? = nil
  ) throws -> MotionResources? {
    let handle = try FileHandle(forReadingFrom: source)
    defer { try? handle.close() }
    guard try handle.read(upToCount: 2) == Data([0xff, 0xd8]) else { return nil }
    let data = try Data(contentsOf: source, options: .mappedIfSafe)
    let segments = try segments(data)
    let xmp = MotionXMP()
    let ns = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    for s in segments where s.code == 0xe1 && data[s.body..<s.end].starts(with: ns) {
      let parser = XMLParser(data: data.subdata(in: s.body + ns.count..<s.end))
      parser.delegate = xmp
      parser.shouldResolveExternalEntities = false
      guard parser.parse() else { throw MediaIssue("无法解析 XMP") }
    }
    guard xmp.marked else {
      if name.uppercased().hasPrefix("MVIMG_") { throw MediaIssue("疑似动态照片，缺少动态标记") }
      return nil
    }
    guard let anchor = xmp.anchor, anchor >= 0 else { throw MediaIssue("实况原片缺少可靠的封面时刻") }
    let range = try xmp.clipRange(data.count)
    guard range.count <= 256 * 1024 * 1024 else { throw MediaIssue("动态片段超出本机转换范围") }
    let clip = data.subdata(in: range)
    if let verificationClip { try clip.write(to: verificationClip, options: .atomic) }
    let pair = try movie(clip, anchor: anchor, id: identifier)
    let still = directory.appendingPathComponent("paired.jpg")
    let video = directory.appendingPathComponent("paired.mov")
    try pair.0.write(to: video, options: .atomic)
    try writeStill(data, segments: segments, id: identifier, to: still)
    return MotionResources(still: still, video: video, anchorAdjustment: pair.1)
  }

  // Append a replacement Exif IFD inside APP1. Existing tag data (including GPS)
  // keep their TIFF-relative offsets. The JPEG scan and all trailers are copied verbatim.
  private func writeStill(_ data: Data, segments: [JPEGSegment], id: String, to output: URL) throws
  {
    let signature = Data("Exif\0\0".utf8)
    let old = segments.first { s in s.code == 0xe1 && data[s.body..<s.end].starts(with: signature) }
    var tiff =
      old.map { data.subdata(in: $0.body + 6..<$0.end) }
      ?? Data([0x49, 0x49, 42, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    let little = tiff.starts(with: [0x49, 0x49])
    guard little || tiff.starts(with: [0x4d, 0x4d]), try tiff.number(2, 2, little: little) == 42
    else { throw MediaIssue("不支持的 EXIF 字节序") }
    func readIFD(_ start: Int) throws -> ([Data], Data) {
      let n = try tiff.number(start, 2, little: little)
      guard start >= 8, n < 5500, start + 2 + n * 12 + 4 <= tiff.count else {
        throw MediaIssue("EXIF 目录越界")
      }
      let entries = (0..<n).map { tiff.subdata(in: start + 2 + $0 * 12..<start + 14 + $0 * 12) }
      return (entries, tiff.subdata(in: start + 2 + n * 12..<start + 6 + n * 12))
    }
    func entry(_ tag: Int, _ type: Int, _ count: Int, _ offset: Int) throws -> Data {
      var bytes = Data(count: 12)
      for (p, n, v) in [(0, 2, tag), (2, 2, type), (4, 4, count), (8, 4, offset)] {
        try bytes.setNumber(p, n, v, little: little)
      }
      return bytes
    }
    func appendDir(_ entries: [Data], next: Data) throws -> Int {
      let sorted = try entries.sorted {
        try $0.number(0, 2, little: little) < $1.number(0, 2, little: little)
      }
      let pos = tiff.count
      var n = Data(count: 2)
      try n.setNumber(0, 2, entries.count, little: little)
      tiff.append(n)
      for e in sorted { tiff.append(e) }
      tiff.append(next)
      return pos
    }
    let first = try tiff.number(4, 4, little: little)
    let (base, next) = try readIFD(first)
    let ptr = try base.first { try $0.number(0, 2, little: little) == 0x8769 }
    let exif = try ptr.map { try readIFD($0.number(8, 4, little: little)) } ?? ([], Data(count: 4))
    if tiff.count % 2 != 0 { tiff.append(0) }
    let maker = try template.maker.replacingID(id)
    let makerOff = tiff.count
    tiff.append(maker)
    if tiff.count % 2 != 0 { tiff.append(0) }
    var e = try exif.0.filter { try $0.number(0, 2, little: little) != 0x927c }
    e.append(try entry(0x927c, 7, maker.count, makerOff))
    let eoff = try appendDir(e, next: exif.1)
    var root = try base.filter { try $0.number(0, 2, little: little) != 0x8769 }
    root.append(try entry(0x8769, 4, 1, eoff))
    let roff = try appendDir(root, next: next)
    try tiff.setNumber(4, 4, roff, little: little)
    var replacement = Data([0xff, 0xe1, 0, 0])
    try replacement.setNumber(2, 2, 2 + 6 + tiff.count)
    replacement.append(signature)
    replacement.append(tiff)
    let start = old?.start ?? 2
    let end = old?.end ?? 2
    let delta = replacement.count - (end - start)
    // MPF's offsets are relative to its TIFF header; the primary image length is absolute.
    var patches = [(Range<Int>, Data)]()
    for seg in segments
    where seg.code == 0xe2 && data[seg.body..<seg.end].starts(with: Data("MPF\0".utf8)) {
      guard seg.end - seg.body >= 12 else { throw MediaIssue("MPF 元数据过短") }
      let base = seg.body + 4
      let le = data[base] == 0x49
      let table = try base + data.number(base + 4, 4, little: le)
      let n = try data.number(table, 2, little: le)
      guard table >= base, table + 2 + 12 * n <= seg.end else { throw MediaIssue("MPF 目录无效") }
      for i in 0..<n {
        let p = table + 2 + 12 * i
        guard try data.number(p, 2, little: le) == 0xb002 else { continue }
        let size = try data.number(p + 4, 4, little: le)
        let off = try base + data.number(p + 8, 4, little: le)
        guard size % 16 == 0, off >= base, off + size <= seg.end else {
          throw MediaIssue("MPF 图像目录无效")
        }
        for j in stride(from: off, to: off + size, by: 16) {
          let oldOff = try data.number(j + 8, 4, little: le)
          let field = oldOff == 0 ? j + 4 : j + 8
          let distance =
            oldOff == 0 ? delta : ((base + oldOff >= end ? delta : 0) - (base >= end ? delta : 0))
          var word = data.subdata(in: field..<field + 4)
          try word.setNumber(0, 4, (try word.number(0, 4, little: le)) + distance, little: le)
          patches.append((field..<field + 4, word))
        }
      }
    }
    patches.append((start..<end, replacement))
    FileManager.default.createFile(atPath: output.path, contents: nil)
    let file = try FileHandle(forWritingTo: output)
    defer { try? file.close() }
    var cursor = 0
    for (range, replacement) in patches.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
      guard range.lowerBound >= cursor else { throw MediaIssue("JPEG 元数据区段重叠") }
      try file.write(contentsOf: data[cursor..<range.lowerBound])
      try file.write(contentsOf: replacement)
      cursor = range.upperBound
    }
    try file.write(contentsOf: data[cursor..<data.count])
  }

  private func movie(_ original: Data, anchor: Int, id: String) throws -> (Data, Bool) {
    var media = original
    let boxes = try Box.children(media, 0..<media.count)
    guard let ftyp = boxes.first(where: { $0.type == "ftyp" }), ftyp.end - ftyp.body >= 4,
      let moov = boxes.first(where: { $0.type == "moov" }),
      boxes.contains(where: { $0.type == "mdat" })
    else { throw MediaIssue("内嵌视频不是完整的 MP4/MOV") }
    for b in boxes where try media.number(b.start, 4) == 0 {
      try media.setNumber(b.start, 4, b.end - b.start)
    }
    let mv = try moov.child("mvhd", media)
    guard media[mv.body] == 0 else { throw MediaIssue("暂不支持此视频时间表") }
    let scale = try media.number(mv.body + 12, 4)
    let duration = try media.number(mv.body + 16, 4)
    let parts = try Box.children(media, moov.body..<moov.end)
    var maxID = 0
    for t in parts where t.type == "trak" {
      let tk = try t.child("tkhd", media)
      guard media[tk.body] == 0 else { throw MediaIssue("不支持的轨道时间表") }
      maxID = max(maxID, try media.number(tk.body + 12, 4))
    }
    guard scale > 0, duration > 0, maxID > 0, anchor < 86_400_000_000 else {
      throw MediaIssue("动态时间信息异常")
    }
    var track = template.track
    let ref = try Box.children(track, 0..<track.count)[0]
    let tk = try ref.child("tkhd", track)
    let edit = try ref.child("edts", track).child("elst", track)
    let chunks = try ref.child("mdia", track).child("minf", track).child("stbl", track).child(
      "stco", track)
    let span = min(duration, max(1, Int((Double(scale) / 60).rounded())))
    let requested = Int((Double(anchor) * Double(scale) / 1e6).rounded())
    let initial = min(requested, duration - span)
    try track.setNumber(tk.body + 12, 4, maxID + 1)
    try track.setNumber(tk.body + 20, 4, initial + span)
    try track.setNumber(edit.body + 8, 4, initial)
    try track.setNumber(edit.body + 20, 4, span)
    try track.setNumber(chunks.body + 8, 4, media.count + 8)
    try media.setNumber(mv.end - 4, 4, maxID + 2)
    var body = Data()
    for part in parts where part.type != "meta" { body.append(media[part.start..<part.end]) }
    body.append(track)
    body.append(try template.metadata.replacingID(id))
    media.replaceSubrange(ftyp.body..<ftyp.body + 4, with: Data("qt  ".utf8))
    media.replaceSubrange(moov.start + 4..<moov.start + 8, with: Data("free".utf8))
    media.resetBytes(in: moov.body..<moov.end)
    media.append(try Box.make("mdat", template.sample))
    media.append(try Box.make("moov", body))
    return (media, initial != requested)
  }
}
