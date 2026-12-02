import Foundation

do {
  let args = CommandLine.arguments
  guard args.count == 6 else { throw MediaIssue("用法：PhotoPortMedia 原件 输出目录 配对UUID 模板 文件名") }
  let input = URL(fileURLWithPath: args[1])
  let output = URL(fileURLWithPath: args[2], isDirectory: true)
  guard UUID(uuidString: args[3]) != nil else { throw MediaIssue("配对标识无效") }
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
  let converter = try MotionConverter(templateURL: URL(fileURLWithPath: args[4]))
  guard
    let result = try converter.convertIfNeeded(
      input, name: args[5], directory: output, identifier: args[3],
      verificationClip: output.appendingPathComponent("source.mp4"))
  else { throw MediaIssue("没有检测到动态照片") }
  print(result.anchorAdjustment ? "封面时刻已对齐视频边界" : "实况资源已生成")
} catch {
  FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
  exit(1)
}
