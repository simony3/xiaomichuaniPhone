import AVFoundation
import Photos
import SwiftUI

@main struct PhotoPortApp: App {
  @State private var openUSB = CommandLine.arguments.contains("--usb-full")
  var body: some Scene {
    WindowGroup {
      Group {
        if openUSB { FullUSBView(goHome: { openUSB = false }) } else { Home(openUSB: $openUSB) }
      }
      .onOpenURL { url in
        if url.scheme == "photoport-receiver", url.host == "usb" { openUSB = true }
      }
    }
  }
}
struct Home: View {
  @Binding var openUSB: Bool
  var body: some View {
    NavigationStack {
      List {
        Section("接收照片") {
          NavigationLink {
            DirectView()
          } label: {
            Label {
              VStack(alignment: .leading) {
                Text("从安卓手机接收")
                Text("扫描同一局域网内的配对码").font(.caption).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "qrcode.viewfinder")
            }
          }
          NavigationLink {
            FullUSBView()
          } label: {
            Label {
              VStack(alignment: .leading) {
                Text("从 Mac 接收")
                Text("通过 USB 写入并核对系统图库").font(.caption).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "cable.connector")
            }
          }
        }
      }.navigationTitle("PhotoPort")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
              Image("PhotoPortMark").resizable().frame(width: 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
              Text("PhotoPort").font(.headline)
            }
          }
        }
        .task {
          let request = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("companion-request.json")
          while !Task.isCancelled {
            if let data = try? Data(contentsOf: request),
              let nonce = try? JSONDecoder().decode(String.self, from: data),
              let uuid = UUID(uuidString: nonce),
              uuid.uuidString != UserDefaults.standard.string(forKey: "lastMacHandshake")
            {
              openUSB = true
              return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
          }
        }
    }
  }
}

@MainActor final class DirectModel: ObservableObject {
  @Published var invitation = ""
  @Published var files = [PeerItem]()
  @Published var selected = Set<String>()
  @Published var policy = "capture"
  @Published var zone = TimeZone.current.identifier
  @Published var keep = false
  @Published var status = "在安卓端选择相册并开始分享。"
  @Published var busy = false
  @Published var name = ""
  @Published var offset: Int64 = 0
  @Published var length: Int64 = 0
  @Published var verified = 0
  @Published var failures = [String]()
  @Published var reportURL: URL?
  @Published var groups = [String: Int]()
  @Published var albumBytes = [String: Int64]()
  var selectedBytes: Int64 { selected.reduce(0) { $0 + (albumBytes[$1] ?? 0) } }
  var count: Int { selected.reduce(0) { $0 + (groups[$1] ?? 0) } }
  private var client: PeerClient?
  private var task: Task<Void, Never>?
  func connect() {
    guard !busy else { return }
    do {
      let c = PeerClient(try PeerInvitation(invitation))
      client = nil
      files = []
      groups = [:]
      selected = []
      verified = 0
      failures = []
      reportURL = nil
      busy = true
      task = Task {
        defer { busy = false }
        do {
          let inventory = try await c.inventory()
          try Task.checkCancellation()
          files = inventory
          let byAlbum = Dictionary(grouping: inventory, by: \.album)
          groups = byAlbum.mapValues(\.count)
          albumBytes = byAlbum.mapValues { files in files.reduce(Int64(0)) { $0 + $1.size } }
          client = c
          selected = Set(groups.keys)
          status =
            "已验证发送端身份，可选择接收范围。"
            + (c.sourceProblems.isEmpty ? "" : "发送端另有 \(c.sourceProblems.count) 项无法读取。")
        } catch { status = error.localizedDescription }
      }
    } catch { status = error.localizedDescription }
  }
  func pause() { task?.cancel() }
  func receive() {
    guard let c = client, !busy, let tz = TimeZone(identifier: zone), count > 0 else {
      status = "请选择相册并填写有效时区"
      return
    }
    let chosen = files.filter { selected.contains($0.album) }
    let datePolicy = policy
    let archive = keep
    busy = true
    verified = 0
    failures = c.sourceProblems.map { $0.path + "：" + ($0.reason ?? "原件无法读取") }
    task = Task {
      do { try await ReceiverAccess.acquire() } catch {
        busy = false
        status = "已暂停"
        return
      }
      defer {
        ReceiverAccess.release()
        busy = false
        UIApplication.shared.isIdleTimerDisabled = false
      }
      UIApplication.shared.isIdleTimerDisabled = true
      guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
        status = "需完整照片权限才能回读校验。"
        return
      }
      do {
        let sink = try DirectImport()
        let reportDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          .appendingPathComponent("迁移报告")
        try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        let report = reportDir.appendingPathComponent(UUID().uuidString + ".jsonl")
        FileManager.default.createFile(atPath: report.path, contents: nil)
        reportURL = report
        let log = try FileHandle(forWritingTo: report)
        defer { try? log.close() }
        func logItem(_ item: PeerItem, _ status: String, _ detail: String = "") throws {
          var data = try JSONSerialization.data(
            withJSONObject: [
              "source": item.path, "status": status, "sha256": item.sha256, "detail": detail,
            ], options: .sortedKeys)
          data.append(10)
          try log.write(contentsOf: data)
        }
        for issue in c.sourceProblems {
          var line = try JSONSerialization.data(withJSONObject: [
            "source": issue.path, "status": "unavailable", "detail": issue.reason ?? "原件无法读取",
          ])
          line.append(10)
          try log.write(contentsOf: line)
        }
        for item in chosen {
          try Task.checkCancellation()
          name = item.name
          length = item.size
          offset = 0
          if item.size == 0 {
            try logItem(item, "review", "原件为零字节")
            failures.append(item.path + "：原件为零字节")
            continue
          }
          if !(try await Task.detached {
            try sink.verified(item, keep: archive, policy: datePolicy, timezone: tz)
          }.value) {
            status = "正在接收原始文件"
            let file = try await c.original(item, cache: sink.cache) { n in
              Task { @MainActor in if self.name == item.name { self.offset = n } }
            }
            try Task.checkCancellation()
            status = "正在写入系统图库并回读"
            do {
              try await sink.save(item, file: file, keep: archive, policy: datePolicy, timezone: tz)
            } catch is CancellationError { throw CancellationError() } catch {
              try logItem(item, "review", error.localizedDescription)
              failures.append(item.path + "：" + error.localizedDescription)
              continue
            }
          }
          try await c.acknowledge(item)
          try logItem(item, "verified")
          verified += 1
          let cached = sink.cache.appendingPathComponent(item.id)
          if FileManager.default.fileExists(atPath: cached.path) {
            try FileManager.default.removeItem(at: cached)
          }
        }
        status = "迁移完成，已校验 \(verified) 项，待核对 \(failures.count) 项。"
      } catch {
        status = Task.isCancelled ? "已暂停。重新开始可从已有字节继续。" : "传输暂停：" + error.localizedDescription
      }
    }
  }
}
struct DirectView: View {
  @StateObject private var vm = DirectModel()
  @State private var scan = false
  @State private var showErrors = false
  var body: some View {
    Form {
      Section("配对") {
        Button {
          scan = true
        } label: {
          Label("扫描发送端二维码", systemImage: "qrcode.viewfinder")
        }
        SecureField("或粘贴配对链接", text: $vm.invitation).textInputAutocapitalization(.never)
          .autocorrectionDisabled().accessibilityIdentifier("invite")
        Button("连接发送端") { vm.connect() }.disabled(vm.busy || vm.invitation.isEmpty)
      }
      if !vm.files.isEmpty {
        Section("可接收的相册") {
          ForEach(vm.groups.keys.sorted(), id: \.self) { album in
            Toggle(
              isOn: Binding(
                get: { vm.selected.contains(album) },
                set: { if $0 { vm.selected.insert(album) } else { vm.selected.remove(album) } })
            ) { Text("\(album) · \(vm.groups[album] ?? 0) 项") }
          }
        }.disabled(vm.busy)
        Section("导入设置") {
          Picker("时间依据", selection: $vm.policy) {
            Text("优先原片").tag("capture")
            Text("优先安卓图库").tag("gallery")
            Text("冲突待核对").tag("review")
          }
          TextField("缺省时区", text: $vm.zone).autocorrectionDisabled().textInputAutocapitalization(
            .never)
          Toggle("额外保留小米动态原件", isOn: $vm.keep)
        }.disabled(vm.busy)
        Section {
          if vm.busy {
            Button("暂停直传") { vm.pause() }
          } else {
            Button("开始或继续接收") { vm.receive() }.disabled(vm.count == 0)
          }
          LabeledContent(
            "已选原件",
            value: ByteCountFormatter.string(fromByteCount: vm.selectedBytes, countStyle: .file))
          ProgressView(value: Double(vm.verified), total: Double(max(1, vm.count)))
          Text("图库已校验 \(vm.verified) / \(vm.count) 项").monospacedDigit()
          if !vm.name.isEmpty {
            Text(vm.name).font(.caption)
            Text(
              "\(ByteCountFormatter.string(fromByteCount:vm.offset,countStyle:.file)) / \(ByteCountFormatter.string(fromByteCount:vm.length,countStyle:.file))"
            ).font(.caption.monospacedDigit())
          }
        }
      }
      Text(vm.status).foregroundStyle(.secondary)
      if let report = vm.reportURL, !vm.busy { ShareLink("导出逐项记录", item: report) }
      if !vm.failures.isEmpty {
        DisclosureGroup("待核对 \(vm.failures.count) 项", isExpanded: $showErrors) {
          ForEach(vm.failures, id: \.self) { Text($0).font(.caption) }
        }
      }
    }.navigationTitle("手机直传").onDisappear { if !scan { vm.pause() } }
      .sheet(isPresented: $scan) {
        CodeScanner { value in
          scan = false
          vm.invitation = value
          vm.connect()
        }
      }
  }
}
private struct CodeScanner: UIViewControllerRepresentable {
  let completed: (String) -> Void
  func makeUIViewController(context: Context) -> ScannerController {
    let v = ScannerController()
    v.completed = completed
    return v
  }
  func updateUIViewController(_ c: ScannerController, context: Context) {}
}
private final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  var completed: ((String) -> Void)?
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "PhotoPort.camera")
  private var preview: AVCaptureVideoPreviewLayer?
  private let message = UILabel()
  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    message.textColor = .white
    message.numberOfLines = 0
    message.textAlignment = .center
    view.addSubview(message)
    AVCaptureDevice.requestAccess(for: .video) { granted in
      DispatchQueue.main.async {
        if granted { self.configure() } else { self.message.text = "请允许相机权限，或返回粘贴配对链接。" }
      }
    }
  }
  func configure() {
    guard view.window != nil, let device = AVCaptureDevice.default(for: .video),
      let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
    else {
      message.text = "当前设备无法使用相机，请返回粘贴配对链接。"
      return
    }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else { return }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: .main)
    output.metadataObjectTypes = [.qr]
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    layer.frame = view.bounds
    view.layer.insertSublayer(layer, at: 0)
    preview = layer
    queue.async { self.session.startRunning() }
  }
  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
    message.frame = view.bounds.insetBy(dx: 24, dy: 80)
  }
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    queue.async { self.session.stopRunning() }
  }
  func metadataOutput(
    _ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard let value = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
      let done = completed
    else { return }
    completed = nil
    done(value)
  }
}
