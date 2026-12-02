import CryptoKit
import Foundation
import Security

struct PeerItem: Decodable {
  let id, path, album, name, kind, sha256: String
  let size: Int64
  let takenMs: Int64
  let favorite: Bool
  func validate() throws {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    let match = SHA256.hash(data: Data((path + "\0" + sha256).utf8)).hex
    guard path.utf8.count < 4096, !name.isEmpty, name.utf8.count <= 255,
      !parts.contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".." || $0.hasPrefix(".")
          || ["secretalbum", "privatealbum"].contains($0.lowercased())
      }),
      !path.utf8.contains(0), String(parts.last ?? "") == name,
      parts.dropLast().joined(separator: "/") == album,
      ["photo", "video"].contains(kind), size >= 0, sha256.utf8.count == 64,
      sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }), id == match
    else {
      throw ImportFailure("对端清单条目无效")
    }
  }
}
struct PeerProblem: Decodable {
  let path: String
  let reason: String?
}
struct PeerManifest: Decodable {
  let unavailable: [PeerProblem]?
  let version: Int
  let items: [PeerItem]
}
struct PeerInvitation {
  let origin: URL
  let pin: String
  let token: String
  init(_ raw: String) throws {
    guard let c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
      c.scheme == "photoport", let host = c.host, let port = c.port, (1...65535).contains(port),
      c.user == nil, c.password == nil, c.query == nil, ["/", ""].contains(c.path),
      let fragment = c.fragment
    else { throw ImportFailure("请输入安卓发送端显示的完整配对链接") }
    let ipv4 = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
    guard ipv4.count == 4, ipv4.map({ String($0) }).joined(separator: ".") == host,
      ipv4[0] == 10 || ipv4[0] == 127 || (ipv4[0] == 192 && ipv4[1] == 168)
        || (ipv4[0] == 172 && (16...31).contains(ipv4[1])) || (ipv4[0] == 169 && ipv4[1] == 254)
    else { throw ImportFailure("配对地址必须是局域网 IPv4 地址") }
    let f = fragment.split(separator: ".", omittingEmptySubsequences: false)
    guard f.count == 2, f[0].utf8.count == 64,
      f[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      f[1].utf8.count == 32,
      f[1].utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          || $0 == 95
      }),
      let url = URL(string: "https://" + host + ":" + String(port))
    else { throw ImportFailure("配对凭据不完整") }
    origin = url
    pin = String(f[0])
    token = String(f[1])
  }
}
private final class PinnedPeer: NSObject, URLSessionDelegate, URLSessionTaskDelegate,
  @unchecked Sendable
{
  let invitation: PeerInvitation
  init(_ invitation: PeerInvitation) { self.invitation = invitation }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let p = challenge.protectionSpace
    guard p.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      p.host == invitation.origin.host,
      p.port == invitation.origin.port, let trust = p.serverTrust,
      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let cert = chain.first,
      SHA256.hash(data: SecCertificateCopyData(cert) as Data).hex == invitation.pin
    else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
final class PeerClient {
  private let invitation: PeerInvitation
  private(set) var sourceProblems = [PeerProblem]()
  private let session: URLSession
  init(_ invite: PeerInvitation) {
    invitation = invite
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 25
    cfg.timeoutIntervalForResource = 90
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    cfg.httpShouldSetCookies = false
    cfg.allowsCellularAccess = false
    session = URLSession(configuration: cfg, delegate: PinnedPeer(invite), delegateQueue: nil)
  }
  deinit { session.invalidateAndCancel() }
  private func request(_ path: String) -> URLRequest {
    var r = URLRequest(url: invitation.origin.appendingPathComponent(path))
    r.setValue("Bearer " + invitation.token, forHTTPHeaderField: "Authorization")
    return r
  }
  func inventory() async throws -> [PeerItem] {
    let (file, response) = try await session.download(for: request("v1/manifest"))
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize,
      size <= 32 * 1024 * 1024
    else { throw ImportFailure("读取发送端清单失败") }
    let m = try JSONDecoder().decode(PeerManifest.self, from: Data(contentsOf: file))
    var ids = Set<String>()
    guard m.version == 1 else { throw ImportFailure("发送端协议版本不兼容") }
    for item in m.items {
      try item.validate()
      guard ids.insert(item.id).inserted else { throw ImportFailure("来源清单重复") }
    }
    sourceProblems = m.unavailable ?? []
    return m.items
  }
  func original(_ item: PeerItem, cache: URL, progress: @escaping (Int64) -> Void) async throws
    -> URL
  {
    if item.size == 0 { throw MediaIssue("源文件为零字节") }
    let dir = cache.appendingPathComponent(item.id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("original")
    if !FileManager.default.fileExists(atPath: file.path) {
      FileManager.default.createFile(atPath: file.path, contents: nil)
    }
    let writer = try FileHandle(forUpdating: file)
    defer { try? writer.close() }
    var offset = Int64(try writer.seekToEnd())
    if offset > item.size {
      try writer.truncate(atOffset: 0)
      offset = 0
    }
    progress(offset)
    while offset < item.size {
      try Task.checkCancellation()
      let end = min(offset + 2 * 1024 * 1024, item.size) - 1
      var req = request("v1/media/" + item.id)
      req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
      let (chunkFile, r) = try await session.download(for: req)
      guard let http = r as? HTTPURLResponse, http.statusCode == 206,
        http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(end)/\(item.size)",
        http.value(forHTTPHeaderField: "ETag") == "\"" + item.sha256 + "\"",
        (try chunkFile.resourceValues(forKeys: [.fileSizeKey])).fileSize == Int(end - offset + 1)
      else { throw ImportFailure("分块长度或来源标识不匹配") }
      try writer.write(contentsOf: Data(contentsOf: chunkFile))
      offset = end + 1
      progress(offset)
    }
    try writer.synchronize()
    guard
      try Package.stream(writer.fileDescriptor, offset: 0, size: UInt64(item.size)) == item.sha256
    else {
      try writer.truncate(atOffset: 0)
      throw ImportFailure("接收的原件哈希不符，重新连接可重试")
    }
    return file
  }
  func acknowledge(_ item: PeerItem) async throws {
    var r = request("v1/verified/" + item.id)
    r.httpMethod = "POST"
    r.httpBody = Data()
    let (_, resp) = try await session.data(for: r)
    guard (resp as? HTTPURLResponse)?.statusCode == 204 else { throw ImportFailure("发送端未收到校验回执") }
  }
}
