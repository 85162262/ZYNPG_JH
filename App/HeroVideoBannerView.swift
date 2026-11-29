import AVFoundation
import UIKit

/// Muted single-play hero banner displaying the bundled `logo_boot_sharp.mp4` animation at the top of the home screen.
final class HeroVideoBannerView: UIView {
    private let player = AVPlayer()
    private let playerLayer: AVPlayerLayer
    private var hasFinished = false
    private var endObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        self.playerLayer = AVPlayerLayer(player: player)
        super.init(frame: frame)

        backgroundColor = .black
        clipsToBounds = true
        layer.cornerRadius = 22
        layer.cornerCurve = .continuous
        layer.borderWidth = 0
        layer.borderColor = nil

        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .pause

        playerLayer.videoGravity = .resizeAspect
        playerLayer.frame = bounds
        layer.addSublayer(playerLayer)

        if let url = Bundle.main.url(forResource: "logo_boot_sharp", withExtension: "mp4") {
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.hasFinished = true
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stop()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func setAccent(_ tint: UIColor, pulsing: Bool) {
        layer.removeAnimation(forKey: "accentPulse")
        layer.borderWidth = 0
        layer.borderColor = nil
    }

    func resume() {
        guard !hasFinished, player.currentItem != nil else { return }
        if player.timeControlStatus != .playing {
            player.play()
        }
    }

    func pause() {
        player.pause()
    }

    func stop() {
        layer.removeAnimation(forKey: "accentPulse")
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}
