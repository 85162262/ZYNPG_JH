import Foundation
import Network

/// 局域网投屏模拟器（PC 端 `Soft_Tool`）调试开关。
///
/// 默认**关闭**：关闭时目标地址仍是实车仪表 `192.168.0.1`，启动条件、Wi-Fi 绑定、
/// 校验逻辑与原来完全一致，不影响上车使用。
///
/// 打开后把 1024×600 画面推到同一局域网里运行 `Soft_Tool` 的 PC：
/// - 不再要求绑定极核热点，本机 `en0` 地址即可启动，方便在没有仪表时调试应用市场 / WorkBuddy；
/// - `Soft_Tool` 里勾选「极核投屏模拟器」并启动，端口固定 `10930`；
/// - PC 侧同时回传 ↑↓ / SET / BACK，可当把件用。
enum LANSimulator {
    /// 实车仪表地址，保持与 `ReceiverViewController.defaultZeehoAddress` 一致。
    static let defaultZeehoAddress = "192.168.0.1"
    /// 极核探测端口，模拟器与实车使用同一个端口。
    static let port: UInt16 = 10930

    private static let enabledKey = "lanSimulatorEnabled"
    private static let hostKey = "lanSimulatorHost"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var host: String {
        get { (UserDefaults.standard.string(forKey: hostKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: hostKey) }
    }

    /// 只接受可解析的 IPv4，避免半截输入把会话指到无效地址。
    static var hasValidHost: Bool {
        var parsed = in_addr()
        let value = host
        return !value.isEmpty && inet_pton(AF_INET, value, &parsed) == 1
    }

    /// 开关打开且地址有效时才算生效；任一条件不满足都退回实车地址。
    static var isActive: Bool { isEnabled && hasValidHost }

    static var targetAddress: String { isActive ? host : defaultZeehoAddress }

    /// 调试时用 Wi-Fi 地址启动，不依赖极核热点。
    static var localAddress: String? {
        ReceiverConfiguration.wifiIPv4Address() ?? ReceiverConfiguration.localIPv4Addresses(skipCellular: true).first
    }

    /// 探测模拟器端口是否可达，回调一句给人看的结果。
    static func probe(_ completion: @escaping (String) -> Void) {
        guard hasValidHost else {
            completion("先填写模拟器地址（PC 的局域网 IP）")
            return
        }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        let target = host
        let connection = NWConnection(host: NWEndpoint.Host(target), port: endpointPort, using: .tcp)
        let queue = DispatchQueue(label: "local.zynpg.jh.lanSimulator.probe")
        let once = ProbeOnce()
        let finish: (String) -> Void = { text in
            guard once.claim() else { return }
            connection.cancel()
            DispatchQueue.main.async { completion(text) }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                finish("已连通 \(target):\(port)，Soft_Tool 应该已经看到画面")
            case .failed(let error):
                finish("连接失败：\(error.localizedDescription)")
            case .waiting(let error):
                finish("暂时连不上：\(error.localizedDescription)；确认手机与 PC 在同一局域网，且 PC 防火墙放行 10930")
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 4) {
            finish("4 秒内无响应：确认 Soft_Tool 已点「启动模拟终端」且勾选了「极核投屏模拟器」")
        }
    }

    /// 探测只回调一次，避免 ready 之后 failed 再覆盖结论。
    private final class ProbeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}
