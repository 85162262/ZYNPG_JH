import Darwin
import Foundation
import Network

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "local.zynpg.jh.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    private var reportedVideoStarted = false
    #if DEBUG
    private static func processCPUTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = NativeReceiver.processCPUTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var altDiagnosticFrames = 0, altDiagnosticBytes = 0
    private var altLastDecodedSnapshot = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = Self.processCPUTime()
        var altSummary = ""
        if zeeho.currentUltraDisplayMode() == .fusionMap {
            let altStats = zeeho.altSlotStats()
            let decodedDelta = max(0, altStats.decodedFrames - altLastDecodedSnapshot)
            altLastDecodedSnapshot = altStats.decodedFrames
            let altShown = activeMedia?.isAltUIShownAck == true ? 1 : 0
            let altWaiting = altStats.waitingForIDR ? 1 : 0
            let altTcp = activeMedia?.hasAltVideo == true ? 1 : 0
            let altNegotiated = activeMedia?.isAltScreenNegotiated == true ? 1 : 0
            altSummary = String(format: "｜副屏111：输入 %.1f FPS / %.0f KiB/s，解码 %d 帧，等待IDR=%d，showUI=%d，tcp=%d，协商=%d",
                Double(altDiagnosticFrames) / elapsed, Double(altDiagnosticBytes) / elapsed / 1024,
                decodedDelta, altWaiting, altShown, altTcp, altNegotiated)
        }
        log(String(format: "推流性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d%@",
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0, altSummary))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        altDiagnosticFrames = 0; altDiagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeDeferred = false
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var altKeyframeWantedSince: DispatchTime?
    private var altKeyframeLastSent: DispatchTime?
    private var altKeyframeDeferred = false
    private var altKeyframeAttempts = 0
    private var altKeyframeReason = ""
    private var altLastFrameArrival: Double?
    private var altLastKeepaliveProbe = -Double.infinity
    private var altLastHealthCheck = -Double.infinity
    private var fusionEnteredAt: Double?
    private var nightMode: Bool?
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    private let zeeho = ZeehoOutput()
    private let fusionController = FusionDashboardController()
    private var audioRouteManager: AudioRouteManager?
    var onZeehoState: ((String) -> Void)?
    var onZeehoPhase: ((ZeehoStreamPhase) -> Void)?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideoStarted: (() -> Void)?
    var onFailure: (() -> Void)?
    var onUltraProbeUpdate: ((CarPlayUltraProbeReport) -> Void)?
    var onUltraDisplayModeToggled: ((ReceiverConfiguration.UltraDisplayMode) -> Void)?
    var onPresentSystemAudioPicker: (() -> Bool)?

    init() {
        zeeho.setFusionOverlayProvider { [fusionController = self.fusionController] mode, now in
            fusionController.renderSnapshot(mode: mode, audioManager: nil, now: now)
        }
    }

    func setUltraDisplayMode(_ mode: ReceiverConfiguration.UltraDisplayMode) {
        if mode != .fusionMap && mode != .fullCluster {
            fusionController.closeMenu()
        }
        if mode == .fusionMap {
            queue.async { [weak self] in
                guard let self else { return }
                if self.fusionEnteredAt == nil {
                    self.fusionEnteredAt = ProcessInfo.processInfo.systemUptime
                }
                self.activeMedia?.ensureAltUIActive()
            }
        } else {
            queue.async { [weak self] in
                self?.fusionEnteredAt = nil
            }
        }
        zeeho.setUltraDisplayMode(mode)
    }

    func setTelemetryProvider(_ provider: (@Sendable () -> (telemetry: ZeehoVehicleTelemetry, connected: Bool, boundName: String?))?) {
        zeeho.setTelemetryProvider(provider)
    }

    func setAudioRouteManager(_ manager: AudioRouteManager?) {
        audioRouteManager = manager
        zeeho.setFusionOverlayProvider { [fusionController = self.fusionController] mode, now in
            fusionController.renderSnapshot(mode: mode, audioManager: manager, now: now)
        }
    }

    func updateKeyMap(_ keyMap: ZeehoKeyMapConfig) {
        zeeho.updateKeyMap(keyMap)
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.startZeehoOutput(configuration)
            // 真机模式才会建立 RTSP 监听并走 MFi / iAP2 配件认证。
            do { self.airPlayIdentity = try AirPlayCredentials() }
            catch { self.fail("AirPlay 身份创建失败：\(error.localizedDescription)"); return }
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }

    /// 局域网投屏模拟器：只启动极核自绘推流。
    /// 不建 RTSP 监听、不加载 MFi 证书、不发起 iAP2 / CarPlay 会话，
    /// 因此「蓝牙绑定、WiFi 热点绑定、配件认证」在这一模式下全部跳过。
    func startSimulator(configuration: ReceiverConfiguration) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.startZeehoOutput(configuration)
            self.log("局域网投屏模拟器：仅启动极核自绘推流（已跳过蓝牙 / WiFi 绑定与 MFi / iAP2 / CarPlay 认证，不建 RTSP 监听）")
        }
    }

    /// 极核自绘输出：真机与模拟器两条路径共用，包含应用市场画面源与把件回调。
    private func startZeehoOutput(_ configuration: ReceiverConfiguration) {
        fusionEnteredAt = configuration.ultraDisplayMode == .fusionMap ? ProcessInfo.processInfo.systemUptime : nil
        guard let target = configuration.zeehoAddress else { return }
        let phone = configuration.zeehoPhoneInfo ?? ZeehoPhoneInfo(package: Bundle.main.bundleIdentifier ?? "ZYNPG_JH",
            versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
            model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            width: configuration.width, height: configuration.height, rotation: 1)
        zeeho.setUltraDisplayMode(configuration.ultraDisplayMode)
        // 应用市场占前台时整屏接管；应用不在前台时返回 nil，推流继续走仪表模式。
        zeeho.setAppScreenProvider {
            let host = AppScreenHost.shared
            return host.isActive ? host.currentFrame() : nil
        }
        zeeho.start(localAddress: configuration.address, targetAddress: target, phone: phone,
            targetFPS: configuration.zeehoFPS,
            keyControlEnabled: configuration.zeehoKeyControlEnabled,
            keyMap: configuration.zeehoKeyMap,
            customLeftDoubleTapAction: configuration.zeehoCustomLeftDoubleTapAction,
            onState: { [weak self] in self?.onZeehoState?($0) },
            onPhase: { [weak self] in self?.onZeehoPhase?($0) },
            onLog: { [weak self] in self?.log($0) },
            requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "极核解码恢复") },
            requestAltKeyframe: { [weak self] in self?.requestAltKeyFrame(reason: "极核副屏解码恢复") },
            onControl: { [weak self] in self?.press($0) })
        log("无本机渲染模式：请求 \(configuration.width)×\(configuration.height) @ \(configuration.maxFPS) FPS \(configuration.videoCodec.displayName)（极核 \(configuration.zeehoFPS) FPS）；音频走 iPhone/蓝牙")
    }

    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            // Same-device CarPlay connects straight to localIP:port delivered over iAP2 0x4301,
            // so omitting Bonjour avoids idle mDNSResponder IPC failures (-65569).
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail("监听器未获得端口"); return }
                    self.log("原生 RTSP 监听器已在端口 \(actualPort) 就绪")
                    DispatchQueue.main.async { onReady?(actualPort) }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log("端口 \(port!) 已被占用，正在申请可用端口")
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else if !self.connections.isEmpty || !self.sessions.isEmpty {
                        self.log("监听器在会话运行期间失效（已保留当前 CarPlay 连接）：\(error.localizedDescription)")
                        candidate.cancel(); self.listener = nil
                    } else { self.fail("监听器失败：\(error.localizedDescription)") }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log("收到控制连接")
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log("端口 \(port!) 已被占用，正在申请可用端口")
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail("无法创建监听器：\(error.localizedDescription)") }
        } catch { fail("无法创建监听器：\(error)") }
    }

    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    func requestStopNavigation(reason: String, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async(execute: completion) }
                return
            }
            if let media = self.activeMedia, media.hasEventChannel {
                _ = media.takeTurnByTurnNavigation()
                if let completion {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: completion)
                }
            } else {
                self.log("跳过自动结束导航（\(reason)）：CarPlay 事件通道已断开")
                if let completion { DispatchQueue.main.async(execute: completion) }
            }
        }
    }

    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }

    func press(_ control: CarPlayControl) {
        // 应用市场的专用键：无论应用是否前台都直接开合，不注入 CarPlay。
        // 把件手势在 `ZeehoKeyTranslator` 的私有队列上派发，而 `activate()` 会往
        // 主 RunLoop 挂刷新 Timer、并更新界面状态，必须切到主线程执行。
        if control == .openAppMarket {
            if Thread.isMainThread {
                toggleAppMarket()
            } else {
                DispatchQueue.main.async { [weak self] in self?.toggleAppMarket() }
            }
            return
        }
        // 应用市场占前台时，把件先交给应用自己：上下移动、SET 确认、BACK 退出。
        // 应用不消费的按键才会落到 CarPlay 注入逻辑。
        if AppScreenHost.shared.isActive, AppScreenHost.shared.handleOnMain(control) {
            return
        }
        let current = zeeho.currentUltraDisplayMode()
        if control == .toggleUltraCluster {
            let next: ReceiverConfiguration.UltraDisplayMode = (current == .fusionMap || current == .fullCluster) ? .overlayBar : .fusionMap
            switchUltraMode(next, reason: "已切换仪表显示模式：\(next.title)")
            return
        }
        var controlToSend = control
        if current == .fusionMap || current == .fullCluster {
            switch fusionController.handle(control, currentMode: current, audioManager: audioRouteManager) {
            case .consumed(.none):
                return
            case .consumed(.sendCarPlay(let forwarded)):
                controlToSend = forwarded
            case .consumed(.switchMode(let next, let reason)):
                switchUltraMode(next, reason: reason)
                return
            case .consumed(.presentSystemAudioPicker):
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let presented = self.onPresentSystemAudioPicker?() ?? false
                    if presented {
                        self.fusionController.showToast("已在手机弹出系统音频切换")
                        self.log("把件触发：已弹出系统音频切换面板")
                    } else {
                        self.fusionController.showToast("手机在后台，亮屏打开 App 可弹窗切换")
                        self.log("把件触发：手机在后台/锁屏，无法弹出系统音频切换器")
                    }
                }
                return
            case .passthrough:
                break
            }
        }
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { self?.log("CarPlay 尚未连接，无法发送「\(controlToSend.title)」"); return }
            let knobUp = CarPlayInfo.knobReport()
            switch controlToSend {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            case .toggleUltraCluster, .openAppMarket: break
            }
        }
    }

    private func toggleAppMarket() {
        let host = AppScreenHost.shared
        if host.isActive {
            host.deactivate()
        } else {
            host.activate()
        }
    }

    private func switchUltraMode(_ next: ReceiverConfiguration.UltraDisplayMode, reason: String) {
        if next != .fusionMap && next != .fullCluster {
            fusionController.closeMenu()
        }
        if next == .fusionMap {
            queue.async { [weak self] in
                guard let self else { return }
                self.fusionEnteredAt = ProcessInfo.processInfo.systemUptime
                self.activeMedia?.ensureAltUIActive()
            }
        } else {
            queue.async { [weak self] in
                self?.fusionEnteredAt = nil
            }
        }
        zeeho.setUltraDisplayMode(next)
        log(reason)
        DispatchQueue.main.async { [weak self] in
            self?.onUltraDisplayModeToggled?(next)
        }
    }

    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }

    /// Thread-safe entry for the Zeeho decoder when it needs a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }

    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 {
            if !keyframeDeferred {
                keyframeDeferred = true
                let remaining = 250_000_000 - (now.uptimeNanoseconds - last.uptimeNanoseconds)
                let run = generation
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [weak self] in
                    guard let self else { return }
                    self.keyframeDeferred = false
                    guard self.generation == run, self.keyframeWantedSince != nil else { return }
                    self.sendKeyFrameRequest()
                }
            }
            return
        }
        sendKeyFrameRequest()
    }

    private func sendKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log("已请求关键帧（\(keyframeReason)）") }
        guard keyframeAttempts < 8 else {
            log("iPhone 未响应关键帧请求（已重试 \(keyframeAttempts) 次），等待自然关键帧")
            keyframeWantedSince = nil; keyframeDeferred = false; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendKeyFrameRequest()
        }
    }

    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        keyframeDeferred = false
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log("关键帧已到达（\(ms) ms，\(keyframeAttempts) 次请求）")
    }

    func requestAltKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestAltKeyFrameOnQueue(reason: reason) }
    }

    private func requestAltKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if altKeyframeWantedSince == nil { altKeyframeWantedSince = now; altKeyframeAttempts = 0; altKeyframeReason = reason }
        if let last = altKeyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 {
            if !altKeyframeDeferred {
                altKeyframeDeferred = true
                let remaining = 250_000_000 - (now.uptimeNanoseconds - last.uptimeNanoseconds)
                let run = generation
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [weak self] in
                    guard let self else { return }
                    self.altKeyframeDeferred = false
                    guard self.generation == run, self.altKeyframeWantedSince != nil else { return }
                    self.sendAltKeyFrameRequest()
                }
            }
            return
        }
        sendAltKeyFrameRequest()
    }

    private func sendAltKeyFrameRequest() {
        guard altKeyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        if !media.hasAltVideo {
            if media.isAltScreenNegotiated {
                log("副屏 111 通道未连接，改为发送 showUI 唤起副屏流")
                media.showAltUI(force: true)
            } else {
                log("本次 CarPlay 会话未协商副屏 111（请确认设置中已开启苹果副屏地图）")
            }
            altKeyframeWantedSince = nil
            altKeyframeDeferred = false
            return
        }
        altKeyframeAttempts += 1
        altKeyframeLastSent = .now()
        guard media.requestAltKeyFrame() else { return }
        if altKeyframeAttempts == 1 { log("已请求副屏关键帧（\(altKeyframeReason)）") }
        if altKeyframeAttempts == 3 { media.reacquireAltUI() }
        guard altKeyframeAttempts < 8 else {
            log("iPhone 未响应副屏关键帧请求（已重试 \(altKeyframeAttempts) 次），等待自然关键帧")
            altKeyframeWantedSince = nil; altKeyframeDeferred = false; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.altKeyframeWantedSince != nil else { return }
            self.sendAltKeyFrameRequest()
        }
    }

    private func altKeyframeArrived() {
        guard let since = altKeyframeWantedSince else { return }
        altKeyframeWantedSince = nil
        altKeyframeDeferred = false
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log("副屏关键帧已到达（\(ms) ms，\(altKeyframeAttempts) 次请求）")
    }

    private func checkAltStreamHealth(now: Double) {
        guard now - altLastHealthCheck >= 2.0 else { return }
        altLastHealthCheck = now
        guard zeeho.currentUltraDisplayMode() == .fusionMap,
              let media = activeMedia, media.isAltScreenNegotiated, media.hasEventChannel else { return }
        if !media.hasAltVideo {
            if now - altLastKeepaliveProbe >= 6.0 {
                altLastKeepaliveProbe = now
                media.showAltUI(force: true)
            }
            return
        }
        let altStats = zeeho.altSlotStats()
        let referenceTime = altLastFrameArrival ?? fusionEnteredAt
        let quietSeconds = referenceTime.map { max(0, now - $0) } ?? 0
        if !altStats.hasImage || altStats.waitingForIDR || altStats.skipping {
            if now - altLastKeepaliveProbe >= 3.0 {
                altLastKeepaliveProbe = now
                if !media.isAltUIShownAck {
                    media.showAltUI(force: true)
                } else {
                    requestAltKeyFrameOnQueue(reason: "副屏等待画面恢复")
                }
            }
        } else if quietSeconds >= 6.0 && now - altLastKeepaliveProbe >= 12.0 {
            altLastKeepaliveProbe = now
            requestAltKeyFrameOnQueue(reason: "副屏静音刷新")
        }
    }

    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }

    private func stopOnQueue() {
        generation = UUID(); listener?.cancel(); listener = nil
        reportedVideoStarted = false
        zeeho.stop()
        DispatchQueue.main.async { [weak self] in self?.onZeehoPhase?(.idle) }
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = Self.processCPUTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        altDiagnosticFrames = 0; altDiagnosticBytes = 0; altLastDecodedSnapshot = 0
        diagnosticGap = 0; diagnosticWork = 0
        #endif
        keyframeWantedSince = nil; keyframeLastSent = nil; keyframeDeferred = false; keyframeAttempts = 0
        altKeyframeWantedSince = nil; altKeyframeLastSent = nil; altKeyframeDeferred = false; altKeyframeAttempts = 0
        altLastFrameArrival = nil; altLastKeepaliveProbe = -Double.infinity; altLastHealthCheck = -Double.infinity
        fusionEnteredAt = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }

    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        var lastModesSummary: String?
        var preferredAltURL: String?
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }

    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        let path = request.target.components(separatedBy: "?")[0]
                        if !(request.method == "POST" && path == "/command") {
                            self.log("\(request.method) \(request.target.prefix(100)) [\(request.body.count) 字节]")
                        }
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log("控制通道写入失败：\(error.localizedDescription)"); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log("Pair-Verify 已通过，已启用加密控制")
                        }
                    }
                }
                if complete || error != nil { connection.cancel(); self.connections.removeValue(forKey: id) }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log("控制连接被拒绝：\(error)"); connection.cancel(); self.connections.removeValue(forKey: id)
            }
        }
    }

    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed("在配件会话通过验证前收到 SETUP")
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                hevc: configuration.videoCodec == .h265,
                                                altScreenEnabled: configuration.altScreenEnabled)
                media.onLog = { [weak self] in self?.log($0) }
                media.onUltraProbeUpdate = { [weak self] report in
                    DispatchQueue.main.async { self?.onUltraProbeUpdate?(report) }
                }
                media.onRequestUI = { [weak self] in
                    self?.switchUltraMode(.fusionMap, reason: "收到 CarPlay「极核仪表」入口请求 → 切换至融合地图仪表")
                }
                media.onAltVideo = { [weak self] data, codec in
                    guard let self else { return }
                    #if DEBUG
                    self.altDiagnosticFrames += 1
                    self.altDiagnosticBytes += data.count
                    #endif
                    self.altLastFrameArrival = ProcessInfo.processInfo.systemUptime
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe { self.altKeyframeArrived() }
                    if configuration.zeehoAddress != nil {
                        self.zeeho.appendAlt(data, codec: codec, keyframe: keyframe)
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                if let url = state.preferredAltURL { media.setAltScreenURL(url) }
                media.onVideo = { [weak self] data, codec in
                    guard let self else { return }
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    #if DEBUG
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    self.checkAltStreamHealth(now: diagnosticArrival)
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe { self.keyframeArrived() }
                    if !self.reportedVideoStarted {
                        self.reportedVideoStarted = true
                        DispatchQueue.main.async { [weak self] in self?.onVideoStarted?() }
                    }
                    if configuration.zeehoAddress != nil {
                        self.zeeho.append(data, codec: codec, keyframe: keyframe)
                    }
                }
                state.media = media
            }
            return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed("在 SETUP 前收到 RECORD") }
            log("已接受 CarPlay RECORD，正在直接转发至极核仪表")
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed("pair-setup 不可用") }
            let fields = try TLV8.decode(request.body)
            log("Pair-Setup 状态 \(fields[6]?.first ?? 0)，方法 \(fields[0]?.first.map(String.init) ?? "缺失")")
            let body = try setup.handle(request.body)
            if setup.complete { log("Pair-Setup 已完成，已保存通过验证的控制端") }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed("pair-verify 不可用") }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            var selectedAltURL: String?
            if !request.body.isEmpty,
               let reqDict = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any],
               let altURLs = reqDict["altScreenURLs"] as? [String], !altURLs.isEmpty {
                log("\(request.method) /info 副屏可用 URL：\(altURLs.joined(separator: ", "))")
                selectedAltURL = altURLs.first(where: { $0.contains("instrumentcluster/map") })
                    ?? altURLs.first(where: { $0.contains("map") })
                    ?? altURLs.first
                state.preferredAltURL = selectedAltURL
                if let selectedAltURL { state.media?.setAltScreenURL(selectedAltURL) }
            } else if let reqSummary = Self.summarizePlistDict(request.body) {
                log("\(request.method) /info 请求参数：\(reqSummary)")
            }
            let info = CarPlayInfo.build(configuration, altScreenInitialURL: selectedAltURL)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log("已生成 MFiSAP 响应，正在等待 iPhone 接受")
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed("验证完成前收到 command") }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? "未知"
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    let resourceSummary = (params["resources"] as? [[String: Any]] ?? []).map { resource in
                        ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }.joined(separator: ", ")
                    }.joined(separator: "; ")
                    let appStateSummary = (params["appStates"] as? [[String: Any]] ?? []).map { appState in
                        ["appStateID", "state", "speechMode", "entity"].compactMap { key -> String? in
                            guard let value = appState[key] as? NSNumber else { return nil }
                            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                                return "\(key)=\(value.boolValue)"
                            }
                            return "\(key)=\(value.intValue)"
                        }.joined(separator: ", ")
                    }.joined(separator: "; ")
                    let summary = [resourceSummary, appStateSummary]
                        .filter { !$0.isEmpty }
                        .joined(separator: " | ")
                    if summary == state.lastModesSummary {
                        return RTSPResponse()
                    }
                    state.lastModesSummary = summary
                    log("CarPlay 命令：modesChanged（\(summary)）")
                    return RTSPResponse()
                }
                state.media?.recordObservedCommand(type)
                if type == "requestUI" {
                    switchUltraMode(.fusionMap, reason: "收到 CarPlay「极核仪表」入口请求 → 切换至融合地图仪表")
                    return RTSPResponse()
                }
                if type == "suggestUI" {
                    state.media?.handleSuggestUI(command["params"] ?? command)
                    return RTSPResponse()
                }
                let paramsDetail = Self.summarizeCommandParams(command["params"])
                if let paramsDetail {
                    log("CarPlay 命令：\(type)；参数：\(paramsDetail)")
                } else {
                    log("CarPlay 命令：\(type)；字段：\(command.keys.sorted().joined(separator: ", "))")
                }
            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            if let teardownSummary = Self.summarizePlistDict(request.body) {
                log("TEARDOWN 内容：\(teardownSummary)")
            }
            if try state.media?.teardown(request.body) == true { state.media = nil }
            return RTSPResponse()
        default:
            state.media?.recordObservedCommand("\(request.method) \(request.target.prefix(40))")
            if let plistKeys = Self.summarizePlistKeys(request.body) {
                log("尚未实现：\(request.method) \(request.target.prefix(80))（plist 键：\(plistKeys)）；未占用会话")
            } else {
                log("尚未实现：\(request.method) \(request.target.prefix(80))；未占用会话")
            }
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }

    private static func summarizePlistDict(_ data: Data) -> String? {
        guard !data.isEmpty,
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              !dict.isEmpty else { return nil }
        let pairs = dict.keys.sorted().map { key -> String in
            let value = dict[key]
            if let sub = value as? [String: Any] {
                return "\(key)={\(sub.keys.sorted().joined(separator: ","))}"
            }
            if let arr = value as? [String], !arr.isEmpty {
                return "\(key)=[\(arr.joined(separator: ", ").prefix(160))]"
            }
            if let arr = value as? [Any] {
                return "\(key)=[\(arr.count)项]"
            }
            if let raw = value as? Data {
                return "\(key)=<\(raw.count)B>"
            }
            return "\(key)=\(String(describing: value ?? ""))"
        }.joined(separator: ", ")
        return String(pairs.prefix(240))
    }

    private static func summarizePlistKeys(_ data: Data) -> String? {
        guard !data.isEmpty,
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let keys = dict.keys.sorted()
        return keys.isEmpty ? nil : keys.joined(separator: ", ")
    }

    private static func summarizeCommandParams(_ params: Any?) -> String? {
        guard let dict = params as? [String: Any], !dict.isEmpty else { return nil }
        let pairs = dict.keys.sorted().map { key -> String in
            let value = dict[key]
            if let sub = value as? [String: Any] {
                return "\(key)={\(sub.keys.sorted().joined(separator: ","))}"
            }
            if let arr = value as? [String], !arr.isEmpty {
                return "\(key)=[\(arr.joined(separator: ", ").prefix(160))]"
            }
            if let arr = value as? [Any] {
                return "\(key)=[\(arr.count)项]"
            }
            if let data = value as? Data {
                return "\(key)=<\(data.count)B>"
            }
            return "\(key)=\(String(describing: value ?? ""))"
        }.joined(separator: ", ")
        return String(pairs.prefix(200))
    }

    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
