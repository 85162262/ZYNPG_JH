import CoreImage
import CoreGraphics
import Foundation
import UIKit
import VideoToolbox

enum ZeehoStreamPhase: Equatable, Sendable {
    case idle
    case connecting
    case connectedWaitingVideo
    case streaming
    case retrying
}

struct ZeehoAltSlotStats: Sendable {
    let decodedFrames: Int
    let waitingForIDR: Bool
    let skipping: Bool
    let hasImage: Bool
    let lastDecodedAge: Double?

    static let empty = ZeehoAltSlotStats(
        decodedFrames: 0,
        waitingForIDR: true,
        skipping: false,
        hasImage: false,
        lastDecodedAge: nil
    )
}

/// Runs codecs and TCP writes off the CarPlay receive queue.
final class ZeehoOutput {
    typealias TelemetryProvider = @Sendable () -> (telemetry: ZeehoVehicleTelemetry, connected: Bool, boundName: String?)
    typealias FusionOverlayProvider = @Sendable (ReceiverConfiguration.UltraDisplayMode, TimeInterval) -> FusionOverlayState

    static let width = 1024
    static let height = 600
    static let defaultFPS = 60
    static let fps = defaultFPS

    static func bitrate(forFPS fps: Int) -> Int {
        if fps >= 50 { return 6_000_000 }
        if fps >= 30 { return 3_500_000 }
        return 2_500_000
    }

    private let queue = DispatchQueue(label: "local.zynpg.jh.zeeho", qos: .userInitiated)
    private let altQueue = DispatchQueue(label: "local.zynpg.jh.zeeho.alt", qos: .userInitiated)
    private let configLock = NSLock()
    private var ultraMode: ReceiverConfiguration.UltraDisplayMode = .overlayBar
    private var keyMap: ZeehoKeyMapConfig = ZeehoKeyMapConfig.load()
    private var telemetryProvider: TelemetryProvider?
    private var fusionOverlayProvider: FusionOverlayProvider?
    /// 应用市场前台时由 `AppScreenHost` 提供整屏画面。
    private var appScreenProvider: (() -> CVPixelBuffer?)?
    private var session: Session?

    deinit { stop() }

    func setUltraDisplayMode(_ mode: ReceiverConfiguration.UltraDisplayMode) {
        configLock.withLock { ultraMode = mode }
        session?.setUltraDisplayMode(mode)
    }

    func currentUltraDisplayMode() -> ReceiverConfiguration.UltraDisplayMode {
        configLock.withLock { ultraMode }
    }

    func setTelemetryProvider(_ provider: TelemetryProvider?) {
        configLock.withLock { telemetryProvider = provider }
        session?.setTelemetryProvider(provider)
    }

    func setFusionOverlayProvider(_ provider: FusionOverlayProvider?) {
        configLock.withLock { fusionOverlayProvider = provider }
        session?.setFusionOverlayProvider(provider)
    }

    func setAppScreenProvider(_ provider: (() -> CVPixelBuffer?)?) {
        configLock.withLock { appScreenProvider = provider }
        session?.setAppScreenProvider(provider)
    }

    func updateKeyMap(_ newMap: ZeehoKeyMapConfig) {
        configLock.withLock { keyMap = newMap }
        session?.updateKeyMap(newMap)
    }

    func start(localAddress: String, targetAddress: String, phone: ZeehoPhoneInfo,
               targetFPS: Int = ZeehoOutput.defaultFPS,
               keyControlEnabled: Bool = true,
               keyMap: ZeehoKeyMapConfig? = nil,
               customLeftDoubleTapAction: ZeehoCustomLeftDoubleTapAction = .playPause,
               onState: @escaping (String) -> Void, onPhase: ((ZeehoStreamPhase) -> Void)? = nil,
               onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void,
               requestAltKeyframe: @escaping () -> Void = {},
               onControl: ((CarPlayControl) -> Void)? = nil) {
        stop()
        let (initialMode, initialProvider, initialFusionProvider, storedMap, initialAppProvider) = configLock.withLock {
            if let keyMap { self.keyMap = keyMap }
            return (ultraMode, telemetryProvider, fusionOverlayProvider, self.keyMap, appScreenProvider)
        }
        let resolvedMap: ZeehoKeyMapConfig = keyMap ?? {
            var m = storedMap
            if customLeftDoubleTapAction != .playPause && m == .defaults {
                m.customDouble = customLeftDoubleTapAction.buttonAction
            }
            return m
        }()
        let next = Session(queue: queue, altQueue: altQueue, localAddress: localAddress, targetAddress: targetAddress,
                           phone: phone, targetFPS: targetFPS, keyControlEnabled: keyControlEnabled,
                           keyMap: resolvedMap,
                           ultraMode: initialMode, telemetryProvider: initialProvider,
                           fusionOverlayProvider: initialFusionProvider,
                           onState: onState, onPhase: onPhase, onLog: onLog,
                           requestKeyframe: requestKeyframe, requestAltKeyframe: requestAltKeyframe,
                           onControl: onControl)
        session = next
        next.setAppScreenProvider(initialAppProvider)
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func appendAlt(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.appendAlt(data, keyframe: keyframe)
    }

    func altSlotStats() -> ZeehoAltSlotStats {
        session?.altSlotStats() ?? .empty
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        Thread.detachNewThread { previous.cancel() }
        queue.async { previous.close() }
        altQueue.async { previous.closeAlt() }
    }

    /// Independent H.264 decoder pipeline used separately for primary (type 110) and altScreen (type 111).
    private final class DecoderSlot: @unchecked Sendable {
        let queue: DispatchQueue
        let label: String
        let onLog: (String) -> Void
        let requestKeyframe: (() -> Void)?

        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var paused = false
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var decoder: ZeehoH264Decoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var reportedFirstDecode = false
        private var warmedSubstantiveFrame = false
        private var latest: CVPixelBuffer?
        private var lastDecoderCreateFailure = -Double.infinity
        private var decoderCreatedAt = -Double.infinity
        private var lastRecoveryRequest = -Double.infinity
        private var decodedFrameCount = 0
        private var lastDecodedUptime: Double?
        private var lastDecodeLog = -Double.infinity

        init(queue: DispatchQueue, label: String, onLog: @escaping (String) -> Void, requestKeyframe: (() -> Void)?) {
            self.queue = queue
            self.label = label
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func currentLatest() -> CVPixelBuffer? {
            lock.withLock { latest }
        }

        func stats() -> ZeehoAltSlotStats {
            let now = ProcessInfo.processInfo.systemUptime
            return lock.withLock {
                ZeehoAltSlotStats(
                    decodedFrames: decodedFrameCount,
                    waitingForIDR: waitingForIDR,
                    skipping: skipping,
                    hasImage: latest != nil,
                    lastDecodedAge: lastDecodedUptime.map { max(0, now - $0) }
                )
            }
        }

        func setPaused(_ newPaused: Bool) {
            let (changed, shouldRequest) = lock.withLock { () -> (Bool, Bool) in
                guard paused != newPaused else { return (false, false) }
                paused = newPaused
                if newPaused {
                    waitingForIDR = true
                    skipping = false
                }
                return (true, !newPaused && !cancelled && acceptingFrames)
            }
            guard changed else { return }
            if newPaused {
                queue.async { [self] in
                    decoder?.invalidate()
                    decoder = nil
                }
            } else if shouldRequest {
                requestKeyframe?()
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            let now = ProcessInfo.processInfo.systemUptime
            let (isPaused, allowWarmFirstFrame, accepted, needsKeyframe) = lock.withLock { () -> (Bool, Bool, Bool, Bool) in
                guard !cancelled, acceptingFrames else { return (false, false, false, false) }
                if paused {
                    let canWarm = keyframe && queued == 0 && (!reportedFirstDecode || (!warmedSubstantiveFrame && data.count >= 1024))
                    if canWarm {
                        queued += 1
                        return (true, true, true, false)
                    }
                    return (true, false, false, false)
                }
                // Reserve extra queue headroom for recovery keyframes so an IDR is not dropped while skipping backlog.
                let maxQueue = keyframe ? 12 : 6
                if queued >= maxQueue {
                    let wasSkipping = skipping
                    skipping = true
                    let request = !wasSkipping || (now - lastRecoveryRequest >= 1.5)
                    if request { lastRecoveryRequest = now }
                    return (false, false, false, request)
                }
                if skipping && !keyframe {
                    let request = now - lastRecoveryRequest >= 1.5
                    if request { lastRecoveryRequest = now }
                    return (false, false, false, request)
                }
                skipping = false
                queued += 1
                return (false, false, true, false)
            }
            if isPaused && !allowWarmFirstFrame {
                // Keep SPS/PPS warm while paused so switching back only needs a fresh IDR frame.
                if let units = try? AnnexB.units(in: data) {
                    var psUnits: [Data] = []
                    for unit in units where VideoCodec.h264.parameterSet(unit) != nil {
                        psUnits.append(unit)
                    }
                    if !psUnits.isEmpty {
                        lock.withLock {
                            for unit in psUnits {
                                if parameters.absorb(unit) { waitingForIDR = true }
                            }
                        }
                    }
                }
                return
            }
            if needsKeyframe { requestKeyframe?() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames && (!paused || allowWarmFirstFrame) }) else { return }
                decode(data, keyframe: keyframe)
                if lock.withLock({ paused }) {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { waitingForIDR = true }
                }
            }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }

        func close() {
            lock.withLock {
                acceptingFrames = false
                warmedSubstantiveFrame = false
                latest = nil
                decoded = nil
                decodeError = nil
                decodedFrameCount = 0
                lastDecodedUptime = nil
                lastRecoveryRequest = -Double.infinity
                lastDecoderCreateFailure = -Double.infinity
                decoderCreatedAt = -Double.infinity
            }
            decoder?.invalidate()
            decoder = nil
        }

        private func decode(_ data: Data, keyframe: Bool) {
            var didCreateDecoder = false
            do {
                var picture: [Data] = []
                var psUnits: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        psUnits.append(unit)
                    } else { picture.append(unit) }
                }
                let now = ProcessInfo.processInfo.systemUptime
                let (needsCreate, configRecord, canCreateAfterFailure, shouldRequestForWaiting) = lock.withLock { () -> (Bool, Data?, Bool, Bool) in
                    for unit in psUnits {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    }
                    guard waitingForIDR else { return (false, nil, true, false) }
                    guard parameters.isComplete, keyframe, !picture.isEmpty else {
                        let shouldReq = !paused && !picture.isEmpty && (now - lastRecoveryRequest >= 1.5)
                        if shouldReq { lastRecoveryRequest = now }
                        return (true, nil, true, shouldReq)
                    }
                    guard now - lastDecoderCreateFailure >= 0.5 else {
                        return (true, nil, false, false)
                    }
                    return (true, try? parameters.decoderConfigurationRecord(), true, false)
                }
                if needsCreate {
                    if !canCreateAfterFailure {
                        queue.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                            guard let self else { return }
                            let shouldReq = self.lock.withLock {
                                !self.cancelled && self.acceptingFrames && !self.paused && self.waitingForIDR
                            }
                            if shouldReq { self.requestKeyframe?() }
                        }
                        return
                    }
                    guard let configRecord else {
                        if shouldRequestForWaiting { requestKeyframe?() }
                        return
                    }
                    decoder?.invalidate()
                    decoder = nil
                    do {
                        decoder = try ZeehoH264Decoder(configuration: configRecord,
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                    } catch {
                        lock.withLock { lastDecoderCreateFailure = ProcessInfo.processInfo.systemUptime }
                        throw error
                    }
                    didCreateDecoder = true
                    lock.withLock {
                        decoderCreatedAt = ProcessInfo.processInfo.systemUptime
                        waitingForIDR = false
                    }
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    let isFirst = lock.withLock { () -> Bool in
                        latest = image
                        decodedFrameCount += 1
                        lastDecodedUptime = ProcessInfo.processInfo.systemUptime
                        if keyframe && data.count >= 1024 {
                            warmedSubstantiveFrame = true
                        }
                        if !reportedFirstDecode {
                            reportedFirstDecode = true
                            return true
                        }
                        return false
                    }
                    if isFirst {
                        onLog("\(label)首帧解码成功：\(CVPixelBufferGetWidth(image))×\(CVPixelBufferGetHeight(image))")
                    }
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                let shouldLog = lock.withLock { () -> Bool in
                    decoded = nil
                    decodeError = nil
                    waitingForIDR = true
                    let now = ProcessInfo.processInfo.systemUptime
                    if didCreateDecoder || now - decoderCreatedAt < 0.25 {
                        lastDecoderCreateFailure = now
                    }
                    if now - lastDecodeLog > 4 {
                        lastDecodeLog = now
                        return true
                    }
                    return false
                }
                if shouldLog {
                    onLog("\(label)解码恢复：\(error.localizedDescription)")
                }
                requestKeyframe?()
            }
        }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let altQueue: DispatchQueue
        let localAddress: String
        let targetAddress: String
        let phone: ZeehoPhoneInfo
        let targetFPS: Int
        let keyControlEnabled: Bool
        let translator: ZeehoKeyTranslator
        let onState: (String) -> Void
        let onPhase: ((ZeehoStreamPhase) -> Void)?
        let onLog: (String) -> Void
        let onControl: ((CarPlayControl) -> Void)?

        private let lock = NSLock()
        private var cancelled = false
        private var encoded: Result<H264EncodedFrame, Error>?

        private let mainSlot: DecoderSlot
        private let altSlot: DecoderSlot

        private var connection: ZeehoConnection?
        private var encoder: H264Encoder?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var encoderCreatedAt = -Double.infinity
        private var lastEncoderCreateFailure = -Double.infinity
        private var lastEncodeLog = -Double.infinity
        private var status = ""
        private var reportedPhase: ZeehoStreamPhase = .idle
        private var ultraMode: ReceiverConfiguration.UltraDisplayMode
        private var telemetryProvider: TelemetryProvider?
        private var fusionOverlayProvider: FusionOverlayProvider?
        /// 应用市场前台时提供整屏画面，优先级高于所有仪表模式。
        private var appScreenProvider: (() -> CVPixelBuffer?)?
        private let ultraRenderer = ZeehoUltraRenderer()

        init(queue: DispatchQueue, altQueue: DispatchQueue, localAddress: String, targetAddress: String,
             phone: ZeehoPhoneInfo, targetFPS: Int, keyControlEnabled: Bool,
             keyMap: ZeehoKeyMapConfig,
             ultraMode: ReceiverConfiguration.UltraDisplayMode, telemetryProvider: TelemetryProvider?,
             fusionOverlayProvider: FusionOverlayProvider?,
             onState: @escaping (String) -> Void, onPhase: ((ZeehoStreamPhase) -> Void)?,
             onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void,
             requestAltKeyframe: @escaping () -> Void,
             onControl: ((CarPlayControl) -> Void)?) {
            self.queue = queue
            self.altQueue = altQueue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.targetFPS = max(15, min(60, targetFPS))
            self.keyControlEnabled = keyControlEnabled
            self.ultraMode = ultraMode
            self.telemetryProvider = telemetryProvider
            self.fusionOverlayProvider = fusionOverlayProvider
            self.onState = onState
            self.onPhase = onPhase
            self.onLog = onLog
            self.onControl = onControl
            self.mainSlot = DecoderSlot(queue: queue, label: "极核主屏", onLog: onLog, requestKeyframe: requestKeyframe)
            self.altSlot = DecoderSlot(queue: altQueue, label: "极核副屏 111", onLog: onLog, requestKeyframe: requestAltKeyframe)
            self.translator = ZeehoKeyTranslator(
                keyMap: keyMap,
                onControl: { control in onControl?(control) },
                onLog: onLog
            )
            applyDecodingPolicy(for: ultraMode)
        }

        func updateKeyMap(_ newMap: ZeehoKeyMapConfig) {
            translator.updateKeyMap(newMap)
        }

        func setUltraDisplayMode(_ mode: ReceiverConfiguration.UltraDisplayMode) {
            lock.withLock { ultraMode = mode }
            applyDecodingPolicy(for: mode)
        }

        private func applyDecodingPolicy(for mode: ReceiverConfiguration.UltraDisplayMode) {
            switch mode {
            case .overlayBar, .off:
                mainSlot.setPaused(false)
                altSlot.setPaused(true)
            case .fusionMap:
                mainSlot.setPaused(true)
                altSlot.setPaused(false)
            case .fullCluster:
                mainSlot.setPaused(true)
                altSlot.setPaused(true)
            }
        }

        func setTelemetryProvider(_ provider: TelemetryProvider?) {
            lock.withLock { telemetryProvider = provider }
        }

        func setFusionOverlayProvider(_ provider: FusionOverlayProvider?) {
            lock.withLock { fusionOverlayProvider = provider }
        }

        func setAppScreenProvider(_ provider: (() -> CVPixelBuffer?)?) {
            lock.withLock { appScreenProvider = provider }
        }

        private func handleKeyEvent(_ event: ZeehoKeyEvent) {
            guard active else { return }
            guard keyControlEnabled else {
                onLog("收到极核把件按键事件，当前已关闭把件控制转发")
                return
            }
            translator.handle(event)
        }

        func start() {
            report("正在连接极核仪表…")
            reportPhase(.connecting)
            Thread.detachNewThread { [self] in
                defer {
                    encoder?.invalidate()
                    encoder = nil
                }
                var failures = 0
                while active {
                    let liveLocalIP = ReceiverConfiguration.localIPv4Address(inSameSubnet24As: targetAddress)
                    if failures > 0 && liveLocalIP == nil {
                        report("等待极核 Wi-Fi 恢复…")
                        reportPhase(.retrying)
                        Thread.sleep(forTimeInterval: 0.5)
                        continue
                    }
                    reportPhase(.connecting)
                    let current = ZeehoConnection(localIP: liveLocalIP ?? localAddress, targetIP: targetAddress,
                        profile: .zeeho62, phone: phone, onKeyEvent: { [weak self] event in
                            self?.handleKeyEvent(event)
                        }, log: onLog)
                    let shouldStart = lock.withLock { () -> Bool in
                        guard !cancelled else { return false }
                        connection = current
                        return true
                    }
                    guard shouldStart else { break }

                    do {
                        try current.start()
                        guard active else {
                            current.close()
                            break
                        }
                        failures = 0
                        report("仪表已连接，等待 CarPlay 画面…")
                        reportPhase(.connectedWaitingVideo)
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        while active {
                            try current.checkHealth()
                            let (mode, provider, fusionProvider, appProvider) = lock.withLock {
                                (ultraMode, telemetryProvider, fusionOverlayProvider, appScreenProvider)
                            }
                            // 应用前台时整屏由应用自己绘制，不再要求 CarPlay 主画面就绪。
                            let appFrame = appProvider?()
                            let requiresMainFrame = (mode == .overlayBar || mode == .off)
                            // 模拟器模式没有 CarPlay 画面源，未进应用市场时用占位帧顶着，
                            // 否则一直不发帧，PC 侧 6 秒拉不到帧就会把会话关掉。
                            let idleFallback = LANSimulator.isActive
                            if appFrame == nil && requiresMainFrame && !idleFallback && mainSlot.currentLatest() == nil {
                                Thread.sleep(forTimeInterval: 0.01)
                                continue
                            }
                            let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                            if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.01)); continue }
                            try current.waitForH264Request()
                            nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(targetFPS)
                            guard active else { break }

                            let buildFrame: () -> CVPixelBuffer? = {
                                if let appFrame { return appFrame }
                                // 局域网模拟器没有 CarPlay 画面源：所有仪表模式都要有兜底帧。
                                // 否则 .overlayBar / .off 会因为 mainSlot 为空而编码不出首帧，
                                // 3 秒恢复超时后 close() 发「停止投屏」→ PC early eof → 重新探针，
                                // 表现就是握手成功后每 3~4 秒断一次。占位帧只生成一次并缓存。
                                let fallback = LANSimulator.isActive ? self.simulatorIdleFrameImage() : nil
                                let nowWall = Date().timeIntervalSince1970
                                let nowUptime = ProcessInfo.processInfo.systemUptime
                                switch mode {
                                case .fusionMap:
                                    let altImage = self.altSlot.currentLatest()
                                    let fittedAlt = altImage.flatMap { try? self.fittedImage($0) }
                                    let snap = provider?() ?? (.empty, false, nil)
                                    let overlayState = fusionProvider?(mode, nowUptime) ?? .empty
                                    return self.ultraRenderer.renderFusionDashboard(
                                        mapSource: fittedAlt,
                                        telemetry: snap.telemetry,
                                        connected: snap.connected,
                                        boundName: snap.boundName,
                                        now: nowWall,
                                        overlayState: overlayState
                                    ) ?? fallback
                                case .fullCluster:
                                    let snap = provider?() ?? (.empty, false, nil)
                                    let overlayState = fusionProvider?(mode, nowUptime) ?? .empty
                                    return self.ultraRenderer.renderFullCluster(
                                        telemetry: snap.telemetry,
                                        connected: snap.connected,
                                        boundName: snap.boundName,
                                        now: nowWall,
                                        overlayState: overlayState
                                    ) ?? fallback
                                case .overlayBar:
                                    guard let base = self.mainSlot.currentLatest() ?? fallback else { return nil }
                                    let fitted = (try? self.fittedImage(base)) ?? base
                                    let snap = provider?() ?? (.empty, false, nil)
                                    return self.ultraRenderer.compositeOverlay(
                                        onto: fitted,
                                        telemetry: snap.telemetry,
                                        connected: snap.connected,
                                        boundName: snap.boundName,
                                        now: nowWall
                                    ) ?? fallback
                                case .off:
                                    return self.mainSlot.currentLatest() ?? fallback
                                }
                            }

                            let result = buildFrame().flatMap {
                                encodeFrameBuffer($0, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            let statusLabel: String
                            if appFrame != nil {
                                statusLabel = "正在投屏 · 应用市场 · \(targetFPS) FPS"
                            } else {
                                switch mode {
                                case .fusionMap: statusLabel = "正在投屏 · 融合地图仪表 · \(targetFPS) FPS"
                                case .fullCluster: statusLabel = "正在投屏 · 全屏数字仪表 · \(targetFPS) FPS"
                                case .overlayBar: statusLabel = "正在投屏 · CarPlay + 悬浮条 · \(targetFPS) FPS"
                                case .off: statusLabel = "正在投屏 · 1024×600 · \(targetFPS) FPS"
                                }
                            }
                            guard let result else {
                                var recovered = buildFrame().flatMap {
                                    encodeFrameBuffer($0, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                }
                                let recoveryDeadline = ProcessInfo.processInfo.systemUptime + 3.0
                                while active && recovered == nil && ProcessInfo.processInfo.systemUptime < recoveryDeadline {
                                    try current.checkHealth()
                                    Thread.sleep(forTimeInterval: 0.05)
                                    guard active else { break }
                                    recovered = buildFrame().flatMap {
                                        encodeFrameBuffer($0, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard active else { break }
                                guard let recovered else { throw ZeehoError.timeout("等待 H.264 编码画面") }
                                try current.sendH264(recovered.data)
                                first = false
                                report(statusLabel)
                                reportPhase(.streaming)
                                continue
                            }
                            try current.sendH264(result.data)
                            first = false
                            report(statusLabel)
                            reportPhase(.streaming)
                        }
                    } catch {
                        current.close()
                        lock.withLock {
                            if connection === current { connection = nil }
                        }
                        guard active else { break }
                        failures += 1
                        if failures <= 3 || failures % 5 == 0 {
                            onLog("极核输出失败（第 \(failures) 次）：\(error.localizedDescription)")
                        }
                        report("极核连接失败：\(error.localizedDescription)（第 \(failures) 次重试中）")
                        reportPhase(.retrying)
                        // 模式不对（PC 还在 Soft_Motor）会一直失败，退避逐步拉长，别把日志刷爆。
                        let delay: TimeInterval = failures <= 1 ? 1.0 : min(1.5 + Double(failures - 2) * 0.5, 5.0)
                        let deadline = ProcessInfo.processInfo.systemUptime + delay
                        while active && ProcessInfo.processInfo.systemUptime < deadline {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        if active { report("正在重新连接极核仪表…") }
                        continue
                    }

                    current.close()
                    lock.withLock {
                        if connection === current { connection = nil }
                    }
                }
                queue.async { [self] in close() }
                altQueue.async { [self] in closeAlt() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            translator.reset()
            mainSlot.cancel()
            altSlot.cancel()
            let current = lock.withLock { () -> ZeehoConnection? in
                cancelled = true
                let current = connection
                connection = nil
                return current
            }
            current?.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            mainSlot.append(data, keyframe: keyframe)
        }

        func appendAlt(_ data: Data, keyframe: Bool) {
            altSlot.append(data, keyframe: keyframe)
        }

        func altSlotStats() -> ZeehoAltSlotStats {
            altSlot.stats()
        }

        private func encodeFrameBuffer(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastEncoderCreateFailure >= 0.15 else { return nil }
                    encoder = try H264Encoder(width: ZeehoOutput.width, height: ZeehoOutput.height,
                                              fps: targetFPS, bitrate: ZeehoOutput.bitrate(forFPS: targetFPS)) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    encoderCreatedAt = now
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                try encoder.encode(try fittedImage(image), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                   forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if frame?.isKeyframe == true { lastKeyframe = now }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                let failedSoonAfterCreate = (encoder == nil) || (now - encoderCreatedAt < 0.25)
                if failedSoonAfterCreate { lastEncoderCreateFailure = now }
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                logEncodeFailure(error, at: now)
                return nil
            }
        }

        /// 模拟器模式的占位画面：应用市场没打开、也没有 CarPlay 帧时推这一帧。
        /// 只画一次并缓存，之后每帧直接复用同一个像素缓冲。
        private var simulatorIdleFrame: CVPixelBuffer?

        private func simulatorIdleFrameImage() -> CVPixelBuffer? {
            if let cached = simulatorIdleFrame { return cached }
            let width = ZeehoOutput.width, height = ZeehoOutput.height
            let size = CGSize(width: width, height: height)
            var buffer: CVPixelBuffer?
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                      kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess,
                  let buffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let ctx = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            // 位图上下文原点在左下，翻转后按 UIKit 坐标绘制。
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            // 直接画进像素缓冲：不经过 UIGraphicsImageRenderer → UIImage.cgImage 转换，
            // 后台线程上也能稳定拿到非 nil 的占位帧（拿不到就会 3 秒后断开会话）。
            UIGraphicsPushContext(ctx)
            defer { UIGraphicsPopContext() }
            UIColor(white: 0.05, alpha: 1).setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
            let box = CGRect(x: size.width / 2 - 380, y: size.height / 2 - 96, width: 760, height: 192)
            UIColor(white: 1, alpha: 0.05).setFill()
            UIBezierPath(roundedRect: box, cornerRadius: 20).fill()
            let title = "局域网投屏模拟器 · 已连接 PC"
            (title as NSString).draw(at: CGPoint(x: box.minX + 40, y: box.minY + 46),
                withAttributes: [.font: UIFont.systemFont(ofSize: 30, weight: .semibold),
                                 .foregroundColor: UIColor.white])
            let hint = "PC 端 —— ↑↓ 选择 · Enter 确认 · Esc 返回 · M 打开应用市场"
            (hint as NSString).draw(at: CGPoint(x: box.minX + 40, y: box.minY + 104),
                withAttributes: [.font: UIFont.systemFont(ofSize: 20, weight: .regular),
                                 .foregroundColor: UIColor(white: 1, alpha: 0.62)])
            simulatorIdleFrame = buffer
            return buffer
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = ZeehoOutput.width, height = ZeehoOutput.height
            if CVPixelBufferGetWidth(image) == width,
               CVPixelBufferGetHeight(image) == height,
               CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else { throw ConfigurationError("无法分配极核缩放画面（\(status)）") }
            // Cover fill：铺满 1024×600，裁掉超出部分，避免上下/左右黑边。
            let source = CIImage(cvPixelBuffer: image)
            let scale = max(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logEncodeFailure(_ error: Error, at now: Double) {
            if now - lastEncodeLog > 4 {
                lastEncodeLog = now
                onLog("极核编码恢复：\(error.localizedDescription)")
            }
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        private func reportPhase(_ phase: ZeehoStreamPhase) {
            guard phase == .idle || active else { return }
            guard phase != reportedPhase else { return }
            reportedPhase = phase
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard phase == .idle || self.active else { return }
                self.onPhase?(phase)
            }
        }

        func close() {
            translator.reset()
            reportPhase(.idle)
            let current = lock.withLock { () -> ZeehoConnection? in
                let current = connection
                connection = nil
                return current
            }
            current?.close()
            mainSlot.close()
        }

        func closeAlt() {
            altSlot.close()
        }
    }
}
