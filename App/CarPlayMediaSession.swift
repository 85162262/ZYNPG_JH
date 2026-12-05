// SPDX-License-Identifier: GPL-3.0-or-later
// Native event/video session adapted from PlayPort's AirPlaySession and media engine.
import Foundation
import CryptoKit

struct CarPlayUltraProbeReport: Equatable, Sendable {
    var altScreenEnabled: Bool
    var proposedFeatures: [String] = []
    var enabledFeatures: [String] = []
    var altScreenRequested: Bool = false
    var altScreenFrames: Int = 0
    var altScreenLiveFrames: Int = 0
    var extraStreamTypes: [Int] = []
    var observedCommands: [String] = []

    var summaryText: String {
        guard altScreenEnabled else { return "已关闭副屏" }
        if altScreenRequested {
            if altScreenLiveFrames > 0 { return "副屏地图已连接（\(altScreenLiveFrames) 帧）" }
            return altScreenFrames > 0 ? "副屏等待地图画面（\(altScreenFrames) 帧）" : "已协商副屏 111"
        }
        if proposedFeatures.isEmpty && enabledFeatures.isEmpty {
            return "等待连接 CarPlay"
        }
        return "iPhone 未启用副屏"
    }
}

final class CarPlayMediaSession {
    private let queue: DispatchQueue
    private let secret: SymmetricKey
    private let peerAddress: String
    private var eventListener: MediaTCPListener?
    private var videoListener: MediaTCPListener?
    private var altVideoListener: MediaTCPListener?
    private var extraListeners: [Int: MediaTCPListener] = [:]
    private var event: MediaTCPConnection?
    private var video: MediaTCPConnection?
    private var altVideo: MediaTCPConnection?
    private var extraConnections: [Int: MediaTCPConnection] = [:]
    private var timing: MediaTiming?
    private let hevc: Bool
    private let altScreenEnabled: Bool
    private var eventCipher: ControlCipher?
    private var eventParser = RTSPParser(allowResponses: true)
    private var screen: ScreenStream?
    private var altScreen: ScreenStream?
    private var cseq = 0
    private var pendingCommands: [(cseq: Int, label: String)] = []
    private var videoPackets = 0
    private var probeReport: CarPlayUltraProbeReport
    private var altScreenURL: String = CarPlayInfo.defaultClusterURL
    private var altUIShownURL: String?
    private var altUIShownAck = false
    private var altSuggestUIWasCleared = false
    private var pendingShowUI = false
    var onLog: ((String) -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onAltVideo: ((Data, VideoCodec) -> Void)?
    var onRequestUI: (() -> Void)?
    var onUltraProbeUpdate: ((CarPlayUltraProbeReport) -> Void)?

    var hasAltVideo: Bool { altVideo != nil }
    var isAltUIShownAck: Bool { altUIShownAck }

    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String, hevc: Bool, altScreenEnabled: Bool = true) {
        self.queue = queue
        self.secret = secret
        self.peerAddress = peerAddress
        self.hevc = hevc
        self.altScreenEnabled = altScreenEnabled
        self.probeReport = CarPlayUltraProbeReport(altScreenEnabled: altScreenEnabled)
    }

    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ProtocolError.malformed("SETUP 属性列表")
        }
        onLog?("SETUP 字段：\(values.keys.sorted().joined(separator: ", "))")
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw ProtocolError.malformed("媒体流类型") }
                let streamType = type.intValue
                onLog?("已请求媒体流 \(streamType)")
                if streamType == 110 {
                    guard let connectionID = stream["streamConnectionID"] as? NSNumber else {
                        throw ProtocolError.malformed("媒体流 110 缺少 streamConnectionID")
                    }
                    guard eventListener != nil else { throw ProtocolError.malformed("初始 SETUP 前请求了屏幕流") }
                    video?.stop(); video = nil; videoListener?.stop()
                    screen = ScreenStream(secret: secret, connectionID: connectionID.uint64Value)
                    videoPackets = 0
                    let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); videoListener = listener
                    listener.onConnection = { [weak self] connection in
                        guard let self, self.video == nil else { connection.stop(); return }
                        self.video = connection; self.onLog?("视频 TCP 通道已连接")
                        connection.onBytes = { [weak self] bytes in
                            guard let self, let screen = self.screen else { return }
                            do {
                                for unit in try screen.append(bytes) {
                                    self.videoPackets += 1
                                    if self.videoPackets <= 2 {
                                        self.onLog?("已解码 \(screen.codec.displayName) 访问单元 \(self.videoPackets)（\(unit.count) 字节）")
                                    }
                                    self.onVideo?(unit, screen.codec)
                                }
                            } catch { self.onLog?("视频数据被拒绝：\(error)"); throw error }
                        }
                        connection.onClose = { [weak self] in self?.video = nil; self?.onLog?("视频通道已关闭") }
                        connection.start()
                    }
                    replies.append(["type": 110, "dataPort": listener.port])
                    onLog?("视频监听器已在端口 \(listener.port) 就绪")
                } else if streamType == 111 && altScreenEnabled {
                    guard eventListener != nil else { throw ProtocolError.malformed("初始 SETUP 前请求了副屏流") }
                    let listener = try setupAltScreen(stream: stream)
                    var reply = stream
                    reply["type"] = 111
                    reply["streamID"] = 111
                    reply["dataPort"] = listener.port
                    replies.append(reply)
                } else if altScreenEnabled {
                    let fieldsSummary = stream.keys.sorted().map { key in
                        "\(key)=\(String(describing: stream[key] ?? ""))"
                    }.joined(separator: ", ")
                    onLog?("CarPlay Ultra 探测：收到扩展流 type=\(streamType)，字段：\(fieldsSummary.prefix(240))")
                    if !probeReport.extraStreamTypes.contains(streamType) {
                        probeReport.extraStreamTypes.append(streamType)
                    }
                    if let listener = try setupExtraProbeStream(type: streamType) {
                        replies.append(["type": streamType, "dataPort": listener.port])
                    } else {
                        replies.append(["type": streamType])
                    }
                    emitProbeReport()
                } else {
                    throw ProtocolError.malformed("不支持的媒体流类型 \(type)")
                }
            }
            if !replies.contains(where: { ($0["type"] as? Int) == 110 }) {
                onLog?("警告：iPhone 本次没有请求主屏流 110，极核仪表拿不到画面。"
                    + "常见原因是会话声明了 altScreen（副屏），请关闭副屏开关后重连。")
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw ProtocolError.malformed("重复的初始 SETUP") }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw ProtocolError.malformed("时钟同步端口") }
            timing = try MediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort))
            let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); eventListener = listener
            listener.onConnection = { [weak self] connection in self?.acceptEvent(connection) }
            let proposed = values["features"] as? [String] ?? []
            if !proposed.isEmpty {
                onLog?("iPhone 提议的会话功能：\(proposed.joined(separator: ", "))")
            }
            let ultraKeys = values.keys.filter {
                $0.localizedCaseInsensitiveContains("vehicle")
                    || $0.localizedCaseInsensitiveContains("theme")
                    || $0.localizedCaseInsensitiveContains("cluster")
                    || $0.localizedCaseInsensitiveContains("alt")
            }.sorted()
            if !ultraKeys.isEmpty {
                onLog?("CarPlay Ultra 探测：初始 SETUP 含扩展键：\(ultraKeys.joined(separator: ", "))")
            }
            var features = hevc ? ["hevc", "viewAreas"] : ["viewAreas"]
            if altScreenEnabled && proposed.contains("altScreen") && !features.contains("altScreen") {
                features.append("altScreen")
                onLog?("已启用苹果原生副屏地图流（altScreen / type=111）")
            }
            probeReport.proposedFeatures = proposed
            probeReport.enabledFeatures = features
            emitProbeReport()
            response = ["eventPort": listener.port, "timingPort": timing!.port, "enabledFeatures": features]
            onLog?("事件/时钟同步监听器已就绪：\(listener.port)/\(timing!.port)")
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }

    private func setupAltScreen(stream: [String: Any]) throws -> MediaTCPListener {
        altVideo?.stop(); altVideo = nil
        altVideoListener?.stop(); altVideoListener = nil
        let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress)
        altVideoListener = listener
        probeReport.altScreenRequested = true
        if let connectionID = stream["streamConnectionID"] as? NSNumber {
            altScreen = ScreenStream(secret: secret, connectionID: connectionID.uint64Value)
        } else {
            altScreen = nil
        }
        onLog?("CarPlay Ultra 探测：iPhone 请求副屏/仪表流 type=111，监听端口 \(listener.port)")
        emitProbeReport()

        listener.onConnection = { [weak self] connection in
            guard let self, self.altVideo == nil else { connection.stop(); return }
            self.altVideo = connection
            self.altUIShownAck = false
            self.altUIShownURL = nil
            self.altSuggestUIWasCleared = false
            self.onLog?("CarPlay Ultra 探测：副屏 111 TCP 通道已连接")
            self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.altVideo != nil else { return }
                self.showAltUI(force: true)
            }
            connection.onBytes = { [weak self] bytes in
                guard let self else { return }
                if let altScreen = self.altScreen {
                    do {
                        for unit in try altScreen.append(bytes) {
                            self.probeReport.altScreenFrames += 1
                            if unit.count >= 1024 {
                                self.probeReport.altScreenLiveFrames += 1
                                if self.probeReport.altScreenLiveFrames == 1 {
                                    self.onLog?("副屏地图 111 已收到实时地图画面（帧 #\(self.probeReport.altScreenFrames)，\(unit.count) 字节）")
                                    self.emitProbeReport()
                                } else if self.probeReport.altScreenLiveFrames % 120 == 0 {
                                    self.emitProbeReport()
                                }
                            }
                            self.onAltVideo?(unit, altScreen.codec)
                            if self.probeReport.altScreenFrames <= 3 {
                                self.onLog?("副屏地图 111 收到 \(altScreen.codec.displayName) 帧 #\(self.probeReport.altScreenFrames)（\(unit.count) 字节）")
                                self.emitProbeReport()
                            } else if self.probeReport.altScreenFrames % 120 == 0 {
                                self.emitProbeReport()
                            }
                        }
                    } catch {
                        self.onLog?("CarPlay Ultra 探测：副屏 111 解帧异常：\(error)")
                        throw error
                    }
                } else {
                    self.probeReport.altScreenFrames += 1
                    if self.probeReport.altScreenFrames <= 3 {
                        self.onLog?("CarPlay Ultra 探测：副屏 111 收到原始数据包（\(bytes.count) 字节）")
                        self.emitProbeReport()
                    }
                }
            }
            connection.onClose = { [weak self] in
                self?.altVideo = nil
                self?.altUIShownAck = false
                self?.altUIShownURL = nil
                self?.altSuggestUIWasCleared = false
                self?.pendingShowUI = false
                self?.onLog?("CarPlay Ultra 探测：副屏 111 通道已关闭")
            }
            connection.start()
        }
        return listener
    }

    private func setupExtraProbeStream(type: Int) throws -> MediaTCPListener? {
        extraConnections[type]?.stop()
        extraConnections.removeValue(forKey: type)
        extraListeners[type]?.stop()
        extraListeners.removeValue(forKey: type)

        let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress)
        extraListeners[type] = listener
        var packetCount = 0
        listener.onConnection = { [weak self] connection in
            guard let self else { connection.stop(); return }
            self.extraConnections[type] = connection
            self.onLog?("CarPlay Ultra 探测：扩展流 \(type) TCP 已连接")
            connection.onBytes = { [weak self] bytes in
                guard let self else { return }
                packetCount += 1
                if packetCount <= 3 {
                    self.onLog?("CarPlay Ultra 探测：扩展流 \(type) 收到数据 #\(packetCount)（\(bytes.count) 字节）")
                }
            }
            connection.onClose = { [weak self] in
                self?.extraConnections.removeValue(forKey: type)
            }
            connection.start()
        }
        return listener
    }

    func recordObservedCommand(_ name: String) {
        guard !name.isEmpty else { return }
        if !probeReport.observedCommands.contains(name) {
            probeReport.observedCommands.append(name)
            if probeReport.observedCommands.count > 12 {
                probeReport.observedCommands.removeFirst(probeReport.observedCommands.count - 12)
            }
            emitProbeReport()
        }
    }

    private func emitProbeReport() {
        onUltraProbeUpdate?(probeReport)
    }

    private func acceptEvent(_ connection: MediaTCPConnection) {
        guard event == nil else { connection.stop(); return }
        event = connection
        eventCipher = ControlCipher(readKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        onLog?("加密事件通道已连接")
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") {
                    let cseqNum = request.headers["cseq"].flatMap(Int.init)
                    let label: String?
                    if let cseqNum, let index = self.pendingCommands.firstIndex(where: { $0.cseq == cseqNum }) {
                        label = self.pendingCommands.remove(at: index).label
                    } else if cseqNum == nil, !self.pendingCommands.isEmpty {
                        // Some iOS versions omit CSeq on POST /command responses; match in FIFO order.
                        label = self.pendingCommands.removeFirst().label
                    } else {
                        label = nil
                    }
                    if request.target == "200" {
                        if let label, label.hasPrefix("showUI:") {
                            let url = String(label.dropFirst("showUI:".count))
                            self.altUIShownAck = true
                            self.onLog?("副屏 111 showUI 已生效（\(url)）")
                            _ = self.sendAltUpdateViewArea(index: 0)
                            if self.altVideo != nil {
                                _ = self.requestAltKeyFrame()
                            }
                        } else if label == "changeModes:takeTurnByTurn" {
                            self.onLog?("iPhone 已确认导航接管（changeModes TurnByTurn 200 OK）")
                        }
                    } else {
                        let cseqDesc = request.headers["cseq"] ?? "?"
                        if let label {
                            self.onLog?("iPhone 拒绝了事件命令（\(label)，状态 \(request.target)，CSeq \(cseqDesc)）")
                        } else {
                            self.onLog?("iPhone 拒绝了事件命令（状态 \(request.target)，CSeq \(cseqDesc)）")
                        }
                    }
                    continue
                }
                if !request.body.isEmpty,
                   let plist = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                    let type = plist["type"] as? String ?? request.target
                    if type == "requestUI" {
                        self.recordObservedCommand(type)
                        self.onRequestUI?()
                    } else if type == "suggestUI" {
                        self.recordObservedCommand(type)
                        self.handleSuggestUI(plist["params"] ?? plist)
                    } else if type != "modesChanged" {
                        let keys = plist.keys.sorted().joined(separator: ", ")
                        self.onLog?("事件通道命令：\(request.method) \(request.target) → \(type)（字段：\(keys)）")
                        self.recordObservedCommand(type)
                    }
                } else if request.target != "/feedback" {
                    self.onLog?("事件通道请求：\(request.method) \(request.target)（\(request.body.count) 字节）")
                    self.recordObservedCommand("\(request.method) \(request.target)")
                }
                try connection.send(cipher.encrypt(RTSPResponse().encoded(for: request)))
            }
        }
        connection.onClose = { [weak self] in
            self?.event = nil
            self?.eventCipher = nil
            self?.pendingCommands.removeAll()
            self?.onLog?("事件通道已关闭")
        }
        connection.start()
        flushNightMode()
        flushPendingAltUI()
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.isAltScreenNegotiated, self.hasEventChannel,
                  self.altVideo == nil, !self.altUIShownAck else { return }
            self.showAltUI(force: true)
        }
    }

    var hasEventChannel: Bool { event != nil && eventCipher != nil }
    var isAltScreenNegotiated: Bool { altScreenEnabled && probeReport.enabledFeatures.contains("altScreen") }

    /// Momentary HID key: the press report followed by the all-released report.
    func pressHID(_ uuid: String, _ report: Data, release: Data) {
        guard sendHID(uuid, report, label: "按键") else { onLog?("按键未发送：事件通道尚未连接"); return }
        _ = sendHID(uuid, release, label: "按键")
    }

    func requestSiri() {
        guard sendCommand(["type": "requestSiri", "params": ["siriAction": 2]], label: "Siri") else {
            onLog?("Siri 未发送：事件通道尚未连接"); return
        }
        _ = sendCommand(["type": "requestSiri", "params": ["siriAction": 3]], label: "Siri")
    }

    /// Latest wanted day/night state; kept until the event channel can carry it.
    private var pendingNightMode: Bool?
    func setNightMode(_ night: Bool) {
        pendingNightMode = night
        flushNightMode()
    }

    private func flushNightMode() {
        guard let night = pendingNightMode, hasEventChannel else { return }
        if sendCommand(["type": "setNightMode", "params": ["nightMode": night]], label: "夜间模式") {
            pendingNightMode = nil
            onLog?("已通知 iPhone 切换为\(night ? "夜间" : "白天")外观")
        }
    }

    private func sendHID(_ uuid: String, _ report: Data, label: String) -> Bool {
        sendCommand(["type": "hidSendReport", "uuid": uuid, "hidReport": report], label: label)
    }

    /// Asks the iPhone to encode an IDR/IRAP picture now. CarPlay only sends one keyframe at stream
    /// start, so every decoder recovery depends on this command.
    func requestKeyFrame() -> Bool { sendCommand(["type": "forceKeyFrame"], label: "关键帧请求") }

    /// Requests a keyframe for the secondary instrument cluster stream (type 111).
    func requestAltKeyFrame() -> Bool {
        sendCommand(
            ["type": "forceKeyFrame", "params": ["uuid": CarPlayInfo.clusterDisplayID]],
            label: "副屏关键帧请求"
        )
    }

    func setAltScreenURL(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        altScreenURL = trimmed
        if isAltScreenNegotiated && hasEventChannel && (altUIShownURL != trimmed || altVideo == nil) {
            showAltUI(force: true)
        }
    }

    func handleSuggestUI(_ payload: Any?) {
        let dict = payload as? [String: Any]
        let urls = (dict?["urls"] as? [String]) ?? []
        guard !urls.isEmpty else {
            altSuggestUIWasCleared = true
            onLog?("收到 CarPlay 副屏建议 URL（suggestUI）：[]（暂不主动销毁流 111）")
            return
        }
        onLog?("收到 CarPlay 副屏建议 URL（suggestUI）：\(urls.joined(separator: ", "))")
        let chosen = urls.first(where: { $0.contains("instrumentcluster/map") })
            ?? urls.first(where: { $0.contains("instrumentcluster") })
            ?? urls[0]
        let wasCleared = altSuggestUIWasCleared
        altSuggestUIWasCleared = false
        altScreenURL = chosen
        if isAltScreenNegotiated && hasEventChannel && (wasCleared || altVideo == nil || altUIShownURL != chosen || !altUIShownAck) {
            showAltUI(force: true)
        }
    }

    func showAltUI(force: Bool = false) {
        guard altScreenEnabled else { return }
        guard hasEventChannel else {
            pendingShowUI = true
            return
        }
        guard force || !altUIShownAck || altUIShownURL != altScreenURL else { return }
        let targetURL = altScreenURL
        pendingShowUI = false
        altUIShownURL = targetURL
        altUIShownAck = false
        if sendCommand(
            ["type": "showUI", "params": ["uuid": CarPlayInfo.clusterDisplayID, "url": targetURL]],
            label: "showUI:\(targetURL)"
        ) {
            onLog?("已发送副屏 111 showUI（\(targetURL)）")
        } else {
            pendingShowUI = true
        }
    }

    func stopAltUI() {
        _ = sendCommand(
            ["type": "stopUI", "params": ["uuid": CarPlayInfo.clusterDisplayID]],
            label: "stopUI"
        )
        altUIShownAck = false
        altUIShownURL = nil
    }

    @discardableResult
    func takeTurnByTurnNavigation() -> Bool {
        let command: [String: Any] = [
            "type": "changeModes",
            "params": [
                "appStates": [
                    ["appStateID": 3, "state": true]
                ]
            ]
        ]
        if sendCommand(command, label: "changeModes:takeTurnByTurn") {
            onLog?("已发送 CarPlay 导航接管指令（changeModes TurnByTurn），通知导航 App 结束行程")
            return true
        }
        return false
    }

    @discardableResult
    func sendAltUpdateViewArea(index: Int = 0) -> Bool {
        sendCommand(
            ["type": "updateViewArea", "params": [
                "uuid": CarPlayInfo.clusterDisplayID,
                "viewAreaIndex": index,
                "animationDurationMillis": 0
            ]],
            label: "updateViewArea"
        )
    }

    func ensureAltUIActive() {
        guard isAltScreenNegotiated else { return }
        if altVideo == nil || !altUIShownAck || probeReport.altScreenLiveFrames == 0 {
            showAltUI(force: true)
        } else {
            _ = requestAltKeyFrame()
        }
    }

    func reacquireAltUI() {
        guard isAltScreenNegotiated, hasEventChannel else { return }
        if altVideo != nil {
            onLog?("副屏 111 正在执行 stopUI → showUI 重建地图画面")
            stopAltUI()
            queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.isAltScreenNegotiated, self.hasEventChannel else { return }
                self.showAltUI(force: true)
            }
        } else {
            onLog?("副屏 111 通道尚未建立，正在通过 showUI 唤起副屏流")
            showAltUI(force: true)
        }
    }

    private func flushPendingAltUI() {
        guard pendingShowUI || (altVideo != nil && !altUIShownAck) else { return }
        showAltUI(force: true)
    }

    /// Car-initiated command on the encrypted event channel (same framing as HID reports).
    private func sendCommand(_ command: [String: Any], label: String) -> Bool {
        guard let event, let eventCipher else { return false }
        do {
            let body = try PropertyListSerialization.data(fromPropertyList: command, format: .binary, options: 0)
            cseq += 1
            let seq = cseq
            pendingCommands.append((cseq: seq, label: label))
            if pendingCommands.count > 64 {
                pendingCommands.removeFirst(pendingCommands.count - 64)
            }
            let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\nCSeq: \(seq)\r\n\r\n"
            try event.send(eventCipher.encrypt(Data(header.utf8) + body))
            return true
        } catch {
            pendingCommands.removeAll { $0.cseq == cseq }
            onLog?("\(label)写入失败：\(error)")
            event.stop()
            return false
        }
    }

    func stop() {
        eventListener?.stop(); videoListener?.stop(); altVideoListener?.stop()
        extraListeners.values.forEach { $0.stop() }; extraListeners.removeAll()
        event?.stop(); video?.stop(); altVideo?.stop()
        extraConnections.values.forEach { $0.stop() }; extraConnections.removeAll()
        timing?.stop()
        eventListener = nil; videoListener = nil; altVideoListener = nil
        event = nil; video = nil; altVideo = nil
        timing = nil; screen = nil; altScreen = nil; eventCipher = nil
        pendingCommands.removeAll()
        altUIShownAck = false; altUIShownURL = nil; altSuggestUIWasCleared = false; pendingShowUI = false
    }

    func feedback() throws -> Data? { nil }

    /// A stream-specific teardown must not terminate the other live streams.
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty, let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else { stop(); return true }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            switch type.intValue {
            case 110:
                video?.stop(); video = nil; videoListener?.stop(); videoListener = nil; screen = nil
            case 111:
                altVideo?.stop(); altVideo = nil; altVideoListener?.stop(); altVideoListener = nil; altScreen = nil
                altUIShownAck = false; altUIShownURL = nil; altSuggestUIWasCleared = false; pendingShowUI = false
                onLog?("CarPlay Ultra 探测：副屏 111 已按 TEARDOWN 关闭")
            default:
                extraConnections.removeValue(forKey: type.intValue)?.stop()
                extraListeners.removeValue(forKey: type.intValue)?.stop()
            }
        }
        return false
    }

    deinit { stop() }
}
