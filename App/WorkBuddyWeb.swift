import UIKit
import WebKit

/// WorkBuddy 网页版（https://www.workbuddy.cn/app）的 iOS 封装。
///
/// 做法对齐红果 TV 端：网页自己负责渲染和业务，原生侧只做两件事 ——
/// 把 WebView 画面抓成 1024×600 的帧投给仪表，把手柄按键翻译成网页里的
/// 键盘 / 滚轮事件。语音识别出的文字也走同一条路，直接填进网页的输入框。
///
/// 视口固定为 1024×600：仪表是横屏 1024×600，网页按这个尺寸排版，抓帧与
/// 投屏就是一一对应的；手机端只是把同一块画面缩放显示（见 `WorkBuddyWebController`）。
final class WorkBuddyWeb: NSObject {

    static let shared = WorkBuddyWeb()

    static let homeURL = URL(string: "https://www.workbuddy.cn/app")!
    static let canvas = CGSize(width: 1024, height: 600)

    /// 桌面版 Safari 的 UA：1024×600 更接近笔记本窗口，布局（侧栏 + 对话区）
    /// 比移动版完整。刻意不用 Chrome UA —— WKWebView 跑的是 WebKit，
    /// UA 与引擎不一致容易踩到站点里的 Chrome 专属分支。
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    /// 每抓到一帧回调（主线程），参数是 1024×600 的整屏快照。
    var onFrame: ((UIImage?) -> Void)?
    /// 加载状态变化（加载中 / 就绪 / 失败原因）。
    ///
    /// 这里刻意做成多订阅：仪表宿主和手机网页窗口都要显示状态，
    /// 以前用单个 `onStatus` 闭包，后打开的窗口会把宿主的回调顶掉，
    /// 仪表就一直停在进入页面时的那句“正在打开 WorkBuddy 网页…”。
    private var statusListeners: [UUID: (String) -> Void] = [:]
    var onLog: ((String) -> Void)?
    /// 网页地址变化，手机端据此刷新标题。
    var onNavigate: ((String) -> Void)?
    /// 网页登录态变化（是否已登录 + 账号名），仪表与市场行据此常驻显示。
    var onLoginChange: ((Bool, String) -> Void)?
    /// 焦点导航状态（"3/21 · 新建任务"），仪表据此把当前选中项显示出来。
    var onFocus: ((String) -> Void)?

    private(set) lazy var webView: WKWebView = makeWebView()

    /// 常驻窗口最底层的容器。WebView 必须留在窗口的可见坐标内、
    /// 未隐藏且 alpha 为 1，`takeSnapshot` 才不会拍到空白。
    private let hostView = UIView(frame: CGRect(origin: .zero, size: WorkBuddyWeb.canvas))

    private var snapshotTimer: Timer?
    private var snapshotBusy = false
    private var snapshotFailures = 0
    private var didSendFirstFrame = false
    /// 抓帧若一直不回调（切页面/退后台/WKWebView 自己卡住），旧代码会把
    /// `snapshotBusy` 永久留在 true，之后再也不抓帧，仪表就停在占位页。
    private var snapshotWatchdog: DispatchWorkItem?
    private var snapshotToken = UUID()
    /// 网页加载也要有超时提示，否则 didStart 之后收不到 didFinish 时
    /// 用户只会看到一句不变的“正在加载网页…”，没法判断该刷新还是查网络。
    private var loadWatchdog: DispatchWorkItem?
    private var started = false

    private(set) var isReady = false
    private(set) var statusText = "未启动"
    private(set) var lastError: String?

    /// 网页登录态。存在 UserDefaults 里，重启 App 后先按上次状态显示，
    /// 网页加载完再用探测结果校正 —— 这样仪表上「已登录」不会一开页就消失。
    private(set) var webLoggedIn: Bool {
        didSet { UserDefaults.standard.set(webLoggedIn, forKey: Self.loginKey) }
    }
    private(set) var webAccountName: String {
        didSet { UserDefaults.standard.set(webAccountName, forKey: Self.accountKey) }
    }

    private static let loginKey = "workbuddyWebLoggedIn"
    private static let accountKey = "workbuddyWebAccountName"
    private var loginProbeBusy = false
    private var lastLoginProbe = -Double.infinity

    private override init() {
        let savedName = UserDefaults.standard.string(forKey: Self.accountKey) ?? ""
        // 旧版把 localStorage 里的布尔 false 当成账号名写进了 UserDefaults，
        // 启动时要清掉，否则网页还没开始加载仪表就显示“已登录：false”。
        let invalid = ["", "false", "true", "null"]
        if invalid.contains(savedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            webLoggedIn = false
            webAccountName = ""
            UserDefaults.standard.removeObject(forKey: Self.loginKey)
            UserDefaults.standard.removeObject(forKey: Self.accountKey)
        } else {
            webLoggedIn = UserDefaults.standard.bool(forKey: Self.loginKey)
            webAccountName = savedName
        }
        super.init()
    }

    /// 合并“手动绑定账号”和“网页登录”两种来源，任一成立就算已登录。
    var loginSummary: String {
        if webLoggedIn {
            return webAccountName.isEmpty ? "已登录 · 网页账号" : "已登录 · \(webAccountName)"
        }
        return "未登录 · 手机登录"
    }

    /// 订阅状态。返回 token，不用了要 `removeStatusListener`，避免页面反复打开后
    /// 累积已释放页面的闭包。订阅时立刻回放一次当前状态，宿主不用自己猜。
    @discardableResult
    func addStatusListener(_ listener: @escaping (String) -> Void) -> UUID {
        let token = UUID()
        statusListeners[token] = listener
        listener(statusText)
        return token
    }

    func removeStatusListener(_ token: UUID?) {
        guard let token else { return }
        statusListeners[token] = nil
    }

    /// 重新广播一次状态。页面已经加载完再次进入投屏页时，用它把
    /// “空状态 = 正在打开”的旧文案冲掉。
    func publishStatus() {
        emitStatus(statusText)
    }

    // MARK: - 生命周期

    /// 启动（首次会加载网页）。重复调用只做“确保可见、确保有画面”。
    func start() {
        installHost()
        if !started {
            started = true
            onLog?("WorkBuddy：首次启动，加载 \(Self.homeURL.absoluteString)")
            reload()
        } else {
            // 之前已经加载过：`start()` 不会重新 load，也就没有 didStart/didFinish
            // 来通知仪表。这里主动回放状态，并立刻补抓一帧，避免停在占位页。
            onLog?("WorkBuddy：复用已加载页面 ready=\(isReady) status=\(statusText)")
            publishStatus()
            if isReady { capture() }
        }
        startSnapshotLoop()
    }

    /// 重新加载首页；登录态在 `WKWebsiteDataStore.default()` 里，重载不会掉登录。
    func reload() {
        loadWatchdog?.cancel()
        snapshotWatchdog?.cancel()
        loadWatchdog = nil
        snapshotWatchdog = nil
        snapshotBusy = false
        snapshotToken = UUID()
        isReady = false
        lastError = nil
        snapshotFailures = 0
        didSendFirstFrame = false
        updateStatus("正在加载网页…")
        onLog?("WorkBuddy：加载 \(Self.homeURL.absoluteString)")
        webView.load(URLRequest(url: Self.homeURL))

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isReady else { return }
            self.updateStatus("网页加载超时 · 在手机端点“刷新”或检查网络")
            self.onLog?("WorkBuddy：15 秒未完成加载，停在 \(self.webView.url?.absoluteString ?? "无地址")")
        }
        loadWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: watchdog)
    }

    /// 退出应用市场时调用：停掉抓帧定时器，WebView 留在底层（保持登录与未读状态）。
    func suspend() {
        stopSnapshotLoop()
        // 不取消在途快照：让它自己回调。但 watchdog 仍在，万一永远不回调，
        // 2.5 秒后会释放 snapshotBusy，下次进来还能继续抓。
    }

    /// 把 WebView 挂到指定容器（手机全屏页）；容器消失后调用 `detachToHost()`。
    /// 抓帧定时器不停：手机上看网页时，仪表上的投屏要同步变化。
    func attach(to container: UIView) {
        webView.removeFromSuperview()
        webView.transform = .identity
        webView.frame = CGRect(origin: .zero, size: Self.canvas)
        container.addSubview(webView)
    }

    func detachToHost() {
        installHost()
        startSnapshotLoop()
    }

    /// 摘掉网页（换账号 / 调试用）。
    func reset() {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            self.webLoggedIn = false
            self.webAccountName = ""
            self.loginProbeBusy = false
            self.lastLoginProbe = -Double.infinity
            self.onLoginChange?(false, "")
            self.onLog?("WorkBuddy：已清除网页数据与登录态")
            self.reload()
        }
    }

    // MARK: - 按键与输入

    /// 上下滚动。`step` 为 +1 / -1，一次半屏左右，长按会连续触发。
    func scroll(by step: Int) {
        let delta = step > 0 ? 260 : -260
        evaluate("window.__zynpg && window.__zynpg.scroll(\(delta))")
    }

    /// SET：确认 / 发送。
    func pressEnter() {
        evaluate("window.__zynpg && window.__zynpg.enter()")
    }

    /// BACK 之外的“回到网页上一层”，长按 BACK 用。
    func goBack() {
        evaluate("window.__zynpg && window.__zynpg.back()")
    }

    /// 网页是否还有上一层可退（决定 BACK 是退网页还是回市场）。
    var canGoBack: Bool {
        webView.canGoBack
    }

    /// 把文字填进网页输入框。`autoSend` 为真时顺带触发发送。
    func send(_ text: String, autoSend: Bool = true, completion: ((Bool) -> Void)? = nil) {
        let literal = Self.jsLiteral(text)
        let call = autoSend
            ? "window.__zynpg && window.__zynpg.ask(\(literal))"
            : "window.__zynpg && window.__zynpg.fill(\(literal))"
        evaluate(call) { result in
            let ok = (result as? Bool) ?? false
            if !ok {
                self.onLog?("WorkBuddy：网页里没找到输入框，文字已记下但未发送")
            }
            completion?(ok)
        }
    }

    /// 读取网页当前状态（地址、标题、是否有输入框）。
    func probe(completion: ((String) -> Void)? = nil) {
        evaluate("window.__zynpg ? window.__zynpg.info() : ''") { result in
            completion?((result as? String) ?? "")
        }
    }

    // MARK: - 焦点导航（把手 ↑↓ 唯一移动键）

    /// 网页里按视觉顺序收集可交互元素，↑↓ 移动高亮。`step` 为 ±1。
    func focusMove(_ step: Int) {
        evaluate("window.__zynpg && window.__zynpg.focused(\(step))") { [weak self] result in
            guard let self, let text = result as? String else { return }
            self.onFocus?(Self.focusLabel(text))
        }
    }

    /// SET：激活当前高亮元素（按钮/链接点击，输入框聚焦）。
    func focusActivate() {
        evaluate("window.__zynpg && window.__zynpg.activateFocused()")
    }

    /// 页面就绪 / 导航后重置焦点到第一个元素。
    func focusReset() {
        evaluate("window.__zynpg && window.__zynpg.focused(0)")
    }

    /// 把手没有左右键：焦点走不动时退回整页滚动，作为兜底。`step` ±1。
    func scrollPage(_ step: Int) {
        evaluate("window.__zynpg && window.__zynpg.scrollPage(\(step > 0 ? 1 : -1))")
    }

    /// 把桥返回的 JSON 摘要转成仪表上那行短文案。
    private static func focusLabel(_ text: String) -> String {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ""
        }
        let index = object["index"] as? Int ?? 0
        let total = object["total"] as? Int ?? 0
        let label = object["label"] as? String ?? ""
        guard total > 0 else { return "这页没有可选项 · BACK 返回" }
        return "\(index)/\(total) · \(label)"
    }

    // MARK: - 抓帧

    private func startSnapshotLoop() {
        guard snapshotTimer == nil else { return }
        // 约 6.7fps：2x 抓帧 + 降采样比 1x 略重，聊天类网页不需要更高帧率。
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.capture()
        }
        RunLoop.main.add(timer, forMode: .common)
        snapshotTimer = timer
    }

    private func stopSnapshotLoop() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
    }

    /// 探测网页登录态（页面就绪后每 2 秒最多一次）。
    func probeLogin() {
        guard isReady, !loginProbeBusy else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLoginProbe >= 2 else { return }
        lastLoginProbe = now
        loginProbeBusy = true
        webView.evaluateJavaScript("window.__zynpg ? window.__zynpg.login() : ''") { [weak self] result, _ in
            guard let self else { return }
            self.loginProbeBusy = false
            guard let text = result as? String, let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            self.applyLogin(loggedIn: (object["loggedIn"] as? Bool) ?? false,
                            name: (object["name"] as? String) ?? "")
        }
    }

    private func applyLogin(loggedIn: Bool, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = false
        if loggedIn != webLoggedIn {
            webLoggedIn = loggedIn
            changed = true
        }
        if loggedIn, !trimmed.isEmpty, trimmed != webAccountName {
            webAccountName = trimmed
            changed = true
        }
        if !loggedIn, !webAccountName.isEmpty {
            webAccountName = ""
            changed = true
        }
        guard changed else { return }
        onLog?(loggedIn
            ? "WorkBuddy：网页已登录\(webAccountName.isEmpty ? "" : "（\(webAccountName)）")"
            : "WorkBuddy：网页未登录，在手机网页里登录一次即可")
        onLoginChange?(loggedIn, webAccountName)
    }

    /// 把 2x 快照高质量缩回 TV 画布尺寸。直接让 WebKit 出 1x 图时细字会发灰，
    /// 2x 采样后用 CoreGraphics 缩回来，字边缘更实。
    private static func downsample(_ image: UIImage, to size: CGSize) -> UIImage? {
        guard image.size.width > size.width + 1 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private func capture() {
        guard !snapshotBusy, isReady else { return }
        probeLogin()
        snapshotBusy = true
        let token = UUID()
        snapshotToken = token

        // 页面切到手机窗口 / App 退后台时，takeSnapshot 的回调偶尔不再来。
        // 没有这个 watchdog，snapshotBusy 会一直是 true，仪表永远停在占位页。
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.snapshotToken == token else { return }
            self.snapshotBusy = false
            self.snapshotToken = UUID()
            self.snapshotFailures += 1
            if self.snapshotFailures == 1 {
                self.onLog?("WorkBuddy：抓画面超时，已自动重试")
                self.updateStatus("网页已加载 · 正在重试抓画面…")
            }
        }
        snapshotWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: watchdog)

        let config = WKSnapshotConfiguration()
        config.rect = CGRect(origin: .zero, size: Self.canvas)
        // 用 2x 抓帧再降采样到 1024×600：直接抓 1x 时细字边缘发虚，
        // 2x 采样后再缩回画布尺寸，TV 上的小字会明显更实。
        config.snapshotWidth = NSNumber(value: Double(Self.canvas.width * 2))
        webView.takeSnapshot(with: config) { [weak self] image, error in
            guard let self, self.snapshotToken == token else { return }
            watchdog.cancel()
            self.snapshotWatchdog = nil
            self.snapshotBusy = false
            self.snapshotToken = UUID()
            if let image {
                self.snapshotFailures = 0
                let projected = Self.downsample(image, to: Self.canvas) ?? image
                if !self.didSendFirstFrame {
                    self.didSendFirstFrame = true
                    self.onLog?("WorkBuddy：首帧已抓到并投屏（2x 采样后 \(Int(Self.canvas.width))×\(Int(Self.canvas.height))）")
                }
                self.onFrame?(projected)
                // 超时后曾写过重试提示，拿到画面就恢复成“就绪”的空状态。
                if self.statusText.contains("重试抓画面") { self.updateStatus("") }
            } else {
                self.snapshotFailures += 1
                if self.snapshotFailures == 3 {
                    let reason = error?.localizedDescription ?? "没有图像"
                    self.onLog?("WorkBuddy：抓画面失败（\(reason)），仪表会显示提示页")
                    self.updateStatus("画面抓取失败：\(reason)")
                    self.onFrame?(nil)
                }
            }
        }
    }

    // MARK: - 内部

    private func installHost() {
        guard let window = Self.keyWindow() else { return }
        if hostView.superview !== window {
            hostView.backgroundColor = .black
            hostView.isUserInteractionEnabled = false
            window.insertSubview(hostView, at: 0)
        }
        // 容器铺满窗口；WebView 的 bounds 仍是 1024×600（网页排版尺寸不变），
        // 只用 transform 缩放到窗口内。竖屏 iPhone 上不再有大半张网页跑到屏幕外，
        // takeSnapshot 才能稳定拿到整屏内容。
        hostView.frame = window.bounds
        if webView.superview !== hostView {
            webView.removeFromSuperview()
            webView.frame = CGRect(origin: .zero, size: Self.canvas)
            hostView.addSubview(webView)
        }
        let scale = min(window.bounds.width / Self.canvas.width,
                        window.bounds.height / Self.canvas.height) * 0.98
        webView.transform = CGAffineTransform(scaleX: scale, y: scale)
        webView.center = CGPoint(x: hostView.bounds.midX, y: hostView.bounds.midY)
    }

    private func updateStatus(_ text: String) {
        statusText = text
        emitStatus(text)
    }

    private func emitStatus(_ text: String) {
        let emit = { [weak self] in
            guard let self else { return }
            for listener in self.statusListeners.values { listener(text) }
        }
        if Thread.isMainThread {
            emit()
        } else {
            DispatchQueue.main.async(execute: emit)
        }
    }

    private func evaluate(_ script: String, completion: ((Any?) -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.webView.evaluateJavaScript(script) { result, error in
                if let error {
                    self.onLog?("WorkBuddy：脚本执行失败 \(error.localizedDescription)")
                }
                completion?(result)
            }
        }
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let window = scene.windows.first(where: { $0.isKeyWindow }) { return window }
        }
        return scenes.first?.windows.first
    }

    /// 把 Swift 字符串安全嵌进 JS 表达式。
    private static func jsLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let json = String(data: data, encoding: .utf8), json.count >= 2 else {
            return "\"\""
        }
        return String(json.dropFirst().dropLast())
    }

    // MARK: - WebView 构造

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 默认 store 是持久化的：扫码登录一次，之后一直有效。
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.bridgeScript,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        controller.add(self, name: "zynpg")
        configuration.userContentController = controller

        let view = WKWebView(frame: CGRect(origin: .zero, size: Self.canvas), configuration: configuration)
        view.customUserAgent = Self.desktopUserAgent
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.isOpaque = true
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.bounces = false
        return view
    }

    /// 注入到每个页面里的桥。只依赖标准 DOM，不假定 WorkBuddy 的类名。
    private static let bridgeScript = #"""
    (function () {
      if (window.__zynpg) { return; }
      var api = {};

      // 仪表是 1024×600 的 TV 画布，WorkBuddy 在这个宽度下会走小屏 scaling，
      // 侧栏/提示文字偏小且发虚。这里只放大它自己的字号变量，不缩放整个布局，
      // 这样侧栏宽度和排版不变，但字在 TV 上能看清。
      function applyTvReadability() {
        if (document.getElementById('zynpg-tv-readability')) { return; }
        var style = document.createElement('style');
        style.id = 'zynpg-tv-readability';
        style.textContent = [
          ':root, .radix-themes, [data-scaling] {',
          '  --scaling: 1.18 !important;',
          '  --wb-font-size-1: 9px !important;',
          '  --wb-font-size-2: 11px !important;',
          '  --wb-font-size-3: 14px !important;',
          '  --wb-font-size-4: 15px !important;',
          '  --wb-font-size-5: 16px !important;',
          '  --wb-font-size-6: 19px !important;',
          '  --wb-font-size-7: 21px !important;',
          '  --wb-font-size-8: 24px !important;',
          '  --wb-font-size-9: 28px !important;',
          '  --wb-font-size-10: 33px !important;',
          '  --wb-font-size-11: 38px !important;',
          '}',
          'html, body {',
          '  -webkit-text-size-adjust: 100% !important;',
          '  text-rendering: optimizeLegibility !important;',
          '  -webkit-font-smoothing: auto !important;',
          '}',
          'input::placeholder, textarea::placeholder {',
          '  color: #828892 !important; opacity: 1 !important;',
          '}'
        ].join('\n');
        (document.head || document.documentElement).appendChild(style);
        try { document.documentElement.setAttribute('data-scaling', '110%'); } catch (e) {}
        try { window.webkit.messageHandlers.zynpg.postMessage({ type: 'tvReadability' }); } catch (e) {}
      }
      applyTvReadability();
      if (document.addEventListener) {
        document.addEventListener('DOMContentLoaded', applyTvReadability);
      }
      try {
        new MutationObserver(applyTvReadability).observe(document.documentElement, { childList: true });
      } catch (e) {}

      function visible(el) {
        if (!el) { return false; }
        var r = el.getBoundingClientRect();
        return r.width > 4 && r.height > 4;
      }

      function fire(el, type, key, code, keyCode) {
        var init = { key: key, code: code, bubbles: true, cancelable: true, composed: true };
        var ev;
        try { ev = new KeyboardEvent(type, init); } catch (e) { ev = document.createEvent('Event'); ev.initEvent(type, true, true); }
        try {
          Object.defineProperty(ev, 'keyCode', { get: function () { return keyCode; } });
          Object.defineProperty(ev, 'which', { get: function () { return keyCode; } });
        } catch (e) {}
        (el || document.activeElement || document.body).dispatchEvent(ev);
      }

      api.composer = function () {
        var list = document.querySelectorAll('textarea, [contenteditable="true"], [role="textbox"], input[type="text"]');
        var best = null, area = 0;
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (!visible(el)) { continue; }
          var r = el.getBoundingClientRect();
          if (r.width * r.height > area) { best = el; area = r.width * r.height; }
        }
        return best;
      };

      api.sendButton = function () {
        var list = document.querySelectorAll('button, [role="button"]');
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (!visible(el) || el.disabled) { continue; }
          var label = ((el.getAttribute('aria-label') || '') + ' ' +
                       (el.getAttribute('data-testid') || '') + ' ' +
                       (el.getAttribute('title') || ' ') + ' ' +
                       (el.textContent || '')).toLowerCase();
          if (/发送|send|submit/.test(label)) { return el; }
        }
        return null;
      };

      api.fill = function (text) {
        var el = api.composer();
        if (!el) { return false; }
        el.focus();
        if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') {
          var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          var setter = Object.getOwnPropertyDescriptor(proto, 'value');
          if (setter && setter.set) { setter.set.call(el, text); } else { el.value = text; }
          el.dispatchEvent(new Event('input', { bubbles: true }));
        } else {
          el.textContent = text;
          try {
            el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, inputType: 'insertText' }));
          } catch (e) {
            el.dispatchEvent(new Event('input', { bubbles: true }));
          }
        }
        return true;
      };

      api.enter = function () {
        var el = api.composer();
        if (el) { el.focus(); }
        var target = el || document.activeElement || document.body;
        fire(target, 'keydown', 'Enter', 'Enter', 13);
        fire(target, 'keypress', 'Enter', 'Enter', 13);
        fire(target, 'keyup', 'Enter', 'Enter', 13);
        return true;
      };

      api.ask = function (text) {
        if (!api.fill(text)) { return false; }
        var button = api.sendButton();
        if (button) { button.click(); } else { api.enter(); }
        return true;
      };

      api.scroll = function (dy) {
        var el = document.elementFromPoint(window.innerWidth / 2, window.innerHeight / 2) || document.body;
        try {
          el.dispatchEvent(new WheelEvent('wheel', { deltaY: dy, bubbles: true, cancelable: true }));
        } catch (e) {}
        // 兜底：找聊天区最常见的可滚动祖先，直接改 scrollTop。
        var node = el;
        while (node && node !== document.body) {
          if (node.scrollHeight - node.clientHeight > 8) {
            node.scrollTop += dy;
            return true;
          }
          node = node.parentElement;
        }
        window.scrollBy(0, dy);
        return true;
      };

      api.back = function () { history.back(); };

      // ---- 焦点导航 ----
      // 把手只有 ↑↓/SET/BACK，没有鼠标和左右键。这里按视觉顺序（先行后列）
      // 收集页面上真正可见、可点的元素，↑↓ 在它们之间移动一个高亮框，SET 激活。
      // 只依赖标准 DOM，不假定 WorkBuddy 的类名，站点改版也不会整页失效。
      var focusables = [];
      var focusIndex = 0;
      var focusRing = null;
      var focusRingStyle = null;

      function focusText(el) {
        if (!el) { return ''; }
        var t = (el.getAttribute('aria-label') || el.getAttribute('title') ||
                 el.getAttribute('placeholder') || el.textContent || el.value || '');
        return (t + '').replace(/\s+/g, ' ').trim().slice(0, 18);
      }

      function focusCollect() {
        var selector = 'button,a[href],input:not([type=hidden]),textarea,select,' +
                       '[contenteditable="true"],[role="button"],[role="textbox"],[tabindex]:not([tabindex="-1"])';
        var list = [];
        var all = [];
        try { all = document.querySelectorAll(selector); } catch (e) { return list; }
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (!visible(el)) { continue; }
          var r = el.getBoundingClientRect();
          // 排除贴边/半屏外和装饰性的小图标，避免焦点落在看不清的东西上。
          if (r.width < 10 || r.height < 10) { continue; }
          if (r.top > window.innerHeight - 8 || r.bottom < 8) { continue; }
          list.push({ el: el, top: r.top + window.scrollY, left: r.left + window.scrollX });
        }
        list.sort(function (a, b) {
          if (Math.abs(a.top - b.top) > 12) { return a.top - b.top; }
          return a.left - b.left;
        });
        return list;
      }

      function focusClearRing() {
        if (focusRing && focusRingStyle) {
          try {
            focusRing.style.outline = focusRingStyle.outline;
            focusRing.style.outlineOffset = focusRingStyle.outlineOffset;
            focusRing.style.boxShadow = focusRingStyle.boxShadow;
          } catch (e) {}
        }
        focusRing = null;
        focusRingStyle = null;
      }

      function focusPaint() {
        focusClearRing();
        if (!focusables.length) { return; }
        focusIndex = Math.max(0, Math.min(focusables.length - 1, focusIndex));
        var el = focusables[focusIndex].el;
        try {
          focusRingStyle = {
            outline: el.style.outline,
            outlineOffset: el.style.outlineOffset,
            boxShadow: el.style.boxShadow
          };
          el.style.outline = '3px solid #f35d7b';
          el.style.outlineOffset = '2px';
          el.style.boxShadow = '0 0 0 4px rgba(243,93,123,0.28)';
          focusRing = el;
          // 元素离屏时把它滚进视野，仪表上才看得见焦点。
          var r = el.getBoundingClientRect();
          if (r.top < 70 || r.bottom > window.innerHeight - 70) {
            el.scrollIntoView({ block: 'center', inline: 'nearest' });
          }
        } catch (e) {}
      }

      api.focused = function (step) {
        // 页面会异步刷新（消息到达、任务列表变化），每次都重新收集，
        // 但保留上次选中的相对位置，让连续按 ↑↓ 的手感稳定。
        var previous = focusables.length ? focusables[focusIndex] : null;
        focusables = focusCollect();
        if (!focusables.length) {
          focusIndex = 0;
          focusClearRing();
          return JSON.stringify({ index: 0, total: 0, label: '' });
        }
        if (step !== 0) {
          var found = -1;
          if (previous) {
            for (var i = 0; i < focusables.length; i++) {
              if (focusables[i].el === previous.el) { found = i; break; }
            }
          }
          focusIndex = found >= 0 ? found + step : (step > 0 ? focusIndex + 1 : focusIndex - 1);
          focusIndex = Math.max(0, Math.min(focusables.length - 1, focusIndex));
        }
        focusPaint();
        return JSON.stringify({
          index: focusIndex + 1,
          total: focusables.length,
          label: focusText(focusables[focusIndex].el)
        });
      };

      api.activateFocused = function () {
        if (!focusables.length) {
          focusables = focusCollect();
          focusIndex = 0;
        }
        if (!focusables.length) { return false; }
        var el = focusables[focusIndex].el;
        try {
          el.focus();
          // 原生 click 对 React/Vue 的委托都能触发；以后备 keydown 兜底。
          el.click();
        } catch (e) {
          fire(el, 'keydown', 'Enter', 'Enter', 13);
          fire(el, 'keyup', 'Enter', 'Enter', 13);
        }
        // 点击可能改动 DOM，下一帧重新收集即可，这里先把旧高亮摘掉。
        focusClearRing();
        return true;
      };

      api.scrollPage = function (dir) {
        try { window.scrollBy(0, dir > 0 ? 320 : -320); } catch (e) {}
        var el = document.scrollingElement || document.documentElement || document.body;
        if (el) { el.scrollTop += dir > 0 ? 320 : -320; }
        return true;
      };

      api.info = function () {
        return JSON.stringify({
          url: location.href,
          title: document.title,
          composer: !!api.composer(),
          send: !!api.sendButton()
        });
      };

      api.arrow = function (up) {
        var el = api.composer() || document.activeElement || document.body;
        var key = up ? 'ArrowUp' : 'ArrowDown';
        var code = up ? 38 : 40;
        fire(el, 'keydown', key, key, code);
        fire(el, 'keyup', key, key, code);
      };

      // 登录态探测：仅“有可见输入框 + 没有密码框 + 不在登录路径 + 正文已渲染”
      // 才算已登录。以前只看正文长度，会把未登录的落地页也算成已登录；
      // 而且 localStorage 里叫 userName 的布尔 false 会被当成账号名显示出来。
      api.login = function () {
        var pwd = document.querySelectorAll('input[type="password"]');
        var hasPassword = false;
        for (var i = 0; i < pwd.length; i++) { if (visible(pwd[i])) { hasPassword = true; break; } }
        var composer = !!api.composer();
        var path = (location.pathname || '').toLowerCase();
        var loginPath = /(^|\/)(login|signin|sign-in|auth|passport)(\/|$)/.test(path);
        // 未登录的首页也有输入框和长正文，但侧栏 / 按钮上一定有“登录 / 注册”。
        // 只看正文长度会把落地页误判成已登录。
        var loginCta = false;
        var loginWords = /(登录|注册|sign\s*in|log\s*in|sign\s*up)/i;
        var ctaList = document.querySelectorAll('a[href],button,[role="button"]');
        for (var j = 0; j < ctaList.length; j++) {
          var cta = ctaList[j];
          if (!visible(cta)) { continue; }
          var ctaText = (cta.getAttribute('aria-label') || '') + ' ' + (cta.textContent || '');
          if (loginWords.test(ctaText)) { loginCta = true; break; }
        }
        var bodyText = '';
        try { bodyText = (document.body && document.body.innerText || '').slice(0, 4000); } catch (e) {}
        var ready = composer && !hasPassword && !loginPath && !loginCta &&
                    bodyText.replace(/\s/g, '').length > 20;
        var name = '';
        var invalidValues = /^(false|true|null|undefined|0|1|yes|no)$/i;
        try {
          for (var k = 0; k < localStorage.length; k++) {
            var key = localStorage.key(k) || '';
            if (!/(user.?name|nick.?name|display.?name|account|profile)/i.test(key)) { continue; }
            var v = (localStorage.getItem(key) || '').trim();
            if (!v || invalidValues.test(v) || v.length < 2 || v.length > 24 ||
                /[{}"\[\]]/.test(v)) { continue; }
            name = v; break;
          }
        } catch (e) {}
        return JSON.stringify({
          loggedIn: ready,
          hasPassword: hasPassword,
          composer: composer,
          loginCta: loginCta,
          name: name
        });
      };

      window.__zynpg = api;
      try { window.webkit.messageHandlers.zynpg.postMessage({ type: 'ready', url: location.href }); } catch (e) {}
    })();
    """#
}

// MARK: - WKNavigationDelegate

extension WorkBuddyWeb: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isReady = false
        updateStatus("正在加载网页…")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadWatchdog?.cancel()
        loadWatchdog = nil
        isReady = true
        lastError = nil
        updateStatus("")
        onNavigate?(webView.url?.absoluteString ?? "")
        onLog?("WorkBuddy：页面就绪 \(webView.url?.absoluteString ?? "")")
        lastLoginProbe = -Double.infinity
        probeLogin()
        // 页面就绪后建焦点：DOM 由脚本异步渲染，延后一点才收得到元素。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.isReady else { return }
            self.focusReset()
        }
        // 刚就绪时立刻抓一帧，避免仪表空白等下一个定时器。
        capture()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handle(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handle(error)
    }

    private func handle(_ error: Error) {
        let ns = error as NSError
        // 网页内部的取消（如前端路由跳转）不算失败。
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        loadWatchdog?.cancel()
        loadWatchdog = nil
        isReady = false
        lastError = error.localizedDescription
        updateStatus("网页加载失败：\(error.localizedDescription)")
        onLog?("WorkBuddy：加载失败 \(error.localizedDescription)")
    }
}

// MARK: - WKUIDelegate / 脚本消息

extension WorkBuddyWeb: WKUIDelegate, WKScriptMessageHandler {

    /// 网页里 `target=_blank` 的链接（如打开文档、帮助页）就地加载，避免弹出无界面的新窗口。
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func userContentController(_ userContentController: WKUserContentController,
                              didReceive message: WKScriptMessage) {
        guard message.name == "zynpg" else { return }
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "ready" {
            onLog?("WorkBuddy：网页桥已就绪")
        } else if type == "tvReadability" {
            onLog?("WorkBuddy：TV 字号样式已注入（scaling 1.18）")
        }
    }
}
