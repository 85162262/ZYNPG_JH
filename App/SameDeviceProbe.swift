import Foundation

/// Background-queue session for the direct accessory transport so CoreAccessories XPC never blocks the main thread.
final class SameDeviceProbe: @unchecked Sendable {
    enum Step: Int, Equatable, Sendable {
        case idle = 0
        case linking = 1
        case authenticated = 2
        case identified = 3
        case requestingCarPlay = 4
        case controlConnected = 5
    }

    private let queue = DispatchQueue(label: "local.zynpg.jh.samedevice", qos: .userInitiated)
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var expectsLocalControl = true
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    var onStep: ((Step) -> Void)?

    deinit { transport.stop() }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        queue.async { [weak self] in
            self?.startOnQueue(configuration: configuration, identity: identity, expectsLocalControl: expectsLocalControl)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    func didConnectControl() {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.controlConnected = true
            self.stage("CarPlay 控制连接已建立，正在协商会话", step: .controlConnected)
        }
    }

    private func startOnQueue(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool) {
        stopOnQueue()
        active = true
        self.identity = identity
        self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in
            self?.queue.async {
                self?.receive(data)
            }
        }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage("已创建本机配件端点（传输类型 2），正在建立 iAP2", step: .linking)
            try transport.send(IAP2Packet.presence)
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish("本机传输写入失败：\(error.localizedDescription)") }
            }
            queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                self.finish("会话启动超时（链路=\(self.linked)，认证=\(self.authenticated)，识别=\(self.identified)）")
            }
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlConnected else { return }
                self.finish("未收到 CarPlay 控制连接，请确认已连入极核热点且 Wi-Fi 名称与密码正确。")
            }
        } catch { finish("本机传输失败：\(error.localizedDescription)") }
    }

    private func stopOnQueue() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
    }

    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi: AccessoryMessages.WiFi? = configuration.skipsWiFiJoin
            ? nil
            : try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password,
                                         channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
        if wifi == nil {
            log("模拟器模式：会话请求不带 Wi-Fi 组，直接让 iOS 连当前局域网地址 \(configuration.address):\(configuration.port)")
        }
    }

    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }

    private func stage(_ message: String, step: Step? = nil) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
            self?.onStage?(message)
            if let step { self?.onStep?(step) }
        }
    }

    private func finish(_ message: String) {
        stopOnQueue()
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
            self?.onFinished?(message)
        }
    }

    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }

    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        log(String(format: "发送 iAP2 消息 0x%04X", message.id))
    }

    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: log("本机 iOS 服务已响应 iAP2 在线探测")
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed("iOS 重置了 iAP2 链路") }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed("iAP2 SYN 长度不足") }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage("本机 iAP2 链路已连接，正在等待配件认证")
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded("iAP2 控制消息重组") }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed("控制消息长度") }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish("本机配件会话失败：\(error.localizedDescription)") }
    }

    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        log(String(format: "收到 iAP2 消息 0x%04X", message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed("缺少认证挑战") }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish("iOS 拒绝了配件认证（0xAA04）")
        case 0xaa05: authenticated = true; stage("iOS 已接受配件认证", step: .authenticated)
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage("iOS 已接受配件识别，正在等待 CarPlay 可用通知", step: .identified)
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish("iOS 拒绝了配件识别（0x1D03）：\(rejected)")
        case 0x4302:
            let detail = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish("iOS 拒绝了 CarPlay 会话请求（0x4302）：\(detail)")
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed("认证或识别完成前收到 CarPlay 可用通知") }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    log("CarPlay 可用传输 \(group.id)：\(value)")
                }
            }
            if controlConnected || (!expectsLocalControl && requested) { return }
            try requestSession(configuration)
            if !requested && expectsLocalControl {
                let run = generation
                for delay in [2.0, 4.5, 8.0] {
                    queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                        do { try self.requestSession(configuration) }
                        catch { self.finish("会话重试失败：\(error)") }
                    }
                }
            }
            requested = true
            stage(expectsLocalControl
                ? "已请求在 \(configuration.address):\(configuration.port) 启动 CarPlay，会话正在等待 TCP 连接"
                : "已向 \(configuration.name)（\(configuration.address):\(configuration.port)）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。",
                step: .requestingCarPlay)
        default: log(String(format: "未处理的配件消息 0x%04X", message.id))
        }
    }
}
