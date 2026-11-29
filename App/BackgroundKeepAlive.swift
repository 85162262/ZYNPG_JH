import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// Keeps ZYNPG_JH running after the user leaves the app or locks the phone.
/// All AVAudioSession / AVAudioPlayer operations run on a dedicated background queue so
/// synchronous CoreAudio IPC never freezes the main thread.
final class BackgroundKeepAlive: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.zynpg.jh.keepalive", qos: .userInitiated)
    private let stateLock = NSLock()
    private var runningFlag = false
    private var generation = UUID()

    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private var restarts = 0
    private var isInterrupted = false
    private var interruptedSince: TimeInterval?
    #if canImport(UIKit)
    private var interruptionTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    var isRunning: Bool {
        stateLock.withLock { runningFlag }
    }
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }

    @discardableResult
    func start() -> Bool {
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !runningFlag else { return false }
            runningFlag = true
            return true
        }
        guard shouldStart else { return true }
        Self.setHolding(true)
        queue.async { [weak self] in
            self?.startOnQueue()
        }
        return true
    }

    func stop() {
        let shouldStop = stateLock.withLock { () -> Bool in
            guard runningFlag else { return false }
            runningFlag = false
            return true
        }
        guard shouldStop else { return }
        Self.setHolding(false)
        endInterruptionBridge()
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func startOnQueue() {
        guard isRunning else { return }
        let run = UUID()
        generation = run
        isInterrupted = false
        interruptedSince = nil
        restarts = 0
        let initial = play(reason: nil)
        guard initial.ok else {
            stateLock.withLock { runningFlag = false }
            Self.setHolding(false)
            return
        }
        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run,
                          let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                    switch type {
                    case .began:
                        self.isInterrupted = true
                        self.interruptedSince = ProcessInfo.processInfo.systemUptime
                        self.beginInterruptionBridge(reason: "音频中断")
                        self.log("后台保持暂停：系统音频中断开始（已申请后台过渡保护）")
                    case .ended:
                        self.isInterrupted = false
                        self.interruptedSince = nil
                        // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                        self.revive(reason: "音频中断结束")
                        if self.player?.isPlaying != true {
                            for delay in [0.25, 0.6, 1.2] {
                                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                                    guard let self, self.isRunning, self.generation == run,
                                          !self.isInterrupted, self.player?.isPlaying != true else { return }
                                    self.revive(reason: "音频中断结束重试")
                                }
                            }
                        }
                    @unknown default:
                        break
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run else { return }
                    self.player = nil
                    self.isInterrupted = false
                    self.interruptedSince = nil
                    self.revive(reason: "系统媒体服务重置")
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run,
                          !self.isInterrupted, self.player?.isPlaying != true else { return }
                    self.revive(reason: "音频路由变化")
                }
            }
        ]
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.generation == run, self.player?.isPlaying != true else { return }
            self.beginInterruptionBridge(reason: "静音恢复")
            if self.isInterrupted {
                guard let since = self.interruptedSince,
                      ProcessInfo.processInfo.systemUptime - since > 15 else { return }
                self.revive(reason: "音频中断超时尝试恢复")
                return
            }
            self.revive(reason: "检测到静音播放已停止")
        }
        watchdog = timer
        timer.resume()
        log("后台保持已开启")
    }

    private func stopOnQueue() {
        generation = UUID()
        isInterrupted = false
        interruptedSince = nil
        watchdog?.cancel(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        log("后台保持已关闭")
    }

    private func beginInterruptionBridge(reason: String) {
        #if canImport(UIKit)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, self.interruptionTask == .invalid else { return }
            var task: UIBackgroundTaskIdentifier = .invalid
            task = UIApplication.shared.beginBackgroundTask(withName: "ZYNPG_JH.KeepAliveBridge") { [weak self] in
                guard let self else { return }
                if self.interruptionTask == task { self.interruptionTask = .invalid }
                UIApplication.shared.endBackgroundTask(task)
                self.queue.async { [weak self] in
                    guard let self, self.isRunning, self.player?.isPlaying != true else { return }
                    self.revive(reason: "后台过渡到期（\(reason)）")
                }
            }
            self.interruptionTask = task
        }
        #endif
    }

    private func endInterruptionBridge() {
        #if canImport(UIKit)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.interruptionTask != .invalid else { return }
            let task = self.interruptionTask
            self.interruptionTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
        #endif
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        restarts += 1
        let result = play(reason: reason)
        // Log the first few and then every 10th so a flapping session cannot flood the log.
        if restarts <= 3 || restarts % 10 == 0 {
            if result.ok {
                log("后台保持已恢复（\(reason)，第 \(restarts) 次）")
            } else {
                let detail = result.error ?? "未知错误"
                log("后台保持恢复失败（\(reason)：\(detail)）")
            }
        }
    }

    private func play(reason: String?) -> (ok: Bool, error: String?) {
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                log("后台保持准备：类别 \(session.category.rawValue)，模式 \(session.mode.rawValue)，选项 \(session.categoryOptions.rawValue)，路由 \(session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))")
            }
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union(.mixWithOthers))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            guard player.play() else {
                self.player = nil
                let message = "系统拒绝播放（类别 \(session.category.rawValue)，模式 \(session.mode.rawValue)，选项 \(session.categoryOptions.rawValue)，路由 \(session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))）"
                if reason == nil {
                    log("后台保持开启失败：\(message)")
                }
                return (false, message)
            }
            isInterrupted = false
            interruptedSince = nil
            endInterruptionBridge()
            return (true, nil)
        } catch {
            if reason == nil { log("后台保持开启失败：\(error.localizedDescription)") }
            return (false, error.localizedDescription)
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
        }
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit {
        stateLock.withLock { runningFlag = false }
        Self.setHolding(false)
        watchdog?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        player?.stop()
    }
}
