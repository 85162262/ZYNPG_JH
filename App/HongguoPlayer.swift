import AVFoundation
import CoreVideo
import QuartzCore

/// 用 AVPlayer 播放 Go 核心给出的本地地址，并把解码后的帧取出来交给仪表推流。
///
/// 不走 `AVPlayerLayer`：仪表需要的是 `CVPixelBuffer`，所以用
/// `AVPlayerItemVideoOutput` 直接拉帧，避免多一次截图。
final class HongguoPlayer {
    private let player = AVPlayer()
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    private var item: AVPlayerItem?
    private var endObserver: NSObjectProtocol?
    private var progressObserver: Any?
    private var statusObservation: NSKeyValueObservation?

    private(set) var isPlaying = false
    /// 播放器真的进入 playing（而不是刚调了 play() 还在缓冲）。
    private(set) var isActuallyPlaying = false
    /// 已经解出过至少一帧。历史记录以它为准：真正看到画面才算“看过”。
    private(set) var hasDeliveredFrames = false
    /// 最近一帧解码画面。渲染 tick（30fps）与视频帧率不同步时，
    /// `hasNewPixelBuffer` 会有大量空档；空档时回退到这一帧，避免画面
    /// 被「等待画面」覆盖造成闪烁。
    private var lastFrame: CVPixelBuffer?

    var onEnded: (() -> Void)?
    var onFailed: ((String) -> Void)?
    /// 播放中每 10 秒回调一次当前集内位置与时长，宿主据此保存进度。
    /// `AVPlayer` 的周期观察只在真正播放时触发，暂停 / 卡住时不会来。
    var onProgress: ((Double, Double) -> Void)?

    var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    var duration: Double {
        guard let duration = item?.duration.seconds, duration.isFinite else { return 0 }
        return max(0, duration)
    }

    var progress: Double {
        let total = duration
        guard total > 0 else { return 0 }
        return min(1, max(0, currentTime / total))
    }

    init() {
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = true
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            // 只记录真实状态；`isPlaying` 是用户的意图（暂停 / 继续），不能被缓冲卡住改写，
            // 否则卡顿恢复后 SET 就再也暂停不了。
            let playing = player.timeControlStatus == .playing
            DispatchQueue.main.async { [weak self] in
                self?.isActuallyPlaying = playing
            }
        }
    }

    /// - Parameter startAt: 续播位置（秒）。大于 0 时先定位到该处再起播。
    func load(url: URL, autoplay: Bool, startAt seconds: Double = 0) {
        stop()
        hasDeliveredFrames = false
        let newItem = AVPlayerItem(url: url)
        newItem.preferredForwardBufferDuration = 8
        newItem.add(output)
        item = newItem
        player.replaceCurrentItem(with: newItem)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main
        ) { [weak self] _ in
            self?.isPlaying = false
            self?.onEnded?()
        }
        progressObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 10, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let position = time.seconds
            self.onProgress?(position.isFinite ? max(0, position) : 0, self.duration)
        }

        guard autoplay else { return }
        isPlaying = true
        let resume = seconds.isFinite && seconds > 0.5
        let target = CMTime(seconds: resume ? seconds : 0, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            // 定位期间用户可能已经按了暂停，那就不要再自己响起来。
            guard let self, self.isPlaying else { return }
            self.player.play()
        }
    }

    func play() {
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func seek(by seconds: Double) {
        let proposed = currentTime + seconds
        let upper = duration > 0 ? max(0, duration - 0.2) : proposed
        let target = max(0, min(proposed, upper))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        if let progressObserver {
            player.removeTimeObserver(progressObserver)
        }
        progressObserver = nil
        player.pause()
        isPlaying = false
        isActuallyPlaying = false
        // 切集 / 退出时清掉旧画面，否则新片源首帧到达前会闪一下上一集。
        lastFrame = nil
        item?.remove(output)
        player.replaceCurrentItem(with: nil)
        item = nil
    }

    /// 当前显示时刻的帧。
    ///
    /// 渲染 tick 是固定 30fps，而视频帧率可能是 24/25/30fps 且有缓冲空档，
    /// `hasNewPixelBuffer` 为 false 是常态。以前这种情况返回 nil，渲染器就画
    /// 「等待画面」把正常画面盖掉，看起来就是一闪一闪。现在没有新帧时回退到
    /// 最后一帧，画面只会定格、不会闪回提示页。
    func copyFrame() -> CVPixelBuffer? {
        guard item != nil else { return nil }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: time),
           let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            lastFrame = buffer
            hasDeliveredFrames = true
            return buffer
        }
        return lastFrame
    }
}
