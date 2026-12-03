import AppKit
import SwiftUI

private enum PhotoPortBrand {
  static let icon: NSImage? = Bundle.main.url(forResource: "PhotoPort", withExtension: "icns")
    .flatMap { NSImage(contentsOf: $0) }
}

@main struct PhotoPortMac: App {
  init() {
    if let icon = PhotoPortBrand.icon { NSApplication.shared.applicationIconImage = icon }
  }
  var body: some Scene {
    WindowGroup("PhotoPort") { WorkspaceView().frame(minWidth: 730, minHeight: 560) }
      .defaultSize(width: 850, height: 650)
  }
}

struct TargetDevice: Identifiable, Hashable, Decodable {
  let id: String
  let name: String
  let mode: String
}

@MainActor final class Workspace: ObservableObject {
  @Published var source: URL?
  @Published var workspace: URL?
  @Published var devices = [TargetDevice]()
  @Published var android = [TargetDevice]()
  @Published var androidID = ""
  @Published var deviceID = ""
  @Published var albums = [String: Int]()
  @Published var selected = Set<String>()
  @Published var albumStats = [String: [String: Int]]()
  func selectedStat(_ key: String) -> Int {
    selected.reduce(0) { $0 + (albumStats[$1]?[key] ?? 0) }
  }
  var details: String {
    "动态照片 " + String(selectedStat("motion")) + " 张 · 时间冲突 " + String(selectedStat("conflicts"))
      + " 项 · 缺少原片日期 " + String(selectedStat("missing")) + " 项"
  }
  var estimated: Int {
    selectedStat("bytes") + selectedStat("motionBytes") + (originals ? selectedStat("rawBytes") : 0)
  }
  @Published var bytes = 0
  @Published var total = 0
  @Published var completed = 0
  @Published var review = 0
  @Published var busy = false
  @Published var status = "选择照片文件夹或从安卓手机归档。"
  @Published var report: URL?
  @Published var policy = "capture"
  @Published var zone = TimeZone.current.identifier
  @Published var originals = false
  private var child: Process?

  func choose(_ isSource: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = isSource ? "选择照片来源" : "选择工作目录"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if isSource { source = url } else { workspace = url }
    albums.removeAll()
    selected.removeAll()
    report = nil
    completed = 0
    total = 0
  }
  func run(_ args: [String]) {
    guard !busy, let script = Bundle.main.resourceURL?.appendingPathComponent("bridge/workflow.py")
    else { return }
    busy = true
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-u", script.path] + args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(
      separator: ":")
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PHOTOPORT_MEDIA_TOOL"] =
      Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(
        "PhotoPortMedia"
      ).path
    env["PHOTOPORT_LIVE_TEMPLATE"] =
      Bundle.main.url(forResource: "LiveTemplate", withExtension: "plist")?.path
    process.environment = env
    process.standardOutput = pipe
    process.standardError = pipe
    child = process
    do { try process.run() } catch {
      busy = false
      status = error.localizedDescription
      return
    }
    Task {
      do {
        for try await line in pipe.fileHandleForReading.bytes.lines { receive(line) }
      } catch { status = error.localizedDescription }
      process.waitUntilExit()
      if process.terminationReason == .uncaughtSignal { status = "已暂停。已完成批次的回执保存在工作目录。" }
      busy = false
      child = nil
    }
  }
  func pause() {
    guard let workspace, let child, child.isRunning else { return }
    do {
      try Data().write(to: workspace.appendingPathComponent(".photoport.pause"), options: .atomic)
      status = "已请求暂停，正在完成当前文件。"
    } catch { status = error.localizedDescription }
  }
  func receive(_ line: String) {
    guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
      let kind = o["event"] as? String
    else {
      if !line.isEmpty { status = line }
      return
    }
    if let msg = o["message"] as? String { status = msg }
    switch kind {
    case "targets":
      if let raw = try? JSONSerialization.data(withJSONObject: o["android"] ?? []) {
        android = (try? JSONDecoder().decode([TargetDevice].self, from: raw)) ?? []
        if !android.contains(where: { $0.id == androidID }) {
          androidID = android.count == 1 ? android[0].id : ""
        }
      }
      if let raw = try? JSONSerialization.data(withJSONObject: o["devices"] ?? []) {
        devices = (try? JSONDecoder().decode([TargetDevice].self, from: raw)) ?? []
        if !devices.contains(where: { $0.id == deviceID }) {
          deviceID = devices.count == 1 ? devices[0].id : ""
        }
      }
    case "scan":
      albums = o["albums"] as? [String: Int] ?? [:]
      selected = Set(albums.keys)
      total = o["count"] as? Int ?? 0
      bytes = o["bytes"] as? Int ?? 0
      completed = 0
      albumStats = o["albumStats"] as? [String: [String: Int]] ?? [:]
      status = "扫描完成，可以选择要导入的相册。"
    case "progress", "complete":
      if let n = o["count"] as? Int { total = n }
      if let n = o["verified"] as? Int { completed = n }
      if let n = o["review"] as? Int { review = n }
      if let path = o["report"] as? String {
        report = URL(fileURLWithPath: path)
        status = "导入完成：\(completed) 项通过校验，\(review) 项待核对。"
      }
    default: break
    }
  }
  func scan() {
    guard let source, let workspace else { return }
    status = "正在读取来源目录…"
    run(["scan", source.path, workspace.path, "--zone", zone])
  }
  func archive() {
    guard let workspace else { return }
    status = "正在从已授权的安卓 USB 设备读取原件…"
    run(
      ["archive", workspace.path, "--zone", zone]
        + (androidID.isEmpty ? [] : ["--serial", androidID]))
  }
  func migrate() {
    guard let workspace, let target = devices.first(where: { $0.id == deviceID }),
      let json = try? JSONEncoder().encode(selected.sorted())
    else { return }
    completed = 0
    review = 0
    report = nil
    total = selected.reduce(0) { $0 + (albums[$1] ?? 0) }
    status = "正在准备批次…"
    run(
      [
        "migrate", workspace.path, target.id, "--mode", target.mode, "--policy", policy, "--zone",
        zone,
        "--albums-json", String(decoding: json, as: UTF8.self),
      ] + (originals ? ["--keep-originals"] : []))
  }
}

struct WorkspaceView: View {
  @StateObject private var vm = Workspace()
  var body: some View {
    HSplitView {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("相册").font(.headline)
          Spacer()
          Text("\(vm.selected.count) / \(vm.albums.count)").foregroundStyle(.secondary)
        }
        if vm.albums.isEmpty {
          Text("扫描照片来源后，这里会列出相册。").foregroundStyle(.secondary)
          Spacer()
        } else {
          List(vm.albums.keys.sorted(), id: \.self) { name in
            Toggle(
              isOn: Binding(
                get: { vm.selected.contains(name) },
                set: { value in
                  if value { vm.selected.insert(name) } else { vm.selected.remove(name) }
                })
            ) {
              VStack(alignment: .leading) {
                Text((name as NSString).lastPathComponent)
                Text("\(vm.albums[name] ?? 0) 项 · \(name)").font(.caption).foregroundStyle(
                  .secondary
                ).lineLimit(1)
              }
            }.toggleStyle(.checkbox)
          }.listStyle(.sidebar)
          HStack {
            Button("全选") { vm.selected = Set(vm.albums.keys) }
            Button("清除选择") { vm.selected.removeAll() }
          }
        }
      }.disabled(vm.busy).padding(16).frame(minWidth: 210, idealWidth: 245, maxWidth: 330)
      VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 10) {
          if let icon = PhotoPortBrand.icon {
            Image(nsImage: icon).resizable().scaledToFit().frame(width: 42, height: 42)
              .accessibilityHidden(true)
          }
          Text("照片迁移").font(.largeTitle.weight(.semibold))
        }
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
          GridRow {
            Text("照片来源")
            Button(vm.source?.lastPathComponent ?? "选择文件夹…") { vm.choose(true) }
          }
          if !vm.android.isEmpty {
            GridRow {
              Text("安卓来源")
              Picker("安卓来源", selection: $vm.androidID) {
                Text("选择设备").tag("")
                ForEach(vm.android) {
                  Text($0.name + ($0.mode == "emulator" ? "（模拟器）" : "")).tag($0.id)
                }
              }.labelsHidden()
            }
          }
          GridRow {
            Text("工作目录")
            Button(vm.workspace?.path ?? "选择保存位置…") { vm.choose(false) }.lineLimit(1)
          }
          GridRow {
            Text("接收设备")
            HStack {
              Picker("", selection: $vm.deviceID) {
                Text("选择设备").tag("")
                ForEach(vm.devices) {
                  Text($0.name + ($0.mode == "simulator" ? "（模拟器）" : "")).tag($0.id)
                }
              }.labelsHidden()
              Button("刷新") { vm.run(["targets"]) }
            }
          }
          GridRow {
            Text("时间依据")
            Picker("", selection: $vm.policy) {
              Text("优先原片拍摄时间").tag("capture")
              Text("优先安卓图库时间").tag("gallery")
              Text("冲突项留待核对").tag("review")
            }.labelsHidden()
          }
          GridRow {
            Text("缺省时区")
            TextField("Asia/Shanghai", text: $vm.zone)
          }
        }.disabled(vm.busy)
        Toggle("在 iPhone 文稿中另存小米动态原件", isOn: $vm.originals).disabled(vm.busy)
        Text("Mac 归档保留完整原件。额外保存到手机会增加本机占用。").font(.caption).foregroundStyle(.secondary)
        HStack {
          Button("扫描文件夹") { vm.scan() }.disabled(vm.source == nil || vm.workspace == nil || vm.busy)
          Button("从安卓 USB 归档") { vm.archive() }.disabled(
            vm.workspace == nil || vm.androidID.isEmpty || vm.busy)
        }
        Divider()
        if vm.total > 0 {
          ProgressView(value: Double(vm.completed), total: Double(max(vm.total, 1)))
          Text("图库已校验 \(vm.completed.formatted()) / \(vm.total.formatted()) 项").monospacedDigit()
          if !vm.details.isEmpty { Text(vm.details).font(.caption).foregroundStyle(.secondary) }
          if vm.bytes > 0 {
            Text(
              "已选原件 "
                + ByteCountFormatter.string(
                  fromByteCount: Int64(vm.selectedStat("bytes")), countStyle: .file)
                + " · 预计手机媒体占用 "
                + ByteCountFormatter.string(fromByteCount: Int64(vm.estimated), countStyle: .file)
            ).foregroundStyle(.secondary)
          }
        }
        Text(vm.status).textSelection(.enabled).foregroundStyle(.secondary).lineLimit(4)
        Spacer()
        HStack {
          if vm.busy {
            Button("暂停 Mac 任务") { vm.pause() }
          } else {
            Button("开始或继续导入") { vm.migrate() }.buttonStyle(.borderedProminent).disabled(
              vm.selected.isEmpty || vm.deviceID.isEmpty || vm.workspace == nil)
          }
          if let report = vm.report {
            Button("在访达中查看报告") { NSWorkspace.shared.activateFileViewerSelecting([report]) }
          }
        }
      }.padding(24).frame(minWidth: 460, maxWidth: .infinity, alignment: .leading)
    }.task { if vm.devices.isEmpty { vm.run(["targets"]) } }
  }
}
