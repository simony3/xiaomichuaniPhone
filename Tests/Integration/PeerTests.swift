import AVFoundation
import CryptoKit
import Photos
import XCTest

@testable import PhotoPortReceiver

#if targetEnvironment(simulator)
  final class PeerTests: XCTestCase {
    struct Fixture: Decodable {
      let invitation: String
      let hashes: [String: String]
      let interruptedInvitation: String?
    }
    func fixture() throws -> Fixture {
      let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("photoport-test.json")
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw XCTSkip("Run the paired Android emulator fixture first")
      }
      return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }
    func testRangeResumeAndIdentity() async throws {
      let f = try fixture()
      let invite = try PeerInvitation(f.invitation)
      let client = PeerClient(invite)
      let entries = try await client.inventory()
      XCTAssertEqual(entries.count, 24)
      for r in entries {
        XCTAssertEqual(
          f.hashes[r.path.replacingOccurrences(of: "Pictures/PhotoPort/", with: "")], r.sha256)
      }
      let video = try XCTUnwrap(entries.first { $0.name == "Long.mp4" })
      let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: tmp) }
      let cut: Int64 = 2 * 1024 * 1024
      let task = Task {
        try await client.original(video, cache: tmp) { n in
          if n == cut { withUnsafeCurrentTask { $0?.cancel() } }
        }
      }
      do {
        _ = try await task.value
        XCTFail("Transfer should have stopped at the first complete chunk")
      } catch is CancellationError {}
      var checkpoints = [Int64]()
      let bytes = try await client.original(video, cache: tmp) { checkpoints.append($0) }
      XCTAssertEqual(checkpoints.first, cut)
      XCTAssertEqual(checkpoints.last, video.size)
      XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: bytes)).hex, video.sha256)
      let wrong = try PeerInvitation(
        f.invitation.replacingOccurrences(of: invite.pin, with: String(repeating: "0", count: 64)))
      do {
        _ = try await PeerClient(wrong).inventory()
        XCTFail("Unpinned peer accepted")
      } catch {}
    }
    func testConnectionLossBetweenRanges() async throws {
      let f = try fixture()
      guard let interrupted = f.interruptedInvitation else {
        throw XCTSkip("Start the transport fault fixture")
      }
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      let original = PeerClient(try PeerInvitation(f.invitation))
      let entries = try await original.inventory()
      let video = try XCTUnwrap(entries.first { $0.name == "Long.mp4" })
      let broken = PeerClient(try PeerInvitation(interrupted))
      do {
        _ = try await broken.original(video, cache: directory) { _ in }
        XCTFail("Expected a disconnected transport")
      } catch {}
      let partial = directory.appendingPathComponent(video.id + "/original")
      XCTAssertEqual(
        (try partial.resourceValues(forKeys: [.fileSizeKey])).fileSize, 2 * 1024 * 1024)
      var offsets = [Int64]()
      let result = try await original.original(video, cache: directory) { offsets.append($0) }
      XCTAssertEqual(offsets.first, 2 * 1024 * 1024)
      XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: result)).hex, video.sha256)
    }

    func testOriginalsIntoPhotoKit() async throws {
      let f = try fixture()
      let client = PeerClient(try PeerInvitation(f.invitation))
      let sink = try DirectImport()
      let entries = try await client.inventory()
      XCTAssertEqual(PHPhotoLibrary.authorizationStatus(for: .readWrite), .authorized)
      var ids = Set<String>()
      var live = 0
      var audible = 0
      for item in entries {
        let file = try await client.original(item, cache: sink.cache) { _ in }
        try await sink.save(
          item, file: file, keep: true, policy: "capture",
          timezone: TimeZone(secondsFromGMT: 28800)!)
        XCTAssertTrue(try sink.verified(item, keep: true))
        try await client.acknowledge(item)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let receipt = try JSONDecoder().decode(
          DirectReceipt.self,
          from: Data(contentsOf: docs.appendingPathComponent("直传校验记录/" + item.id + ".json")))
        XCTAssertTrue(ids.insert(receipt.assetID).inserted)
        let ph = try XCTUnwrap(
          PHAsset.fetchAssets(withLocalIdentifiers: [receipt.assetID], options: nil).firstObject)
        if item.kind == "photo" {
          let sec = try XCTUnwrap(Int(item.name.suffix(6).prefix(2)))
          let expected = ISO8601DateFormatter().date(
            from: String(format: "2024-04-06T08:17:%02dZ", sec))!
          XCTAssertEqual(
            try XCTUnwrap(ph.creationDate).timeIntervalSince1970, expected.timeIntervalSince1970,
            accuracy: 0.002)
          XCTAssertEqual(try XCTUnwrap(ph.location).coordinate.latitude, 22.2, accuracy: 0.00001)
        }
        if ph.mediaSubtypes.contains(.photoLive) {
          live += 1
          let resource = try XCTUnwrap(
            PHAssetResource.assetResources(for: ph).first { $0.type == .pairedVideo })
          let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString + ".mov")
          defer { try? FileManager.default.removeItem(at: tmp) }
          try await PHAssetResourceManager.default().writeData(
            for: resource, toFile: tmp, options: nil)
          let tracks = try await AVURLAsset(url: tmp).loadTracks(withMediaType: .audio)
          if !tracks.isEmpty { audible += 1 }
          try await PlaybackProbe().play(ph)

        }
      }
      XCTAssertEqual(ids.count, 24)
      XCTAssertEqual(live, 3)
      XCTAssertEqual(audible, 2)
      for item in entries { XCTAssertTrue(try sink.verified(item, keep: true)) }
    }
  }
#endif
