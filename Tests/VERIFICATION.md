# 验证说明

测试数据由 `make_fixture.py` 生成，共 24 项，分属两个相册。20 张是普通 JPEG，3 张是带动态视频的 JPEG，1 个是独立的大视频。3 张动态照片覆盖 MicroVideo 和 Container Directory，其中 2 张有音轨、1 张无音轨。测试图用固定时间、GPS 和合成图案，音频为合成正弦波。

## 已执行的检查

| 检查 | 验收条件 |
|---|---|
| 原件读取 | 安卓模拟器上由 MediaStore 授权读取的 24 个 SHA-256 与生成器清单逐项相同 |
| Mac 路线 | 桌面端工作流通过 ADB 归档 24 项，写入独立的 iPhone 模拟器图库，逐项回读 24 项、待核对 0 项 |
| Mac 图形界面 | 只勾选 Camera，相册选择为 1/2，界面返回 13/13 校验成功、0 项待核对 |
| 直传与重试 | iPhone 模拟器从实际运行的安卓发送端拉取原件，24 个图库标识各不相同；重复核对沿用已有标识 |
| 实况 | 3 个系统图库项目有实况类型；原生播放器对每个都返回完整播放开始、结束事件；视频轨道检查得出 2 个有声、1 个无声 |
| 断线续传 | 约 10 MB 视频在第一个 2 MiB 区段后发生真实 TCP 连接中断，恢复时从 2 MiB 开始，完整文件 SHA-256 一致 |
| 对端身份 | 无会话 token 请求返回 403，错误证书指纹被 iOS 客户端拒绝 |

Android 模拟器与 iOS 模拟器通过本机 ADB 端口转发互访。TLS、分块下载、两端的 App 和 PhotoKit 写入均为实际运行。此环境未覆盖实体 Wi-Fi、本地网络权限首次弹窗、相机光学扫码、锁屏与发热，或双手机直传 100 GB 的续航与性能。

## 复现

准备专用 Android 模拟器、已启动的 iPhone 模拟器、Xcode、Android SDK、FFmpeg、ExifTool 和 Python。先编译安卓 APK。下列输入目录应使用新的空目录，接收器的测试图库使用模拟器数据。

```sh
python3 Tests/setup_android_fixture.py --serial "$ANDROID_EMULATOR" \
  --work-dir "$TEST_DIR" --apk android/app/build/outputs/apk/debug/app-debug.apk
python3 Tests/emulator_peer.py --simulator "$IOS_SIMULATOR" \
  --invite-file "$TEST_DIR/invite-local" --hashes "$TEST_DIR/fixture-hashes.json" \
  --build "$TEST_DIR/DerivedData"
python3 bridge/test_pack.py
```

测试脚本仅接受指定的模拟器，局域网测试的回环转发模拟网络拓扑。运行结束后，在安卓端停止分享，配对凭据随服务停止失效。

Mac 路线可使用图形界面，或通过同一个后端复现：

```sh
python3 bridge/workflow.py archive "$JOB" --serial "$ANDROID_EMULATOR" --zone Asia/Shanghai
python3 bridge/workflow.py migrate "$JOB" "$IOS_SIMULATOR" \
  --mode simulator --policy capture --zone Asia/Shanghai --keep-originals
```

在 iPhone 系统「照片」里打开 Camera / Weekend，并将 `jobs/` 中对应任务的批次回执与安卓原件清单比对。源码模式下第一次转换会调用本机 `swiftc` 构建共享转换工具；Mac App 内自带已编译的工具和模板。

Mac 端还用 130 个合成项目验证了跨批次暂停。第 128 项完成后暂停，再次运行沿用第一个批次的回执；最终为 130 个不同的图库标识。可用 `check_mac_resume.py` 在专用 iPhone 模拟器复现。桌面预检也读取过一份 163.58 GB、26,283 项、110 个目录的本地归档，识别出 5,126 项动态标记。该项测试覆盖大清单预检；公开版的双手机直传尚待同量级的实体设备验收。

同一座新模拟器图库先经安卓直传，再由 Mac 归档导入同一批 24 个原件，两条路线的 24 个 PhotoKit 本地标识逐项一致。
