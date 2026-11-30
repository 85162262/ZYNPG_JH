import UIKit

/// iPhone 端的 WorkBuddy 网页窗口。
///
/// 仪表是 1024×600 的横屏，网页也按这个视口排版，所以手机上看到的是同一块
/// 画面的缩小版（可双指放大）。登录、键盘输入、语音输入都在这台手机上完成，
/// 结果实时反映到仪表投屏里。
final class WorkBuddyWebController: UIViewController {

    private let topBar = UIView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let scrollView = UIScrollView()
    private let bottomBar = UIView()
    private let inputField = UITextField()
    private let voiceButton = UIButton(type: .system)
    private let sendButton = UIButton(type: .system)

    private var previousFinal: ((String) -> Void)?
    private var previousPartial: ((String) -> Void)?
    private var previousListening: ((Bool) -> Void)?
    private var previousError: ((String) -> Void)?
    private var lastLayoutSize: CGSize = .zero
    private var didSetInitialZoom = false
    private var webStatusToken: UUID?

    private let web = WorkBuddyWeb.shared

    deinit {
        web.removeStatusListener(webStatusToken)
    }

    /// 从「语音输入」进来时，打开就自动开始收音。
    var autoListenOnAppear = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.05, alpha: 1)
        buildTopBar()
        buildContent()
        buildBottomBar()
        wireWeb()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        web.start()
        web.attach(to: scrollView)
        scrollView.contentSize = WorkBuddyWeb.canvas
        applyInitialZoom()
        takeOverVoice()
        titleLabel.text = "WorkBuddy"
        statusLabel.text = web.statusText
        web.probe { [weak self] info in
            guard let self,
                  let data = info.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any],
                  let title = dict["title"] as? String, !title.isEmpty else { return }
            self.titleLabel.text = title
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restoreVoice()
        // WebView 回到窗口底层继续渲染，投屏不受影响。
        web.detachToHost()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard autoListenOnAppear else { return }
        autoListenOnAppear = false
        statusLabel.text = "正在听…"
        WorkBuddyVoice.shared.start()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top: CGFloat = 52 + view.safeAreaInsets.top
        let bottom: CGFloat = 58 + view.safeAreaInsets.bottom
        topBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top)
        bottomBar.frame = CGRect(x: 0, y: view.bounds.height - bottom, width: view.bounds.width, height: bottom)
        scrollView.frame = CGRect(x: 0, y: top, width: view.bounds.width,
                                  height: view.bounds.height - top - bottom)
        if view.bounds.size != lastLayoutSize {
            lastLayoutSize = view.bounds.size
            applyInitialZoom()
        }
    }

    // MARK: - 界面

    private func buildTopBar() {
        topBar.backgroundColor = UIColor(white: 0.09, alpha: 1)

        let close = UIButton(type: .system)
        close.setTitle("关闭", for: .normal)
        close.setTitleColor(.white, for: .normal)
        close.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(close)

        titleLabel.text = "WorkBuddy"
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(titleLabel)

        statusLabel.textColor = UIColor(white: 0.6, alpha: 1)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textAlignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(statusLabel)

        let reload = UIButton(type: .system)
        reload.setTitle("刷新", for: .normal)
        reload.setTitleColor(.white, for: .normal)
        reload.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        reload.addTarget(self, action: #selector(reloadTapped), for: .touchUpInside)
        reload.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(reload)

        let cast = UIButton(type: .system)
        cast.setTitle("投屏", for: .normal)
        cast.setTitleColor(.white, for: .normal)
        cast.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        cast.addTarget(self, action: #selector(castTapped), for: .touchUpInside)
        cast.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(cast)

        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 14),
            close.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -8),
            cast.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            cast.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            reload.trailingAnchor.constraint(equalTo: cast.leadingAnchor, constant: -16),
            reload.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            titleLabel.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            titleLabel.topAnchor.constraint(equalTo: topBar.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: close.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: reload.leadingAnchor, constant: -8),
            statusLabel.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    private func buildContent() {
        scrollView.backgroundColor = .black
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.delegate = self
        scrollView.maximumZoomScale = 2.0
        scrollView.minimumZoomScale = 0.2
        view.addSubview(scrollView)
        view.addSubview(topBar)
    }

    private func buildBottomBar() {
        bottomBar.backgroundColor = UIColor(white: 0.09, alpha: 1)
        view.addSubview(bottomBar)

        inputField.placeholder = "输入指令，直接发到 WorkBuddy"
        inputField.textColor = .white
        inputField.backgroundColor = UIColor(white: 0.16, alpha: 1)
        inputField.layer.cornerRadius = 8
        inputField.font = .systemFont(ofSize: 15)
        inputField.returnKeyType = .send
        inputField.delegate = self
        inputField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        inputField.leftViewMode = .always
        inputField.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(inputField)

        voiceButton.setTitle("语音", for: .normal)
        voiceButton.setTitleColor(.white, for: .normal)
        voiceButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        voiceButton.addTarget(self, action: #selector(voiceTapped), for: .touchUpInside)
        voiceButton.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(voiceButton)

        sendButton.setTitle("发送", for: .normal)
        sendButton.setTitleColor(.white, for: .normal)
        sendButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        sendButton.backgroundColor = UIColor(red: 1.0, green: 0.231, blue: 0.306, alpha: 1)
        sendButton.layer.cornerRadius = 8
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(sendButton)

        NSLayoutConstraint.activate([
            inputField.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 14),
            inputField.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 10),
            inputField.heightAnchor.constraint(equalToConstant: 38),
            voiceButton.leadingAnchor.constraint(equalTo: inputField.trailingAnchor, constant: 10),
            voiceButton.centerYAnchor.constraint(equalTo: inputField.centerYAnchor),
            voiceButton.widthAnchor.constraint(equalToConstant: 42),
            sendButton.leadingAnchor.constraint(equalTo: voiceButton.trailingAnchor, constant: 10),
            sendButton.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -14),
            sendButton.centerYAnchor.constraint(equalTo: inputField.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 58),
            sendButton.heightAnchor.constraint(equalTo: inputField.heightAnchor),
        ])
    }

    private func applyInitialZoom() {
        let bounds = scrollView.bounds.size
        guard bounds.width > 1, bounds.height > 1 else { return }
        let fit = min(bounds.width / WorkBuddyWeb.canvas.width,
                      bounds.height / WorkBuddyWeb.canvas.height)
        scrollView.minimumZoomScale = max(0.15, min(fit, 0.5))
        scrollView.maximumZoomScale = 2.0
        if !didSetInitialZoom {
            didSetInitialZoom = true
            scrollView.zoomScale = fit
        } else if scrollView.zoomScale < scrollView.minimumZoomScale {
            scrollView.zoomScale = scrollView.minimumZoomScale
        }
    }

    // MARK: - 事件

    private func wireWeb() {
        webStatusToken = web.addStatusListener { [weak self] text in
            self?.statusLabel.text = text
        }
        web.onNavigate = { [weak self] url in
            guard let self, let parsed = URL(string: url) else { return }
            self.statusLabel.text = parsed.host ?? ""
        }
    }

    /// 语音识别结果先落到输入框，让用户改完再发（车里说话常有识别偏差）。
    private func takeOverVoice() {
        let voice = WorkBuddyVoice.shared
        previousFinal = voice.onFinal
        previousPartial = voice.onPartial
        previousListening = voice.onListeningChanged
        previousError = voice.onError

        voice.onPartial = { [weak self] text in
            self?.inputField.text = text
            self?.voiceButton.setTitle("停止", for: .normal)
        }
        voice.onFinal = { [weak self] text in
            guard let self else { return }
            self.inputField.text = text
            self.voiceButton.setTitle("语音", for: .normal)
            self.statusLabel.text = "识别完成，点发送或直接改字"
        }
        voice.onListeningChanged = { [weak self] listening in
            self?.voiceButton.setTitle(listening ? "停止" : "语音", for: .normal)
        }
        voice.onError = { [weak self] message in
            self?.statusLabel.text = message
            self?.voiceButton.setTitle("语音", for: .normal)
        }
    }

    private func restoreVoice() {
        let voice = WorkBuddyVoice.shared
        if let previousFinal { voice.onFinal = previousFinal }
        if let previousPartial { voice.onPartial = previousPartial }
        if let previousListening { voice.onListeningChanged = previousListening }
        if let previousError { voice.onError = previousError }
    }

    @objc private func closeTapped() {
        WorkBuddyVoice.shared.stop()
        dismiss(animated: true)
    }

    @objc private func reloadTapped() {
        web.reload()
    }

    @objc private func castTapped() {
        AppScreenHost.shared.openWorkBuddy()
        statusLabel.text = "已投到仪表"
    }

    @objc private func voiceTapped() {
        let voice = WorkBuddyVoice.shared
        if voice.isListening {
            voice.stop()
        } else {
            inputField.text = ""
            statusLabel.text = "正在听…"
            voice.start()
        }
    }

    @objc private func sendTapped() {
        submitInput()
    }

    private func submitInput() {
        let text = (inputField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        view.endEditing(true)
        inputField.text = ""
        statusLabel.text = "已发送"
        web.send(text, autoSend: true) { [weak self] ok in
            if !ok { self?.statusLabel.text = "没找到网页输入框，请先等页面加载完" }
        }
        // 仪表同步切到 WorkBuddy 页，让用户看到发送结果。
        AppScreenHost.shared.openWorkBuddy()
    }
}

// MARK: - UIScrollViewDelegate

extension WorkBuddyWebController: UIScrollViewDelegate {

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        web.webView
    }
}

// MARK: - UITextFieldDelegate

extension WorkBuddyWebController: UITextFieldDelegate {

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        submitInput()
        return true
    }
}
