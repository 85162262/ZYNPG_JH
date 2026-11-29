import Foundation

/// 极核车机近场 Wi-Fi OTA 固件升级接口（已预留协议抽象，默认 **未启用**）。
///
/// 安全红线：
/// - 独立于 LinkPhone 壁纸通道（`:10950`）与 CarPlay 投屏通道（`:10920`），禁止混用端口；
/// - `ZeehoWiFiOTAFeatureGate.isEnabled` 固定为 `false`，当前版本禁止发起真实网络探测或固件刷写，
///   所有操作均直接返回 `.featureDisabled`。
public enum ZeehoWiFiOTAFeatureGate {
    public static let isEnabled: Bool = false
    public static let disabledReason: String = "Wi-Fi OTA 固件升级接口已预留，当前版本暂未启用实车刷写。"
}

public enum ZeehoWiFiOTATarget: String, CaseIterable, Codable, Sendable {
    case dashboard = "仪表主机 (DASH)"
    case gateway = "485/BLE 网关"
    case motorController = "电机控制器 (MCU)"
}

public struct ZeehoWiFiOTAConfig: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var connectTimeout: TimeInterval
    public var transferChunkBytes: Int
    public var requireVerifiedSignature: Bool

    public static let defaultConfig = ZeehoWiFiOTAConfig(
        host: "192.168.0.1",
        port: 10086,
        connectTimeout: 5.0,
        transferChunkBytes: 4096,
        requireVerifiedSignature: true
    )

    public init(
        host: String = "192.168.0.1",
        port: UInt16 = 10086,
        connectTimeout: TimeInterval = 5.0,
        transferChunkBytes: Int = 4096,
        requireVerifiedSignature: Bool = true
    ) {
        self.host = host
        self.port = port
        self.connectTimeout = connectTimeout
        self.transferChunkBytes = transferChunkBytes
        self.requireVerifiedSignature = requireVerifiedSignature
    }
}

public struct ZeehoWiFiOTAPackage: Equatable, Sendable {
    public let target: ZeehoWiFiOTATarget
    public let fileURL: URL
    public let version: String
    public let byteSize: Int
    public let sha256Hex: String
    public let signatureVerified: Bool

    public init(
        target: ZeehoWiFiOTATarget,
        fileURL: URL,
        version: String,
        byteSize: Int,
        sha256Hex: String,
        signatureVerified: Bool
    ) {
        self.target = target
        self.fileURL = fileURL
        self.version = version
        self.byteSize = byteSize
        self.sha256Hex = sha256Hex
        self.signatureVerified = signatureVerified
    }
}

/// 10 字节大端帧头（对齐车机近场二进制命令头定义，独立端口 `:10086`）。
public struct ZeehoWiFiOTAFrameHeader: Equatable, Sendable {
    public static let headerSize = 10
    public static let defaultMagic: UInt16 = 0x5A48 // "ZH"

    public let magic: UInt16
    public let command: UInt16
    public let sequence: UInt16
    public let payloadLength: UInt32

    public init(magic: UInt16 = Self.defaultMagic, command: UInt16, sequence: UInt16, payloadLength: UInt32) {
        self.magic = magic
        self.command = command
        self.sequence = sequence
        self.payloadLength = payloadLength
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.headerSize)
        var m = magic.bigEndian
        var c = command.bigEndian
        var s = sequence.bigEndian
        var l = payloadLength.bigEndian
        withUnsafeBytes(of: &m) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &c) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &l) { data.append(contentsOf: $0) }
        return data
    }

    public static func decode(from data: Data) -> ZeehoWiFiOTAFrameHeader? {
        guard data.count >= headerSize else { return nil }
        let b = [UInt8](data.prefix(headerSize))
        let magic = (UInt16(b[0]) << 8) | UInt16(b[1])
        let cmd = (UInt16(b[2]) << 8) | UInt16(b[3])
        let seq = (UInt16(b[4]) << 8) | UInt16(b[5])
        let len = (UInt32(b[6]) << 24) | (UInt32(b[7]) << 16) | (UInt32(b[8]) << 8) | UInt32(b[9])
        return ZeehoWiFiOTAFrameHeader(magic: magic, command: cmd, sequence: seq, payloadLength: len)
    }
}

public enum ZeehoWiFiOTAState: Equatable, Sendable {
    case disabled(reason: String)
    case idle
    case probing
    case ready(deviceVersion: String)
    case transferring(progress: Double, sentBytes: Int, totalBytes: Int)
    case verifying
    case completed
    case failed(message: String)

    public var summaryText: String {
        switch self {
        case .disabled: "未启用"
        case .idle: "就绪"
        case .probing: "探测中…"
        case let .ready(ver): "已就绪 (\(ver))"
        case let .transferring(p, _, _): String(format: "传输中 %.0f%%", p * 100.0)
        case .verifying: "校验签名中…"
        case .completed: "升级完成"
        case let .failed(msg): "失败：\(msg)"
        }
    }
}

public enum ZeehoWiFiOTAError: Error, LocalizedError, Equatable, Sendable {
    case featureDisabled
    case invalidPackage(String)
    case notConnectedToVehicleWiFi
    case transportUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .featureDisabled:
            return ZeehoWiFiOTAFeatureGate.disabledReason
        case let .invalidPackage(reason):
            return "固件包无效：\(reason)"
        case .notConnectedToVehicleWiFi:
            return "尚未连接到极核车机热点"
        case let .transportUnavailable(reason):
            return "Wi-Fi OTA 传输不可用：\(reason)"
        }
    }
}

public protocol ZeehoWiFiOTAClientProtocol: AnyObject {
    var isEnabled: Bool { get }
    var config: ZeehoWiFiOTAClient.ConfigurationSnapshot { get }
    var state: ZeehoWiFiOTAState { get }
    func probeEndpoint(completion: @escaping (Result<String, ZeehoWiFiOTAError>) -> Void)
    func validatePackage(at url: URL, target: ZeehoWiFiOTATarget) -> Result<ZeehoWiFiOTAPackage, ZeehoWiFiOTAError>
    func startUpload(
        package: ZeehoWiFiOTAPackage,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, ZeehoWiFiOTAError>) -> Void
    )
    func cancel()
}

/// 极核 Wi-Fi OTA 客户端实现（当前仅暴露预留契约，运行态恒为未启用）。
public final class ZeehoWiFiOTAClient: ZeehoWiFiOTAClientProtocol, @unchecked Sendable {
    public struct ConfigurationSnapshot: Equatable, Sendable {
        public let host: String
        public let port: UInt16
        public let connectTimeout: TimeInterval
        public let transferChunkBytes: Int
        public let requireVerifiedSignature: Bool
        public let supportedTargets: [ZeehoWiFiOTATarget]
    }

    public static let shared = ZeehoWiFiOTAClient()

    private let lock = NSLock()
    private var _config: ZeehoWiFiOTAConfig
    private var _state: ZeehoWiFiOTAState

    public var isEnabled: Bool { ZeehoWiFiOTAFeatureGate.isEnabled }

    public var config: ConfigurationSnapshot {
        lock.withLock {
            ConfigurationSnapshot(
                host: _config.host,
                port: _config.port,
                connectTimeout: _config.connectTimeout,
                transferChunkBytes: _config.transferChunkBytes,
                requireVerifiedSignature: _config.requireVerifiedSignature,
                supportedTargets: ZeehoWiFiOTATarget.allCases
            )
        }
    }

    public var state: ZeehoWiFiOTAState {
        lock.withLock { _state }
    }

    public init(config: ZeehoWiFiOTAConfig = .defaultConfig) {
        self._config = config
        self._state = ZeehoWiFiOTAFeatureGate.isEnabled
            ? .idle
            : .disabled(reason: ZeehoWiFiOTAFeatureGate.disabledReason)
    }

    public func probeEndpoint(completion: @escaping (Result<String, ZeehoWiFiOTAError>) -> Void) {
        guard isEnabled else {
            completion(.failure(.featureDisabled))
            return
        }
        completion(.failure(.featureDisabled))
    }

    public func validatePackage(at url: URL, target: ZeehoWiFiOTATarget) -> Result<ZeehoWiFiOTAPackage, ZeehoWiFiOTAError> {
        guard isEnabled else {
            return .failure(.featureDisabled)
        }
        return .failure(.featureDisabled)
    }

    public func startUpload(
        package: ZeehoWiFiOTAPackage,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, ZeehoWiFiOTAError>) -> Void
    ) {
        guard isEnabled else {
            completion(.failure(.featureDisabled))
            return
        }
        completion(.failure(.featureDisabled))
    }

    public func cancel() {
        guard isEnabled else { return }
        lock.withLock { _state = .idle }
    }
}
