import CoreLocation
import CryptoKit
import Foundation
import Photos

// Both receiver screens share one SQLite ledger and one readback journal. Let
// the current Photos transaction finish before admitting another transport.
@MainActor enum ReceiverAccess {
  private static var occupied = false
  static func acquire() async throws {
    while occupied { try await Task.sleep(nanoseconds: 100_000_000) }
    try Task.checkCancellation()
    occupied = true
  }
  static func release() { occupied = false }
}

struct Totals: Codable {
  var added = 0
  var existing = 0
  var verified = 0
  var live = 0
}
final class Importer {
  let docs: URL
  private let ledger: Ledger
  private let photos = PHPhotoLibrary.shared()
  private var albums: [String: PHAssetCollection] = [:]
  init(docs: URL) throws {
    self.docs = docs
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    ledger = try Ledger(at: support.appendingPathComponent("imports.sqlite"))
  }
  private func album(_ membership: (String, String)) throws -> PHAssetCollection {
    let (ref, name) = membership
    if let ready = albums[ref] { return ready }
    let key = "album:" + ref
    let stored = try ledger.get(key)
    if stored == "pending" {
      let options = PHFetchOptions()
      options.predicate = NSPredicate(format: "localizedTitle == %@", name)
      if PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options)
        .count > 0
      {
        throw ImportFailure("相簿创建时中断，存在同名相簿，需要核对：" + name)
      }
    }
    if let stored,
      let found = PHAssetCollection.fetchAssetCollections(
        withLocalIdentifiers: [stored], options: nil
      ).firstObject
    {
      albums[ref] = found
      return found
    }
    try ledger.set(key, "pending")
    var identifier = ""
    var ledgerError: Error?
    try photos.performChangesAndWait {
      let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
      identifier = req.placeholderForCreatedAssetCollection.localIdentifier
      do { try self.ledger.set(key, identifier) } catch { ledgerError = error }
    }
    if let ledgerError { throw ledgerError }
    guard
      let created = PHAssetCollection.fetchAssetCollections(
        withLocalIdentifiers: [identifier], options: nil
      ).firstObject
    else { throw ImportFailure("相簿创建后无法读取：" + name) }
    albums[ref] = created
    return created
  }

  private func retainOriginal(_ item: Item, pack: Package, temp: URL) throws {
    guard let original = item.archive else { return }
    let folder = docs.appendingPathComponent("小米动态原件").appendingPathComponent(original.sha256)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let dest = folder.appendingPathComponent(original.filename)
    if FileManager.default.fileExists(atPath: dest.path) {
      let handle = try FileHandle(forReadingFrom: dest)
      defer { try? handle.close() }
      let n = try handle.seekToEnd()
      guard n == original.size,
        try Package.stream(handle.fileDescriptor, offset: 0, size: n) == original.sha256
      else {
        throw ImportFailure("本机归档的原件发生变化：" + original.filename)
      }
      return
    }
    let staging = temp.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    let file = try pack.extract(original, to: staging)
    try FileManager.default.moveItem(at: file, to: dest)
  }

  private func verify(_ item: Item, _ asset: PHAsset, hashes: [String]) throws {
    guard let date = asset.creationDate, abs(date.timeIntervalSince1970 - item.epoch) < 0.002 else {
      throw ImportFailure("拍摄时间回读不符")
    }
    if let lat = item.latitude, let lon = item.longitude {
      guard let point = asset.location?.coordinate, abs(point.latitude - lat) < 0.00001,
        abs(point.longitude - lon) < 0.00001
      else { throw ImportFailure("定位回读不符") }
    } else if asset.location != nil {
      throw ImportFailure("图库出现了清单中没有的定位")
    }
    guard asset.isFavorite == item.favorite,
      asset.mediaSubtypes.contains(.photoLive)
        == item.resources.contains(where: { $0.role == "pairedVideo" })
    else { throw ImportFailure("收藏或实况类型回读不符") }
    let collections = PHAssetCollection.fetchAssetCollectionsContaining(
      asset, with: .album, options: nil)
    var ids = Set<String>()
    collections.enumerateObjects { c, _, _ in ids.insert(c.localIdentifier) }
    guard
      (item.albumKeys ?? item.albums).allSatisfy({
        albums[$0].map { ids.contains($0.localIdentifier) } == true
      })
    else { throw ImportFailure("相簿归属回读不符") }
    let resources = PHAssetResource.assetResources(for: asset)
    for (index, expected) in item.resources.enumerated() {
      guard
        let res = resources.first(where: {
          $0.type == Self.kind(expected.role) && $0.originalFilename == expected.filename
        })
      else { throw ImportFailure("图库缺少原件：" + expected.filename) }
      let opts = PHAssetResourceRequestOptions()
      opts.isNetworkAccessAllowed = false
      let done = DispatchSemaphore(value: 0)
      var sha = SHA256()
      var readError: Error?
      let receivedHash: String
      if expected.size > 64 * 1024 * 1024 {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        PHAssetResourceManager.default().writeData(for: res, toFile: tmp, options: opts) { error in
          readError = error
          done.signal()
        }
        done.wait()
        if let readError { throw readError }
        let file = try FileHandle(forReadingFrom: tmp)
        defer { try? file.close() }
        let bytes = try file.seekToEnd()
        guard bytes == expected.size else { throw ImportFailure("图库原件字节数不符") }
        receivedHash = try Package.stream(file.fileDescriptor, offset: 0, size: bytes)
      } else {
        PHAssetResourceManager.default().requestData(
          for: res, options: opts,
          dataReceivedHandler: { data in
            autoreleasepool { data.withUnsafeBytes { sha.update(bufferPointer: $0) } }
          },
          completionHandler: {
            readError = $0
            done.signal()
          })
        done.wait()
        if let readError { throw readError }
        receivedHash = sha.finalize().hex
      }
      guard receivedHash == hashes[index] else {
        throw ImportFailure("图库原件 SHA-256 不符：" + expected.filename)
      }
    }
  }

  func verifyCached(_ item: Item, asset: PHAsset) throws {
    let targets = try item.memberships.map(album)
    guard let saved = try recoverReceipt(item, targets: targets),
      let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(saved.utf8)),
      receipt.id == asset.localIdentifier, receipt.hashes.count == item.resources.count
    else { throw ImportFailure("原图库回执缺失或发生变化") }
    try verify(item, asset, hashes: receipt.hashes)
  }

  private static func kind(_ role: String) -> PHAssetResourceType {
    switch role {
    case "video": return .video
    case "pairedVideo": return .pairedVideo
    default: return .photo
    }
  }
  // Store the exact resource hashes used on first import. Rebuilding an equivalent
  // Live Photo can change the container bytes without changing its Xiaomi source.
  private struct Receipt: Codable {
    let id: String
    let hashes: [String]
  }
  private struct Prepared {
    let item: Item
    let urls: [URL]
    let targets: [PHAssetCollection]
  }

  private func recoverReceipt(_ item: Item, targets: [PHAssetCollection]) throws -> String? {
    guard let saved = try ledger.get(item.key) else { return nil }
    if saved != "pending" { return saved }
    guard let album = targets.first else { throw ImportFailure("照片缺少目标相簿") }
    let opt = PHFetchOptions()
    opt.predicate = NSPredicate(
      format: "creationDate >= %@ AND creationDate <= %@",
      Date(timeIntervalSince1970: item.epoch - 0.01) as NSDate,
      Date(timeIntervalSince1970: item.epoch + 0.01) as NSDate)
    let matches = PHAsset.fetchAssets(in: album, options: opt)
    var candidates: [PHAsset] = []
    matches.enumerateObjects { asset, _, _ in
      let resources = PHAssetResource.assetResources(for: asset)
      if resources.contains(where: { $0.originalFilename == item.resources[0].filename }) {
        candidates.append(asset)
      }
    }
    if candidates.isEmpty { return nil }
    guard candidates.count == 1 else { throw ImportFailure("中断后找到多个同名同时间项目，需要核对：" + item.source) }
    let receipt = Receipt(id: candidates[0].localIdentifier, hashes: item.resources.map(\.sha256))
    try verify(item, candidates[0], hashes: receipt.hashes)
    let encoded = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
    try ledger.set(item.key, encoded)
    return encoded
  }

  private func assetsByID(_ ids: [String]) -> [String: PHAsset] {
    guard !ids.isEmpty else { return [:] }
    var found = [String: PHAsset]()
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
      found[asset.localIdentifier] = asset
    }
    return found
  }

  private func groupEnd(_ items: [Item], start: Int) -> Int {
    // Small photos amortize PhotoKit commits; large media keep a short transaction.
    let budget: UInt64 = 96 * 1024 * 1024
    var bytes: UInt64 = 0
    var end = start
    while end < items.count, end - start < 32 {
      let size = items[end].resources.reduce(UInt64(0)) {
        min(budget + 1, $0 + min($1.size, budget + 1))
      }
      if end > start, size > budget - min(bytes, budget) { break }
      bytes += size
      end += 1
    }
    return end
  }

  func run(
    _ files: [URL], selecting keys: Set<String>? = nil, verifiedItem: ((Item, Bool) -> Void)? = nil,
    checkPause: () throws -> Void = {}, progress: (String) -> Void
  ) throws
    -> Totals
  {
    guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
      throw ImportFailure("需要完整图库访问权限才能回读校验和断点续传")
    }
    let partial = docs.appendingPathComponent("逐项校验中.jsonl")
    try Data().write(to: partial, options: .atomic)
    let log = try FileHandle(forWritingTo: partial)
    defer { try? log.close() }
    func record(_ item: Item, _ asset: PHAsset, _ hashes: [String]) throws {
      let line: [String: Any] = [
        "source": item.source, "assetID": asset.localIdentifier,
        "photoKitEpoch": asset.creationDate!.timeIntervalSince1970,
        "hasLocation": asset.location != nil,
        "live": asset.mediaSubtypes.contains(.photoLive), "albums": item.albums,
        "resourceSHA256": hashes,
      ]
      var data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
      data.append(10)
      try log.write(contentsOf: data)
      verifiedItem?(item, asset.mediaSubtypes.contains(.photoLive))
    }
    var totals = Totals()
    for file in files {
      let pack = try Package(file)
      let selected =
        keys.map { allowed in pack.items.filter { allowed.contains($0.key) } } ?? pack.items
      var start = 0
      while start < selected.count {
        let end = groupEnd(selected, start: start)
        try checkPause()
        try autoreleasepool {
          let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
          try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
          defer { try? FileManager.default.removeItem(at: temp) }
          var pending: [Prepared] = []
          let group = selected[start..<end]
          var savedByKey = [String: Receipt]()
          for item in group {
            let targets = try item.memberships.map(album)
            if let saved = try recoverReceipt(item, targets: targets) {
              guard let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(saved.utf8))
              else { throw ImportFailure("上次写入中断，需先核对：" + item.source) }
              savedByKey[item.key] = receipt
            }
          }
          let existing = assetsByID(savedByKey.values.map(\.id))
          for item in group {
            try checkPause()
            try retainOriginal(item, pack: pack, temp: temp)
            let targets = try item.memberships.map(album)
            if let receipt = savedByKey[item.key], let asset = existing[receipt.id] {
              guard receipt.hashes.count == item.resources.count else {
                throw ImportFailure("清单中的资源数量已改变")
              }
              try verify(item, asset, hashes: receipt.hashes)
              try record(item, asset, receipt.hashes)
              totals.existing += 1
              totals.verified += 1
              if asset.mediaSubtypes.contains(.photoLive) { totals.live += 1 }
              continue
            }
            guard item.verifyOnly != true else {
              throw ImportFailure("待复核的原图库项目不存在：" + item.source)
            }
            let subdir = temp.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
            let urls = try item.resources.map {
              try pack.extract($0, to: subdir, original: item.archive)
            }
            pending.append(Prepared(item: item, urls: urls, targets: targets))
          }
          if !pending.isEmpty {
            try checkPause()
            try ledger.setBatch(pending.map { ($0.item.key, "pending") })
            var requests: [String: PHAssetCollectionChangeRequest] = [:]
            var receipts: [Receipt] = []
            var journalError: Error?
            try photos.performChangesAndWait {
              var entries = [(String, String)]()
              // Commit all generated placeholder IDs before PhotoKit can commit.
              // The earlier "pending" records remain available if this transaction fails.
              defer {
                do { try self.ledger.setBatch(entries) } catch { journalError = error }
              }
              for p in pending {
                let create = PHAssetCreationRequest.forAsset()
                create.creationDate = Date(timeIntervalSince1970: p.item.epoch)
                create.isFavorite = p.item.favorite
                if let lat = p.item.latitude, let lon = p.item.longitude {
                  create.location = CLLocation(latitude: lat, longitude: lon)
                }
                for (resource, url) in zip(p.item.resources, p.urls) {
                  let opts = PHAssetResourceCreationOptions()
                  opts.originalFilename = resource.filename
                  opts.shouldMoveFile = true
                  create.addResource(with: Self.kind(resource.role), fileURL: url, options: opts)
                }
                guard let ph = create.placeholderForCreatedAsset else {
                  journalError = ImportFailure("无法取得图库项目标识")
                  return
                }
                for target in p.targets {
                  let id = target.localIdentifier
                  if requests[id] == nil {
                    requests[id] = PHAssetCollectionChangeRequest(for: target)
                  }
                  guard let req = requests[id] else {
                    journalError = ImportFailure("无法更新相簿")
                    return
                  }
                  req.addAssets([ph] as NSArray)
                }
                let receipt = Receipt(
                  id: ph.localIdentifier, hashes: p.item.resources.map(\.sha256))
                do {
                  let data = try JSONEncoder().encode(receipt)
                  entries.append((p.item.key, String(decoding: data, as: UTF8.self)))
                } catch {
                  journalError = error
                  return
                }
                receipts.append(receipt)
              }
            }
            if let journalError { throw journalError }
            let created = assetsByID(receipts.map(\.id))
            for (p, r) in zip(pending, receipts) {
              guard let asset = created[r.id] else { throw ImportFailure("无法读取刚写入的照片") }
              do { try verify(p.item, asset, hashes: r.hashes) } catch {
                throw ImportFailure(p.item.source + "：" + error.localizedDescription)
              }
              try record(p.item, asset, r.hashes)
              totals.added += 1
              totals.verified += 1
              if asset.mediaSubtypes.contains(.photoLive) { totals.live += 1 }
            }
          }
        }
        start = end
        progress("已校验 " + String(totals.verified) + " 项，含 " + String(totals.live) + " 张实况")
      }
    }
    try log.synchronize()
    let final = docs.appendingPathComponent("逐项校验.jsonl")
    if FileManager.default.fileExists(atPath: final.path) {
      _ = try FileManager.default.replaceItemAt(final, withItemAt: partial)
    } else {
      try FileManager.default.moveItem(at: partial, to: final)
    }
    return totals
  }
}
