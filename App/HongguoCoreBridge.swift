import Foundation

/// 进程内运行 hongguo-tv 的 Go 核心（`Frameworks/HongguoCore.a`）。
///
/// 符号用 `dlsym` 解析而不是直接声明：仓库默认不带这个静态库，
/// 未链接核心时 App 仍能正常构建，应用市场里会显示“核心未安装”，
/// 而不是一启动就崩溃。
final class HongguoCoreBridge {
    static let shared = HongguoCoreBridge()

    enum State: Equatable {
        case unavailable
        case stopped
        case starting
        case running(Int)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        var title: String {
            switch self {
            case .unavailable: return "核心未安装"
            case .stopped: return "核心未启动"
            case .starting: return "核心启动中"
            case .running(let port): return "核心运行中 · \(port)"
            case .failed(let message): return message
            }
        }

        /// 面向仪表的完整原因。以前所有未就绪情况都显示同一句“红果核心未启动”，
        /// 无法区分“库没链进来”和“起了但失败”，排查时全靠猜。
        var detail: String {
            switch self {
            case .unavailable: return "红果核心未安装：Frameworks/HongguoCore.a 未链接"
            case .stopped: return "红果核心未启动"
            case .starting: return "红果核心正在启动…"
            case .running(let port): return "红果核心运行中 · 端口 \(port)"
            case .failed(let message): return "红果核心启动失败：\(message)"
            }
        }
    }

    private typealias StartFunction = @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    private typealias StopFunction = @convention(c) () -> Void

    private let startFunction: StartFunction?
    private let stopFunction: StopFunction?

    private let lock = NSLock()
    private var stateStorage: State = .stopped
    private var portStorage = 0
    private var starting = false
    /// `start` 进行中时进来的调用者：启动结束后统一回调，避免第二个调用者
    /// 直接拿到 `.starting` 而当次操作就失败。
    private var waiters: [(State) -> Void] = []

    private init() {
        let handle = dlopen(nil, RTLD_NOW)
        startFunction = Self.resolve(handle, "HongguoCoreStart")
        stopFunction = Self.resolve(handle, "HongguoCoreStop")
        if startFunction == nil || stopFunction == nil {
            stateStorage = .unavailable
        }
    }

    var state: State {
        lock.lock(); defer { lock.unlock() }
        return stateStorage
    }

    /// 静态库是否真的链进了主二进制。为 nil 说明 `-force_load` 缺失或库文件不存在。
    var symbolsResolved: Bool { startFunction != nil && stopFunction != nil }

    var port: Int {
        lock.lock(); defer { lock.unlock() }
        return portStorage
    }

    var baseURL: URL? {
        let current = port
        guard current > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(current)")
    }

    /// 启动核心。回调固定回到主线程。
    func start(completion: ((State) -> Void)? = nil) {
        lock.lock()
        if stateStorage.isRunning {
            let current = stateStorage
            lock.unlock()
            DispatchQueue.main.async { completion?(current) }
            return
        }
        if starting {
            // 已有一次启动在跑：排队等同一个结果，不要立刻回 .starting。
            if let completion { waiters.append(completion) }
            lock.unlock()
            return
        }
        guard let startFunction else {
            stateStorage = .unavailable
            lock.unlock()
            DispatchQueue.main.async { completion?(.unavailable) }
            return
        }
        starting = true
        stateStorage = .starting
        lock.unlock()

        let directory = Self.dataDirectory()
        let savedPort = UserDefaults.standard.object(forKey: "hongguoCorePort") as? Int ?? 0
        let port = Int32(savedPort)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let bound = directory.withCString { pointer in
                startFunction(port, pointer)
            }
            guard let self else { return }
            self.lock.lock()
            self.starting = false
            if bound > 0 {
                self.portStorage = Int(bound)
                self.stateStorage = .running(Int(bound))
                UserDefaults.standard.set(Int(bound), forKey: "hongguoCorePort")
            } else {
                self.portStorage = 0
                self.stateStorage = .failed("核心启动失败（返回码 \(bound)）")
            }
            let result = self.stateStorage
            let pending = self.waiters
            self.waiters = []
            self.lock.unlock()
            DispatchQueue.main.async {
                completion?(result)
                pending.forEach { $0(result) }
            }
        }
    }

    func stop() {
        lock.lock()
        let function = stopFunction
        let wasRunning = stateStorage.isRunning
        lock.unlock()
        guard wasRunning else { return }
        function?()
        lock.lock()
        portStorage = 0
        stateStorage = .stopped
        lock.unlock()
    }

    private static func resolve<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
        guard let handle, let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    private static func dataDirectory() -> String {
        let manager = FileManager.default
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? manager.temporaryDirectory
        let directory = base.appendingPathComponent("hongguo-core", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.path
    }
}
