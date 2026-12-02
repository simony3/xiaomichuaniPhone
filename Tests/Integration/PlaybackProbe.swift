#if targetEnvironment(simulator)
  import UIKit
  import PhotosUI

  @MainActor final class PlaybackProbe: NSObject, PHLivePhotoViewDelegate {
    private var completion: CheckedContinuation<Void, Error>?
    private var began = false
    private func fail(_ text: String) -> NSError {
      NSError(domain: "PhotoPortPlaybackTest", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    func play(_ asset: PHAsset) async throws {
      guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
        let window = scene.windows.first(where: { $0.isKeyWindow })
      else { throw fail("缺少测试窗口") }
      let options = PHLivePhotoRequestOptions()
      options.deliveryMode = .highQualityFormat
      options.isNetworkAccessAllowed = false
      let image: PHLivePhoto = try await withCheckedThrowingContinuation { continuation in
        PHImageManager.default().requestLivePhoto(
          for: asset, targetSize: CGSize(width: 360, height: 240), contentMode: .aspectFit,
          options: options
        ) { image, info in
          if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
          if let image {
            continuation.resume(returning: image)
          } else {
            continuation.resume(throwing: self.fail("无法载入实况"))
          }
        }
      }
      let view = PHLivePhotoView(frame: window.bounds.insetBy(dx: 16, dy: 110))
      view.delegate = self
      window.addSubview(view)
      defer { view.removeFromSuperview() }
      view.livePhoto = image
      began = false
      let timeout = Task {
        try await Task.sleep(nanoseconds: 12_000_000_000)
        if let waiting = completion {
          completion = nil
          waiting.resume(throwing: fail("未收到完整播放结束事件"))
        }
      }
      defer { timeout.cancel() }
      try await withCheckedThrowingContinuation { c in
        completion = c
        view.startPlayback(with: .full)
      }
    }
    func livePhotoView(
      _ livePhotoView: PHLivePhotoView,
      willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle
    ) { if playbackStyle == .full { began = true } }
    func livePhotoView(
      _ livePhotoView: PHLivePhotoView,
      didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle
    ) {
      guard began, playbackStyle == .full, let c = completion else { return }
      completion = nil
      c.resume()
    }
  }
#endif
