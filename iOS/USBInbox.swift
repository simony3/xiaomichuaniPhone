import Photos
import SwiftUI

private struct TransferScreen {
  var expected = 0
  var verified = 0
  var live = 0
  var failures = 0
  var albums = 0
  var expectedAlbums = 0
  var phase = "正在连接本地导入队列"
  var album = ""
  var filename = ""
  var statusNote = ""
  var buffered: Int64 = 0
  var paused = false
  var fraction: Double { expected > 0 ? min(1, Double(verified) / Double(expected)) : 0 }
}
struct FullUSBView: View {
  var goHome: (() -> Void)? = nil
  @State private var running = false
  @State private var screen = TransferScreen()
  var body: some View {
    NavigationStack {
      List {
        Section {
          VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
              Text("已校验").font(.headline)
              Spacer()
              Text(screen.fraction.formatted(.percent.precision(.fractionLength(1))))
                .font(.title.bold()).monospacedDigit()
            }
            ProgressView(value: screen.fraction).tint(.blue)
              .accessibilityLabel("图库回读校验进度")
            Text("\(screen.verified.formatted()) / \(screen.expected.formatted()) 项")
              .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
          }.padding(.vertical, 8)
          LabeledContent("实况照片", value: "\(screen.live.formatted()) 张")
          LabeledContent("已有项目的相簿", value: "\(screen.albums) / \(screen.expectedAlbums)")
          if screen.failures > 0 { LabeledContent("待核对", value: "\(screen.failures) 项") }
        }
        Section {
          Button {
            do {
              try FullInbox.setPaused(!screen.paused)
              screen.paused.toggle()
              screen.phase = screen.paused ? "正在暂停：完成当前图库事务后停下" : "正在继续"
            } catch { screen.phase = error.localizedDescription }
          } label: {
            Label(
              screen.paused ? "继续导入" : "暂停导入",
              systemImage: screen.paused ? "play.fill" : "pause.fill")
          }
          Label(screen.phase, systemImage: "externaldrive.connected.to.line.below")
          if !screen.album.isEmpty { LabeledContent("相簿", value: screen.album) }
          if !screen.filename.isEmpty {
            Text(screen.filename).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
          }
          if screen.buffered > 0 {
            LabeledContent(
              "手机上的中转批次",
              value: ByteCountFormatter.string(fromByteCount: screen.buffered, countStyle: .file))
          }
        } header: {
          Text("当前进度")
        } footer: {
          Text("保持 USB 连接，并将此 App 留在前台。计数以系统照片图库的回读结果为准。")
        }
      }.navigationTitle("有线导入")
        .toolbar { if let goHome { Button("传输方式") { goHome() } } }
    }.onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
    ) { _ in
      try? FullInbox.setPaused(true)
      screen.paused = true
      screen.phase = "系统内存压力较高，已请求安全暂停"
    }.task {
      guard !running else { return }
      running = true
      do { try await ReceiverAccess.acquire() } catch {
        running = false
        return
      }
      UIApplication.shared.isIdleTimerDisabled = true
      defer {
        running = false
        ReceiverAccess.release()
        UIApplication.shared.isIdleTimerDisabled = false
      }
      do {
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
          throw ImportFailure("需要完整图库访问权限才能校验原件。")
        }
        let worker = Task.detached(priority: .userInitiated) {
          try FullInbox().process { snapshot in DispatchQueue.main.async { self.screen = snapshot }
          }
        }
        try await withTaskCancellationHandler(
          operation: { try await worker.value }, onCancel: { worker.cancel() })
      } catch { screen.phase = error.localizedDescription }
    }
  }
}
private struct ImportPaused: Error {}
private final class FullInbox {
  static var inboxURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(
      "USBMigration")
  }
  static var pauseFile: URL { inboxURL.appendingPathComponent("session.pause") }
  static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
  }

  static let pauseKey = "fullImportPaused"
  static var paused: Bool {
    UserDefaults.standard.bool(forKey: pauseKey)
      || FileManager.default.fileExists(atPath: pauseFile.path)
  }
  static func setPaused(_ on: Bool) throws {
    if on {
      UserDefaults.standard.set(true, forKey: pauseKey)
      try Data("paused".utf8).write(to: pauseFile, options: .atomic)
    } else {
      for file in [pauseFile, inboxURL.appendingPathComponent("session.stop")]
      where FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
      }
      UserDefaults.standard.set(false, forKey: pauseKey)
    }
  }
  static var hasPlan: Bool {
    FileManager.default.fileExists(
      atPath: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("USBMigration/plan.json").path)
  }
  let installation: String = {
    let key = "PhotoPortInstallation"
    if let id = UserDefaults.standard.string(forKey: key) { return id }
    let id = UUID().uuidString
    UserDefaults.standard.set(id, forKey: key)
    return id
  }()
  let fm = FileManager.default
  var screen = TransferScreen()
  var verifiedSources = Set<String>()
  var problemSources = Set<String>()
  var touchedAlbums = Set<String>()
  var lastUpdate = Date.distantPast
  func note(_ source: String, _ live: Bool, _ albums: [String], _ key: [String]) {
    if verifiedSources.insert(source).inserted && live { screen.live += 1 }
    problemSources.remove(source)
    touchedAlbums.formUnion(key)
    screen.albums = touchedAlbums.count
    screen.verified = verifiedSources.count
    screen.failures = problemSources.count
    screen.album = albums.joined(separator: "、")
    screen.filename = (source as NSString).lastPathComponent
  }
  let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
  let inbox = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("USBMigration")
  var reports: URL { docs.appendingPathComponent("全量导入记录") }
  func write(_ obj: Any, _ file: URL) throws {
    var data = obj
    if var state = obj as? [String: Any], state["state"] != nil {
      state["installation"] = installation
      data = state
    }
    try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]).write(
      to: file, options: .atomic)
  }
  func process(progress: (TransferScreen) -> Void) throws {
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    try fm.createDirectory(at: reports, withIntermediateDirectories: true)
    let state = reports.appendingPathComponent("状态.json")
    guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
      try write(["state": "noFullPermission"], state)
      throw ImportFailure("请在系统设置中允许本 App 完整访问照片")
    }
    let importer = try Importer(docs: docs)
    let free =
      (try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage) ?? 0
    try write(["state": "ready", "capacity": free], state)
    struct OldReceipt: Decodable {
      struct Row: Decodable {
        let source: String
        let live: Bool
        let albums: [String]
      }
      struct Failure: Decodable { let source: String }
      let verified: [Row]
      let failed: [Failure]
    }
    var activeRun: String?
    func loadPlan() throws {
      let planURL = inbox.appendingPathComponent("plan.json")
      guard let data = try? Data(contentsOf: planURL),
        let plan = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let run = plan["run"] as? String, run != activeRun
      else { return }
      activeRun = run
      verifiedSources.removeAll()
      problemSources.removeAll()
      touchedAlbums.removeAll()
      screen = TransferScreen()
      screen.expected = plan["expected"] as? Int ?? 0
      screen.expectedAlbums = plan["albums"] as? Int ?? 0
      for file in try fm.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil)
      where file.lastPathComponent.hasPrefix(run + "-") && file.pathExtension == "json" {
        let receipt = try JSONDecoder().decode(OldReceipt.self, from: Data(contentsOf: file))
        for row in receipt.verified {
          note(
            row.source, row.live, row.albums,
            ["folder:" + (row.source as NSString).deletingLastPathComponent])
        }
        problemSources.formUnion(receipt.failed.map(\.source))
      }
      problemSources.subtract(verifiedSources)
      screen.failures = problemSources.count
    }
    func refresh(_ phase: String) {
      let files =
        (try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey])) ?? []
      screen.buffered = files.filter { $0.pathExtension == "mpack" }.reduce(Int64(0)) { sum, url in
        sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      }
      screen.paused = Self.paused
      screen.phase = phase
      progress(screen)
      lastUpdate = Date()
    }
    let checkpoint = reports.appendingPathComponent("inflight.marker")
    if fm.fileExists(atPath: checkpoint.path) {
      try Self.setPaused(true)
      screen.statusNote = "检测到上次导入意外退出，已保留当前批次"
      try fm.removeItem(at: checkpoint)
    }
    refresh("等待 USB 批次")
    var total = 0
    var live = 0
    var lastHandshake = ""
    var finished = false
    var announcedPause = false
    while !Task.isCancelled {
      try loadPlan()
      if let data = try? Data(contentsOf: docs.appendingPathComponent("companion-request.json")),
        let request = try? JSONDecoder().decode(String.self, from: data),
        let token = UUID(uuidString: request), token.uuidString != lastHandshake
      {
        try write(
          ["state": Self.paused ? "paused" : "ready", "installation": installation],
          reports.appendingPathComponent("handshake-" + token.uuidString + ".json"))
        finished = false
        lastHandshake = token.uuidString
        UserDefaults.standard.set(lastHandshake, forKey: "lastMacHandshake")
      }
      let resume = inbox.appendingPathComponent("session.resume")
      if fm.fileExists(atPath: resume.path) {
        try fm.removeItem(at: resume)
        try Self.setPaused(false)
        screen.statusNote = ""
        finished = false
      }
      if Self.paused {
        if !announcedPause {
          try Self.setPaused(true)
          try write(["state": "paused", "verified": verifiedSources.count], state)
          refresh(screen.statusNote.isEmpty ? "已暂停，进度已保存" : screen.statusNote)
          announcedPause = true
        }
        Thread.sleep(forTimeInterval: 0.5)
        continue
      }
      announcedPause = false
      let stop = inbox.appendingPathComponent("session.stop")
      if fm.fileExists(atPath: stop.path) {
        try fm.removeItem(at: stop)
        try write(["state": "finished", "verifiedThisRun": total, "liveThisRun": live], state)
        refresh("本次有线导入已结束")
        finished = true
      }
      if finished {
        Thread.sleep(forTimeInterval: 0.5)
        continue
      }
      try autoreleasepool {
        let flags = try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
          .filter { url in
            url.pathExtension == "ready"
              && (activeRun.map { url.lastPathComponent.hasPrefix($0 + "-") } ?? false)
          }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
          }
        if flags.isEmpty {
          refresh(screen.buffered > 0 ? "正在接收 USB 批次" : "等待 Mac 发送下一批")
          Thread.sleep(forTimeInterval: 1.5)
          return
        }
        for flag in flags {
          guard let run = activeRun, flag.lastPathComponent.hasPrefix(run + "-") else { continue }
          if Self.paused || Task.isCancelled { return }
          let stem = flag.deletingPathExtension().lastPathComponent
          let pack = inbox.appendingPathComponent(stem + ".mpack")
          let receipt = reports.appendingPathComponent(stem + ".json")
          if !fm.fileExists(atPath: receipt.path) {
            do {
              try write(["batch": stem, "pid": Int(getpid())], checkpoint)
              refresh("写入系统图库并回读原件")
              let result = try consume(pack, stem: stem, importer: importer) { _ in
                if Date().timeIntervalSince(self.lastUpdate) > 0.25 { refresh("写入系统图库并回读原件") }
              }
              total += result.0
              live += result.1
              try fm.removeItem(at: checkpoint)
            } catch is ImportPaused {
              try? fm.removeItem(at: checkpoint)
              return
            } catch {
              try write(
                ["state": "error", "batch": stem, "message": error.localizedDescription], state)
              throw error
            }
          }
          try fm.removeItem(at: flag)
          if fm.fileExists(atPath: pack.path) { try fm.removeItem(at: pack) }
          try write(
            [
              "state": "ready", "last": stem, "verifiedThisRun": total, "liveThisRun": live,
              "pid": Int(getpid()), "footprint": Self.footprint(),
            ], state)
          refresh("本批校验完成")
        }
      }
    }
  }
  func consume(_ url: URL, stem: String, importer: Importer, progress: (String) -> Void) throws -> (
    Int, Int
  ) {
    let items = try Package(url).items
    let omit = inbox.appendingPathComponent(stem + ".omit.json")
    if fm.fileExists(atPath: omit.path) {
      let authorized = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: omit))
      guard authorized.count == items.count,
        items.allSatisfy({ item in
          item.resources.count == 1 && authorized[item.source] == item.resources[0].sha256
        })
      else { throw ImportFailure("跳过清单与当前批次不符") }
      try write(
        ["verified": [], "failed": [], "skipped": items.map(\.source), "declared": items.count],
        reports.appendingPathComponent(stem + ".json"))
      return (0, 0)
    }
    var completed = [[String: Any]]()
    var failed = [[String: String]]()
    func process(_ group: ArraySlice<Item>) throws {
      guard !group.isEmpty else { return }
      do {
        _ = try importer.run(
          [url], selecting: Set(group.map(\.key)),
          verifiedItem: { item, live in
            self.note(item.source, live, item.albums, item.albumKeys ?? item.albums)
          }, checkPause: { if Self.paused || Task.isCancelled { throw ImportPaused() } },
          progress: progress)
      } catch is ImportPaused { throw ImportPaused() } catch {
        if group.count == 1 {
          problemSources.insert(group.first!.source)
          screen.failures = problemSources.subtracting(verifiedSources).count
          failed.append(["source": group.first!.source, "error": error.localizedDescription])
          return
        }
        let n = group.count / 2
        try process(group.prefix(n))
        try process(group.dropFirst(n))
        return
      }
      let data = try Data(contentsOf: docs.appendingPathComponent("逐项校验.jsonl"))
      let lines = try data.split(separator: 10).map { chunk -> [String: Any] in
        guard let row = try JSONSerialization.jsonObject(with: Data(chunk)) as? [String: Any] else {
          throw ImportFailure("回读记录不完整")
        }
        return row
      }
      guard lines.count == group.count else { throw ImportFailure("回读数量不完整") }
      completed += lines
    }
    try process(items[...])
    try write(
      [
        "verified": completed, "failed": failed, "declared": items.count, "pid": Int(getpid()),
        "footprint": Self.footprint(),
      ],
      reports.appendingPathComponent(stem + ".json"))
    return (completed.count, completed.filter { $0["live"] as? Bool == true }.count)
  }
}
