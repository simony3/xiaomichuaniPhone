import CryptoKit
import Darwin
import Foundation

struct ImportFailure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
struct Resource: Codable {
  let filename: String
  let offset: UInt64
  let size: UInt64
  let sha256: String
  let role: String
  let originalSuffixBytes: UInt64?
}
struct Item: Codable {
  let key: String
  let verifyOnly: Bool?
  let source: String
  let epoch: Double
  let latitude: Double?
  let longitude: Double?
  let favorite: Bool
  let albums: [String]
  let resources: [Resource]
  let archive: Resource?
  let albumKeys: [String]?
  var memberships: [(String, String)] { Array(zip(albumKeys ?? albums, albums)) }
}
struct Manifest: Codable {
  let version: Int
  let items: [Item]
}

final class Package {
  private let handle: FileHandle
  private let start: UInt64
  let items: [Item]
  init(_ url: URL) throws {
    handle = try FileHandle(forReadingFrom: url)
    let length = try handle.seekToEnd()
    try handle.seek(toOffset: 0)
    guard try handle.read(upToCount: 8) == Data("XMPACK01".utf8),
      let data = try handle.read(upToCount: 8), data.count == 8
    else { throw ImportFailure("批次文件头不完整") }
    let size = data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    start = 16 + min(size, 16_000_001)
    guard size <= 16_000_000, start <= length,
      let json = try handle.read(upToCount: Int(size)), json.count == Int(size)
    else { throw ImportFailure("批次清单不完整") }
    let manifest = try JSONDecoder().decode(Manifest.self, from: json)
    guard [1, 2].contains(manifest.version) else { throw ImportFailure("不支持的批次版本") }
    items = manifest.items
    var end: UInt64 = 0
    var keys = Set<String>()
    for item in items {
      let roles = item.resources.map(\.role)
      guard keys.insert(item.key).inserted, !item.albums.isEmpty, item.epoch.isFinite,
        roles == ["photo"] || roles == ["video"] || roles == ["photo", "pairedVideo"]
      else { throw ImportFailure("照片清单异常") }
      guard item.albumKeys == nil || item.albumKeys?.count == item.albums.count else {
        throw ImportFailure("相簿清单异常")
      }
      for r in item.resources + (item.archive.map { [$0] } ?? []) {
        let shared = r.originalSuffixBytes ?? 0
        if r.originalSuffixBytes != nil {
          guard manifest.version == 2, item.verifyOnly != true,
            roles == ["photo", "pairedVideo"], r.role == "photo", shared > 0, shared <= r.size,
            let archive = item.archive, archive.role == "original",
            archive.originalSuffixBytes == nil, shared <= archive.size
          else { throw ImportFailure("实况照片的共享数据范围无效") }
        }
        let stored = r.size - shared
        guard r.offset == end, r.size > 0,
          item.verifyOnly == true || stored <= length - start - end,
          r.sha256.utf8.count == 64,
          r.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          (r.filename as NSString).lastPathComponent == r.filename, !r.filename.contains("/"),
          !r.filename.utf8.contains(0),
          !r.filename.isEmpty, r.filename != ".", r.filename != ".."
        else { throw ImportFailure("原件清单异常") }
        if item.verifyOnly != true { end += stored }
      }
    }
    guard end == length - start else { throw ImportFailure("批次长度不符，可能尚未传完") }
  }
  deinit { try? handle.close() }

  func extract(
    _ r: Resource, to dir: URL, original: Resource? = nil, sample: ((UInt64) -> Void)? = nil
  ) throws -> URL {
    let url = dir.appendingPathComponent(r.filename)
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
      throw ImportFailure("无法暂存照片")
    }
    let out = try FileHandle(forWritingTo: url)
    defer { try? out.close() }
    let shared = r.originalSuffixBytes ?? 0
    var ranges = [(offset: start + r.offset, size: r.size - shared)]
    if shared > 0 {
      guard let original, original.size >= shared else { throw ImportFailure("缺少实况原件数据") }
      ranges.append((start + original.offset + (original.size - shared), shared))
    }
    let hash = try Self.streamRanges(
      handle.fileDescriptor, ranges: ranges,
      destination: out.fileDescriptor, sample: sample)
    guard hash == r.sha256 else { throw ImportFailure("USB 文件校验失败：" + r.filename) }
    return url
  }

  // A long-running import cannot rely on the main run loop draining autoreleased NSData.
  // Read and write via one reusable buffer, including when an asset spans several GB.
  static func stream(
    _ fd: Int32, offset: UInt64, size: UInt64, destination: Int32? = nil,
    sample: ((UInt64) -> Void)? = nil
  ) throws -> String {
    try streamRanges(fd, ranges: [(offset, size)], destination: destination, sample: sample)
  }

  private static func streamRanges(
    _ fd: Int32, ranges: [(offset: UInt64, size: UInt64)], destination: Int32?,
    sample: ((UInt64) -> Void)?
  ) throws -> String {
    let capacity = 1_048_576
    let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 64)
    defer { storage.deallocate() }
    var sha = SHA256()
    var previous: UInt64 = 0
    for (offset, size) in ranges {
      var copied: UInt64 = 0
      while copied < size {
        let asked = Int(min(UInt64(capacity), size - copied))
        let n = pread(fd, storage.baseAddress!, asked, off_t(offset + copied))
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw ImportFailure("读取原件中断（errno " + String(errno) + "）") }
        let chunk = UnsafeRawBufferPointer(start: storage.baseAddress!, count: n)
        sha.update(bufferPointer: chunk)
        if let destination {
          var w = 0
          while w < n {
            let count = Darwin.write(destination, storage.baseAddress!.advanced(by: w), n - w)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw ImportFailure("写入暂存文件失败（errno " + String(errno) + "）") }
            w += count
          }
        }
        copied += UInt64(n)
        if copied % (64 * 1024 * 1024) == 0 || copied == size { sample?(previous + copied) }
      }
      previous += copied
    }
    return sha.finalize().hex
  }

}
extension Sequence where Element == UInt8 {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}
