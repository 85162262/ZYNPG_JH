import AVKit
import CoreBluetooth
import CoreLocation
import Network
import NetworkExtension
import UIKit

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private static let defaultZeehoAddress = LANSimulator.defaultZeehoAddress

    /// 实际推流目标：默认实车 `192.168.0.1`；打开「局域网投屏模拟器」后指向 PC。
    private var zeehoTargetAddress: String { LANSimulator.targetAddress }

    private let receiver = NativeReceiver()
    private let sameDevice = SameDeviceProbe()
    private let keepAlive = BackgroundKeepAlive()
    private let obdManager = ZeehoOBDBleManager.shared
    private lazy var obdSnapshot = obdManager.currentSnapshot()
    private let btAutoStartManager = VehicleBluetoothAutoStartManager.shared
    private let audioRouteManager = AudioRouteManager()
    private let navAudioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 34, height: 34))
        picker.prioritizesVideoDevices = false
        picker.tintColor = .label
        picker.activeTintColor = .systemBlue
        return picker
    }()
    private let settingsAudioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 34, height: 34))
        picker.prioritizesVideoDevices = false
        picker.tintColor = .label
        picker.activeTintColor = .systemBlue
        return picker
    }()
    private var ultraProbeReport = CarPlayUltraProbeReport(altScreenEnabled: true)

    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let openNetworkSwitch = UISwitch()
    private let passwordStatus = StatusLabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }

    // Hero status UI
    private let heroBanner = HeroVideoBannerView()
    private let statusLabel = UILabel()
    private let modeBadgeContainer = UIView()
    private let modeBadgeLabel = UILabel()

    // 4-step live connection stepper
    private let stepsCard = UIView()
    private let stepsProgressBadge = UILabel()
    private let stepViews: [ConnectionStepView] = [
        ConnectionStepView(index: 1, title: "Wi-Fi"),
        ConnectionStepView(index: 2, title: "MFi 认证"),
        ConnectionStepView(index: 3, title: "CarPlay"),
        ConnectionStepView(index: 4, title: "仪表推流")
    ]
    private let stepConnectors: [UIView] = (0..<3).map { _ in UIView() }

    // 3 compact live status tiles (Wi-Fi / Zeeho / OBD)
    private let statusTilesStack = UIStackView()
    private let wifiTileDot = UIView()
    private let wifiTileValue = UILabel()
    private let zeehoTileDot = UIView()
    private let zeehoTileValue = UILabel()
    private let obdTileDot = UIView()
    private let obdTileValue = UILabel()
    private var zeehoStatusText = ""
    private func updateZeehoStatus(_ message: String) {
        zeehoStatusText = message
        refreshZeehoTile()
    }

    // Remote control pad (visible only while CarPlay video is streaming)
    private let controlCard = UIView()
    private var ultraToggleButton: UIButton?

    // Bottom thumb-friendly action buttons
    private let startButton = UIButton(type: .system)
    private let scanWiFiButton = UIButton(type: .system)
    private let reconnectWiFiButton = UIButton(type: .system)
    private let keyConfigButton = UIButton(type: .system)
    private let marketButton = UIButton(type: .system)
    private let quickActions = UIStackView()
    private let versionFooterLabel = UILabel()
    private var statusTileCards: [UIView] = []

    // Settings controls
    private let frameRateControl = ChoiceMenu(items: ReceiverConfiguration.zeehoFPSOptions.map { "\($0) FPS" })
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    private let ultraModeControl = ChoiceMenu(items: ReceiverConfiguration.UltraDisplayMode.allCases.map(\.title))
    private var keyMapConfig = ZeehoKeyMapConfig.load()
    private let autoStopControl = ChoiceMenu(items: ReceiverConfiguration.DisconnectAutoStop.allCases.map(\.title))
    private let stopNavigationOnExitSwitch = UISwitch()
    private let btAutoStartSwitch = UISwitch()
    private let showAllAutoWakeBleSwitch = UISwitch()
    private let altScreenSwitch = UISwitch()
    private let showAllBleSwitch = UISwitch()
    // 局域网投屏模拟器（调试用，默认关闭）
    private let lanSimulatorSwitch = UISwitch()
    /// 模拟器页里的开关与设置首页的不是同一个实例：同一个控件被两个页面共用时，
    /// 页面切换会把控件从旧 cell 里摘走，容易在入场动画里卡住。
    private let simulatorPageSwitch = UISwitch()
    private let simulatorStatus = StatusLabel()

    private weak var settingsNavigation: UINavigationController?
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var idleNetworkPollTimer: DispatchSourceTimer?
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private var detectedCurrentSSID: String?
    private var lastObservedWiFiIP: String?
    private var hotspotEntitlementUnavailable = false
    private var disconnectWatchdog: DispatchSourceTimer?
    private var wifiDisconnectedSince: TimeInterval?
    private var autoStopBadgeText: String?
    private var stoppingGracefully = false
    private var pendingAutoStartReason: String?
    private var lastAutoWakeTimeoutAt: TimeInterval?
    private var lastAutoWakeTriggerReason: String?
    private var autoStartBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private var probeStep: SameDeviceProbe.Step = .idle
    private var zeehoPhase: ZeehoStreamPhase = .idle
    private var failedAtStepIndex: Int?
    private var failureBadgeText: String?
    private let logView = UITextView()
    /// 应用市场按应用分类的调试日志（市场 / 红果 / WorkBuddy / 按键）。
    private let appLogView = UITextView()
    private var appLogFilterIndex = 0

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static func formattedBuildStamp() -> String {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1.0.0"
        let buildVersion = (info?["CFBundleVersion"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1"
        var buildTime = (info?["ZYNPGBuildTimestamp"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if buildTime.isEmpty || buildTime.hasPrefix("$(") {
            if let executableURL = Bundle.main.executableURL,
               let attrs = try? FileManager.default.attributesOfItem(atPath: executableURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "yyyy-MM-dd HH:mm:ss"
                buildTime = df.string(from: modDate)
            }
        }
        if buildTime.isEmpty {
            return "v\(shortVersion) (\(buildVersion))"
        }
        return "v\(shortVersion) (\(buildVersion)) · 构建于 \(buildTime)"
    }

    private var hasAppeared = false
    private var pendingLogRefresh = false
    private var receivedVideo = false
    private var identity: AccessoryIdentity?
    private var identitySourceLabel = "未载入"
    private var running = false
    private var restartingAutomatically = false
    private var lines: [String] = []

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        heroBanner.resume()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard hasAppeared else {
            hasAppeared = true
            return
        }
        if !running && !waitingForNetwork { updateIdleSummary() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        heroBanner.pause()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "ZYNPG_JH"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: navAudioRoutePicker)
        navigationItem.leftBarButtonItem?.accessibilityLabel = "切换音频输出"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "gearshape"),
            style: .plain,
            target: self,
            action: #selector(toggleSettings)
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = "设置"
        audioRouteManager.startMonitoring()
        locationManager.delegate = self

        let boundPreset = WiFiPresetStore.lastBound() ?? WiFiPresetStore.selected()
        ssidField.text = boundPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        openNetworkSwitch.isOn = boundPreset?.isOpen ?? false

        configureSettingsControls()
        buildMainLayout()
        wireCallbacks()
        AppDebugLog.shared.onChange = { [weak self] in
            guard let self, self.appLogView.window != nil else { return }
            self.refreshAppLogView()
        }

        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
                self.applyAppearance()
            }
        }
        applyAppearance()

        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshDetectedSSIDSilently()
                self?.refreshNetworkSummary()
                self?.evaluateDisconnectWatchdog()
            }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "local.zynpg.jh.wifiPath"))
        startIdleNetworkPoller()

        updateIdleSummary()
        setStatus("初始化…", badge: "载入证书与配置", tint: .systemOrange, symbol: "hourglass", pulsing: true)
        startButton.isEnabled = false
        loadInitialStateAsync(initialSSID: ssidField.text ?? "")

        #if targetEnvironment(simulator)
        log("模拟器无法验证 CoreAccessories 真机能力")
        #else
        log("正在 iPhone/iPad 真机上运行 ZYNPG_JH（无本机画面渲染）")
        #endif

        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        stopIdleNetworkPoller()
        stopDisconnectWatchdog()
        heroBanner.stop()
        audioRouteManager.stopMonitoring()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
        AppDebugLog.shared.onChange = nil
    }

    private func buildMainLayout() {
        // 1. Hero status section with single-play GMAN animation banner
        heroBanner.translatesAutoresizingMaskIntoConstraints = false
        heroBanner.heightAnchor.constraint(equalToConstant: 164).isActive = true

        statusLabel.font = .systemFont(ofSize: 24, weight: .bold)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8

        modeBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        modeBadgeContainer.layer.cornerRadius = 13
        modeBadgeContainer.layer.cornerCurve = .continuous
        modeBadgeContainer.layer.borderWidth = 1.0 / UIScreen.main.scale

        modeBadgeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        modeBadgeLabel.textAlignment = .center
        modeBadgeLabel.numberOfLines = 1
        modeBadgeLabel.lineBreakMode = .byTruncatingTail
        modeBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        modeBadgeContainer.addSubview(modeBadgeLabel)
        NSLayoutConstraint.activate([
            modeBadgeLabel.topAnchor.constraint(equalTo: modeBadgeContainer.topAnchor, constant: 5),
            modeBadgeLabel.bottomAnchor.constraint(equalTo: modeBadgeContainer.bottomAnchor, constant: -5),
            modeBadgeLabel.leadingAnchor.constraint(equalTo: modeBadgeContainer.leadingAnchor, constant: 13),
            modeBadgeLabel.trailingAnchor.constraint(equalTo: modeBadgeContainer.trailingAnchor, constant: -13)
        ])

        let heroStack = UIStackView(arrangedSubviews: [heroBanner, statusLabel, modeBadgeContainer])
        heroStack.axis = .vertical
        heroStack.alignment = .center
        heroStack.spacing = 8
        heroStack.setCustomSpacing(14, after: heroBanner)
        heroBanner.widthAnchor.constraint(equalTo: heroStack.widthAnchor).isActive = true

        // 2. Live 4-step connection stepper card
        configureStepsCard()

        // 3. 3-column live status tiles (Wi-Fi / Zeeho / OBD)
        configureStatusTiles()

        // 4. CarPlay & Ultra remote control card (shown only when streaming)
        configureControlCard()
        controlCard.isHidden = true

        // 5. Primary & secondary thumb actions
        startButton.heightAnchor.constraint(equalToConstant: 52).isActive = true
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)

        let pillFont = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        let pillInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        let symConfig = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)

        var scanConfig = UIButton.Configuration.tinted()
        scanConfig.title = "扫码绑车"
        scanConfig.image = UIImage(systemName: "qrcode.viewfinder", withConfiguration: symConfig)
        scanConfig.imagePadding = 5
        scanConfig.cornerStyle = .capsule
        scanConfig.contentInsets = pillInsets
        scanConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0; out.font = pillFont; return out
        }
        scanWiFiButton.configuration = scanConfig
        scanWiFiButton.addTarget(self, action: #selector(presentWiFiQRScanner), for: .touchUpInside)

        var reconnectConfig = UIButton.Configuration.tinted()
        reconnectConfig.title = "连接热点"
        reconnectConfig.image = UIImage(systemName: "wifi", withConfiguration: symConfig)
        reconnectConfig.imagePadding = 5
        reconnectConfig.cornerStyle = .capsule
        reconnectConfig.contentInsets = pillInsets
        reconnectConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0; out.font = pillFont; return out
        }
        reconnectWiFiButton.configuration = reconnectConfig
        reconnectWiFiButton.addTarget(self, action: #selector(connectLastBoundWiFi), for: .touchUpInside)

        var keyConfig = UIButton.Configuration.tinted()
        keyConfig.title = "把件按键"
        keyConfig.image = UIImage(systemName: "gamecontroller.fill", withConfiguration: symConfig)
        keyConfig.imagePadding = 5
        keyConfig.cornerStyle = .capsule
        keyConfig.contentInsets = pillInsets
        keyConfig.baseBackgroundColor = .systemOrange
        keyConfig.baseForegroundColor = .systemOrange
        keyConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0; out.font = pillFont; return out
        }
        keyConfigButton.configuration = keyConfig
        keyConfigButton.addTarget(self, action: #selector(openHandlebarKeyConfig), for: .touchUpInside)

        var marketConfig = UIButton.Configuration.tinted()
        marketConfig.title = "应用市场"
        marketConfig.image = UIImage(systemName: "square.grid.2x2.fill", withConfiguration: symConfig)
        marketConfig.imagePadding = 5
        marketConfig.cornerStyle = .capsule
        marketConfig.contentInsets = pillInsets
        marketConfig.baseBackgroundColor = .systemRed
        marketConfig.baseForegroundColor = .systemRed
        marketConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0; out.font = pillFont; return out
        }
        marketButton.configuration = marketConfig
        marketButton.addTarget(self, action: #selector(openAppMarket), for: .touchUpInside)

        quickActions.addArrangedSubview(scanWiFiButton)
        quickActions.addArrangedSubview(reconnectWiFiButton)
        quickActions.addArrangedSubview(keyConfigButton)
        quickActions.addArrangedSubview(marketButton)
        quickActions.axis = .horizontal
        quickActions.distribution = .fillEqually
        quickActions.spacing = 10
        quickActions.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let actionStack = UIStackView(arrangedSubviews: [startButton, quickActions])
        actionStack.axis = .vertical
        actionStack.spacing = 10

        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground
        logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 360).isActive = true

        versionFooterLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        versionFooterLabel.textColor = .tertiaryLabel
        versionFooterLabel.textAlignment = .center
        versionFooterLabel.numberOfLines = 1
        versionFooterLabel.adjustsFontSizeToFitWidth = true
        versionFooterLabel.minimumScaleFactor = 0.8
        versionFooterLabel.text = Self.formattedBuildStamp()
        versionFooterLabel.translatesAutoresizingMaskIntoConstraints = false
        versionFooterLabel.setContentHuggingPriority(.required, for: .vertical)
        versionFooterLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        let mainStack = UIStackView(arrangedSubviews: [heroStack, stepsCard, statusTilesStack, controlCard, actionStack])
        mainStack.axis = .vertical
        mainStack.spacing = 16
        mainStack.setCustomSpacing(20, after: heroStack)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        view.addSubview(scroll)
        view.addSubview(versionFooterLabel)
        scroll.addSubview(mainStack)

        let preferredWidth = mainStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -36)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: versionFooterLabel.topAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            versionFooterLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 18),
            versionFooterLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -18),
            versionFooterLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            mainStack.topAnchor.constraint(greaterThanOrEqualTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            mainStack.bottomAnchor.constraint(lessThanOrEqualTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            mainStack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor).withPriority(.defaultLow),
            mainStack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth,
            mainStack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -36),
            mainStack.widthAnchor.constraint(lessThanOrEqualToConstant: 520)
        ])
    }

    private func configureStepsCard() {
        stepsCard.backgroundColor = .secondarySystemGroupedBackground
        stepsCard.layer.cornerRadius = 20
        stepsCard.layer.cornerCurve = .continuous
        stepsCard.layer.borderWidth = 1.0 / UIScreen.main.scale

        let headerTitle = UILabel()
        headerTitle.text = "连接步骤"
        headerTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        headerTitle.textColor = .secondaryLabel

        stepsProgressBadge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
        stepsProgressBadge.textAlignment = .right

        let headerRow = UIStackView(arrangedSubviews: [headerTitle, stepsProgressBadge])
        headerRow.axis = .horizontal
        headerRow.alignment = .center

        let stepperRow = UIStackView()
        stepperRow.axis = .horizontal
        stepperRow.alignment = .center
        stepperRow.spacing = 0

        for index in stepViews.indices {
            let step = stepViews[index]
            stepperRow.addArrangedSubview(step)
            if index < stepConnectors.count {
                let connectorWrap = UIView()
                connectorWrap.translatesAutoresizingMaskIntoConstraints = false
                let bar = stepConnectors[index]
                bar.translatesAutoresizingMaskIntoConstraints = false
                bar.layer.cornerRadius = 1
                bar.backgroundColor = .separator
                connectorWrap.addSubview(bar)
                NSLayoutConstraint.activate([
                    connectorWrap.heightAnchor.constraint(equalToConstant: 28),
                    bar.leadingAnchor.constraint(equalTo: connectorWrap.leadingAnchor, constant: 2),
                    bar.trailingAnchor.constraint(equalTo: connectorWrap.trailingAnchor, constant: -2),
                    bar.centerYAnchor.constraint(equalTo: connectorWrap.topAnchor, constant: 14),
                    bar.heightAnchor.constraint(equalToConstant: 2)
                ])
                stepperRow.addArrangedSubview(connectorWrap)
            }
        }

        // Equal width for step columns, equal flexible width for connectors
        for i in 1..<stepViews.count {
            stepViews[i].widthAnchor.constraint(equalTo: stepViews[0].widthAnchor).isActive = true
        }
        for i in 1..<stepConnectors.count {
            stepConnectors[i].superview!.widthAnchor.constraint(equalTo: stepConnectors[0].superview!.widthAnchor).isActive = true
        }
        stepViews[0].widthAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true

        let containerStack = UIStackView(arrangedSubviews: [headerRow, stepperRow])
        containerStack.axis = .vertical
        containerStack.spacing = 12
        containerStack.translatesAutoresizingMaskIntoConstraints = false
        stepsCard.addSubview(containerStack)
        NSLayoutConstraint.activate([
            containerStack.topAnchor.constraint(equalTo: stepsCard.topAnchor, constant: 14),
            containerStack.bottomAnchor.constraint(equalTo: stepsCard.bottomAnchor, constant: -14),
            containerStack.leadingAnchor.constraint(equalTo: stepsCard.leadingAnchor, constant: 16),
            containerStack.trailingAnchor.constraint(equalTo: stepsCard.trailingAnchor, constant: -16)
        ])
    }

    private func configureStatusTiles() {
        statusTilesStack.axis = .horizontal
        statusTilesStack.distribution = .fillEqually
        statusTilesStack.spacing = 10

        let wifiTile = makeStatusTile(
            symbol: "wifi",
            tint: .systemBlue,
            title: "Wi-Fi",
            dot: wifiTileDot,
            valueLabel: wifiTileValue,
            action: #selector(openWiFiSettings)
        )
        let zeehoTile = makeStatusTile(
            symbol: "gauge.with.dots.needle.67percent",
            tint: .systemIndigo,
            title: "极核仪表",
            dot: zeehoTileDot,
            valueLabel: zeehoTileValue,
            action: #selector(toggleSettings)
        )
        let obdTile = makeStatusTile(
            symbol: "dot.radiowaves.left.and.right",
            tint: .systemTeal,
            title: "OBD 蓝牙",
            dot: obdTileDot,
            valueLabel: obdTileValue,
            action: #selector(openOBDSettings)
        )

        statusTilesStack.addArrangedSubview(wifiTile)
        statusTilesStack.addArrangedSubview(zeehoTile)
        statusTilesStack.addArrangedSubview(obdTile)
        statusTileCards = [wifiTile, zeehoTile, obdTile]
    }

    private func makeStatusTile(symbol: String, tint: UIColor, title: String,
                                dot: UIView, valueLabel: UILabel, action: Selector) -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1.0 / UIScreen.main.scale
        card.heightAnchor.constraint(equalToConstant: 82).isActive = true
        card.isUserInteractionEnabled = true
        card.addGestureRecognizer(UITapGestureRecognizer(target: self, action: action))

        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = tint
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true

        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let topRow = UIStackView(arrangedSubviews: [icon, UIView(), dot])
        topRow.axis = .horizontal
        topRow.alignment = .center

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .secondaryLabel

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        valueLabel.textColor = .label
        valueLabel.numberOfLines = 1
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.78

        let stack = UIStackView(arrangedSubviews: [topRow, titleLabel, valueLabel])
        stack.axis = .vertical
        stack.spacing = 4
        stack.setCustomSpacing(8, after: topRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12)
        ])
        return card
    }

    @objc private func openWiFiSettings() {
        revealSettings(wifi: true)
    }

    private func configureControlCard() {
        controlCard.backgroundColor = .secondarySystemGroupedBackground
        controlCard.layer.cornerRadius = 20
        controlCard.layer.cornerCurve = .continuous
        controlCard.layer.borderWidth = 1.0 / UIScreen.main.scale

        let ultraButton = makeControlButton(.toggleUltraCluster, label: "Ultra 仪表")
        ultraToggleButton = ultraButton
        let topRow = UIStackView(arrangedSubviews: [
            makeControlButton(.home, label: "主页"),
            makeControlButton(.back, label: "返回"),
            makeControlButton(.siri, label: "Siri"),
            ultraButton
        ])
        topRow.axis = .horizontal
        topRow.distribution = .fillEqually
        topRow.spacing = 10

        let bottomRow = UIStackView(arrangedSubviews: [
            makeControlButton(.previous, label: "上一曲"),
            makeControlButton(.playPause, label: "播放"),
            makeControlButton(.next, label: "下一曲"),
            makeControlButton(.hookSwitch, label: "通话")
        ])
        bottomRow.axis = .horizontal
        bottomRow.distribution = .fillEqually
        bottomRow.spacing = 10

        let grid = UIStackView(arrangedSubviews: [topRow, bottomRow])
        grid.axis = .vertical
        grid.spacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false
        controlCard.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: controlCard.topAnchor, constant: 14),
            grid.bottomAnchor.constraint(equalTo: controlCard.bottomAnchor, constant: -14),
            grid.leadingAnchor.constraint(equalTo: controlCard.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: controlCard.trailingAnchor, constant: -14)
        ])
    }

    private func wireCallbacks() {
        receiver.setTelemetryProvider { [obdManager = self.obdManager] in
            obdManager.currentConnectionSummary()
        }
        receiver.setAudioRouteManager(audioRouteManager)
        receiver.onPresentSystemAudioPicker = { [weak self] in
            self?.presentSystemAudioPickerIfForeground() ?? false
        }
        receiver.onLog = { [weak self] in self?.log($0) }
        // 应用市场的日志（含红果核心启动/缺库原因）也进同一份日志，方便上机排查。
        AppScreenHost.shared.onLog = { [weak self] in self?.log($0) }
        AppScreenHost.shared.onActiveChange = { [weak self] active in
            self?.log(active ? "应用市场：已接管仪表画面" : "应用市场：已退出，回到仪表")
        }
        receiver.onUltraProbeUpdate = { [weak self] report in
            guard let self else { return }
            self.ultraProbeReport = report
            if self.settingsNavigation?.topViewController?.title == "副屏协议状态" {
                (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
            } else {
                (self.settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
            }
        }
        receiver.onUltraDisplayModeToggled = { [weak self] mode in
            guard let self else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "ultraDisplayMode")
            self.ultraModeControl.selectedSegmentIndex = mode.rawValue
            self.refreshUltraControlAppearance()
            self.reloadVisibleSettings()
        }
        obdManager.onLog = { [weak self] in self?.log($0) }
        obdManager.onSnapshotChanged = { [weak self] snapshot in
            guard let self else { return }
            let previous = self.obdSnapshot
            self.obdSnapshot = snapshot
            self.refreshOBDSummary()
            guard let page = self.settingsNavigation?.topViewController as? SettingsPageController else { return }
            if page.title == "OBD 蓝牙设备" {
                let structuralChanged = previous.connectionState != snapshot.connectionState
                    || previous.isScanning != snapshot.isScanning
                    || previous.bluetoothState != snapshot.bluetoothState
                    || previous.showAllDevices != snapshot.showAllDevices
                    || previous.boundUUID != snapshot.boundUUID
                    || previous.discovered.map(\.id) != snapshot.discovered.map(\.id)
                if structuralChanged {
                    page.reload()
                } else {
                    page.refreshDetails()
                }
            } else if page.title == "设置" || page.title == "车机蓝牙自动唤醒" {
                page.refreshDetails()
            }
        }
        btAutoStartManager.onLog = { [weak self] in self?.log($0) }
        btAutoStartManager.onSnapshotChanged = { [weak self] snapshot in
            guard let self else { return }
            self.btAutoStartSwitch.isOn = snapshot.enabled
            guard let page = self.settingsNavigation?.topViewController as? SettingsPageController else { return }
            if page.title == "车机蓝牙自动唤醒" {
                page.reload()
            } else if page.title == "设置" {
                page.refreshDetails()
            }
        }
        AppAutoStartCoordinator.shared.attach(
            onStart: { [weak self] reason in
                self?.handleAutoStartTrigger(reason: reason)
            },
            onStop: { [weak self] reason in
                self?.handleExternalStop(reason: reason)
            }
        )
        receiver.onControlConnected = { [weak self] in
            guard let self, !LANSimulator.isActive else { return }
            self.sameDevice.didConnectControl()
        }
        receiver.onVideoStarted = { [weak self] in
            guard let self, self.running, !self.receivedVideo else { return }
            self.receivedVideo = true
            self.endAutoStartBackgroundTask()
            self.networkStartupTask?.cancel()
            self.networkStartupTask = nil
            self.applyUIState(animated: true)
            self.log("CarPlay 视频流已直连转发至极核推流引擎")
        }
        receiver.onZeehoState = { [weak self] message in
            guard let self, self.running else { return }
            self.updateZeehoStatus(message)
        }
        receiver.onZeehoPhase = { [weak self] phase in
            guard let self else { return }
            self.zeehoPhase = phase
            self.refreshZeehoTile()
            self.refreshConnectionSteps()
            self.evaluateDisconnectWatchdog()
            if self.running {
                self.applyUIState(animated: true)
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        audioRouteManager.onLog = { [weak self] in self?.log($0) }
        audioRouteManager.onSnapshotChanged = { [weak self] _ in
            guard let self, let page = self.settingsNavigation?.topViewController as? SettingsPageController else { return }
            if page.title == "音乐播放通道" {
                page.reload()
            } else if page.title == "设置" {
                page.refreshDetails()
            }
        }
        receiver.onFailure = { [weak self] in
            guard let self, !LANSimulator.isActive else { return }
            let failedIdx = self.probeStep.rawValue >= SameDeviceProbe.Step.identified.rawValue ? 2 : 1
            self.stop(preserveFailure: true)
            self.failedAtStepIndex = failedIdx
            self.failureBadgeText = "监听失败"
            self.refreshConnectionSteps()
            self.setStatus("启动失败", badge: "监听端口异常", tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
        }
        sameDevice.onStep = { [weak self] step in
            guard let self, self.running else { return }
            self.probeStep = step
            self.refreshConnectionSteps()
            if !self.receivedVideo {
                self.applyUIState(animated: false)
            }
        }
        sameDevice.onStage = { [weak self] _ in
            guard let self, self.running, !self.receivedVideo else { return }
            self.refreshConnectionSteps()
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            guard let self, !LANSimulator.isActive else { return }
            let failedIdx = self.probeStep.rawValue >= SameDeviceProbe.Step.identified.rawValue ? 2 : 1
            self.stop(preserveFailure: true)
            self.failedAtStepIndex = failedIdx
            self.failureBadgeText = message
            self.refreshConnectionSteps()
            self.setStatus("连接未完成", badge: message, tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
        }
    }

    // MARK: - Unified UI State & Status

    private func setStatus(_ title: String, badge: String? = nil, tint: UIColor, symbol: String, pulsing: Bool) {
        statusLabel.text = title
        if let badge {
            modeBadgeLabel.text = badge
            modeBadgeLabel.textColor = tint
            modeBadgeContainer.backgroundColor = tint.withAlphaComponent(0.10)
            modeBadgeContainer.layer.borderColor = tint.withAlphaComponent(0.24).cgColor
        }
        heroBanner.setAccent(tint, pulsing: pulsing)
    }

    private func applyUIState(animated: Bool) {
        let updates = {
            if let failIdx = self.failedAtStepIndex, !self.running, !self.waitingForNetwork {
                self.setStatus(failIdx == 0 ? "热点未连接" : "连接未完成",
                               badge: self.failureBadgeText ?? "请检查连接或查看日志",
                               tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
                var config = UIButton.Configuration.filled()
                config.title = "重新连接"
                config.image = UIImage(systemName: "play.fill")
                config.imagePadding = 8
                config.cornerStyle = .capsule
                config.baseBackgroundColor = .systemBlue
                self.startButton.configuration = config
                self.startButton.isEnabled = self.identity != nil || LANSimulator.isActive
                self.quickActions.isHidden = false
                self.controlCard.isHidden = true
            } else if self.waitingForNetwork {
                self.setStatus("等待热点", badge: "正在接入极核 Wi-Fi", tint: .systemOrange, symbol: "wifi", pulsing: true)
                var config = UIButton.Configuration.filled()
                config.title = "取消等待"
                config.image = UIImage(systemName: "xmark")
                config.imagePadding = 8
                config.cornerStyle = .capsule
                config.baseBackgroundColor = .systemOrange
                self.startButton.configuration = config
                self.quickActions.isHidden = true
                self.controlCard.isHidden = true
            } else if self.running && (self.receivedVideo || self.zeehoPhase == .streaming) {
                if self.wifiDisconnectedSince != nil {
                    let badge = self.disconnectRemainingSeconds.map { "\($0) 秒后自动关闭 CarPlay" } ?? "等待重连（已关闭自动停止）"
                    self.setStatus("极核 Wi-Fi 已断开",
                                   badge: badge,
                                   tint: .systemOrange,
                                   symbol: "wifi.slash",
                                   pulsing: true)
                } else {
                    let badge = "\(self.selectedZeehoFPS) FPS · \(self.selectedUltraMode.title)"
                    self.setStatus(self.zeehoPhase == .streaming ? "正在投屏" : "画面已就绪",
                                   badge: badge,
                                   tint: .systemGreen,
                                   symbol: "checkmark.circle.fill",
                                   pulsing: false)
                }
                var config = UIButton.Configuration.filled()
                config.title = "停止投屏"
                config.image = UIImage(systemName: "stop.fill")
                config.imagePadding = 8
                config.cornerStyle = .capsule
                config.baseBackgroundColor = .systemRed
                self.startButton.configuration = config
                self.quickActions.isHidden = true
                self.controlCard.isHidden = false
            } else if self.running {
                if self.wifiDisconnectedSince != nil {
                    let badge = self.disconnectRemainingSeconds.map { "\($0) 秒后自动关闭 CarPlay" } ?? "等待重连（已关闭自动停止）"
                    self.setStatus("极核 Wi-Fi 已断开", badge: badge, tint: .systemOrange, symbol: "wifi.slash", pulsing: true)
                } else {
                    let phaseTitle: String
                    if LANSimulator.isActive {
                        phaseTitle = "直连 PC · 免绑定免认证"
                    } else {
                        switch self.probeStep {
                        case .idle, .linking: phaseTitle = "建立链路"
                        case .authenticated: phaseTitle = "认证通过"
                        case .identified: phaseTitle = "识别完成"
                        case .requestingCarPlay: phaseTitle = "启动 CarPlay"
                        case .controlConnected: phaseTitle = "协商画面"
                        }
                    }
                    self.setStatus("连接中", badge: phaseTitle, tint: .systemOrange, symbol: "dot.radiowaves.left.and.right", pulsing: true)
                }
                var config = UIButton.Configuration.filled()
                config.title = "停止连接"
                config.image = UIImage(systemName: "stop.fill")
                config.imagePadding = 8
                config.cornerStyle = .capsule
                config.baseBackgroundColor = .systemOrange
                self.startButton.configuration = config
                self.quickActions.isHidden = true
                self.controlCard.isHidden = true
            } else {
                if self.identity == nil && !LANSimulator.isActive {
                    self.setStatus("缺少证书", badge: "请在设置中导入 MFi 证书", tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
                } else if let autoStopBadge = self.autoStopBadgeText {
                    self.setStatus("已自动停止", badge: autoStopBadge, tint: .systemOrange, symbol: "wifi.slash", pulsing: false)
                } else {
                    self.setStatus("准备就绪", badge: "\(self.selectedZeehoFPS) FPS · \(self.selectedUltraMode.title)", tint: .systemBlue, symbol: "scooter", pulsing: false)
                }
                var config = UIButton.Configuration.filled()
                config.title = "开始投屏"
                config.image = UIImage(systemName: "play.fill")
                config.imagePadding = 8
                config.cornerStyle = .capsule
                config.baseBackgroundColor = .systemBlue
                self.startButton.configuration = config
                self.startButton.isEnabled = self.identity != nil || LANSimulator.isActive
                self.quickActions.isHidden = false
                self.controlCard.isHidden = true
            }
            self.refreshConnectionSteps()
        }

        // UIStackView 的 arrangedSubviews（quickActions / controlCard）在动画块里
        // 切换 isHidden 会产生半透明残影；投屏时这个函数被 probe/telemetry 回调
        // 高频触发，.beginFromCurrentState 让动画反复重启，隐藏的快捷按钮就叠在
        // 「停止投屏」下面。结构性显隐必须立即生效、不参与动画。
        UIView.performWithoutAnimation {
            updates()
            self.view.layoutIfNeeded()
        }
    }

    private func refreshConnectionSteps() {
        let simulator = LANSimulator.isActive
        if simulator {
            stepViews[0].setTitle("局域网")
            stepViews[1].setTitle("免绑定")
            stepViews[2].setTitle("免认证")
            stepViews[3].setTitle("投屏 PC")
        } else {
            stepViews[0].setTitle("Wi-Fi")
            stepViews[1].setTitle("MFi 认证")
            stepViews[2].setTitle("CarPlay")
            stepViews[3].setTitle("仪表推流")
        }
        let wifiDone = (currentStartupAddress != nil) && !(running && wifiDisconnectedSince != nil)
        let step1: ConnectionStepView.State = failedAtStepIndex == 0 ? .failed
            : (wifiDone ? .done : ((waitingForNetwork || (running && wifiDisconnectedSince != nil)) ? .active : .pending))
        let step2: ConnectionStepView.State = failedAtStepIndex == 1 ? .failed
            : (simulator ? .done
                : ((receivedVideo || probeStep.rawValue >= SameDeviceProbe.Step.identified.rawValue) ? .done
                    : (running ? .active : .pending)))
        let step3: ConnectionStepView.State = failedAtStepIndex == 2 ? .failed
            : (simulator ? .done
                : (receivedVideo ? .done
                    : ((running && probeStep.rawValue >= SameDeviceProbe.Step.requestingCarPlay.rawValue) ? .active : .pending)))
        let step4: ConnectionStepView.State = failedAtStepIndex == 3 ? .failed
            : (zeehoPhase == .streaming ? .done
                : ((running && zeehoPhase != .idle) ? .active : .pending))

        let states = [step1, step2, step3, step4]
        for (idx, state) in states.enumerated() {
            stepViews[idx].apply(state: state)
            if idx < stepConnectors.count {
                stepConnectors[idx].backgroundColor = (state == .done) ? .systemGreen : .separator
            }
        }

        let doneCount = states.filter { $0 == .done }.count
        if states.contains(.failed) {
            stepsProgressBadge.text = "异常"
            stepsProgressBadge.textColor = .systemRed
        } else if doneCount == states.count {
            stepsProgressBadge.text = "已完成"
            stepsProgressBadge.textColor = .systemGreen
        } else if running || waitingForNetwork {
            stepsProgressBadge.text = "\(doneCount)/4"
            stepsProgressBadge.textColor = .systemOrange
        } else {
            stepsProgressBadge.text = "\(doneCount)/4"
            stepsProgressBadge.textColor = .secondaryLabel
        }
    }

    private func refreshZeehoTile() {
        let dotColor: UIColor
        let text: String
        switch zeehoPhase {
        case .idle:
            dotColor = running ? .systemOrange : .tertiaryLabel
            text = "\(selectedZeehoFPS) FPS"
        case .connecting:
            dotColor = .systemOrange
            text = "连接中"
        case .connectedWaitingVideo:
            dotColor = .systemTeal
            text = "等待画面"
        case .streaming:
            dotColor = .systemGreen
            text = "推流中"
        case .retrying:
            dotColor = .systemOrange
            text = "重连中"
        }
        zeehoTileDot.backgroundColor = dotColor
        zeehoTileValue.text = text
        zeehoTileValue.textColor = zeehoPhase == .streaming ? .systemGreen
            : (zeehoPhase == .idle ? .secondaryLabel : dotColor)
    }

    private func refreshZeehoSummary() {
        let editable = !running && !waitingForNetwork
        scanWiFiButton.isEnabled = editable
        let hasLastBound = WiFiPresetStore.lastBound() != nil
        reconnectWiFiButton.isEnabled = editable && hasLastBound
        reconnectWiFiButton.isHidden = !hasLastBound
        if !running {
            updateZeehoStatus("\(selectedZeehoFPS) FPS · \(zeehoTargetAddress) · \(selectedUltraMode.title)")
            if failedAtStepIndex == nil && !waitingForNetwork {
                let badge = identity == nil ? "请在设置中导入 MFi 证书" : "\(selectedZeehoFPS) FPS · \(selectedUltraMode.title)"
                modeBadgeLabel.text = badge
            }
        }
        refreshZeehoTile()
        refreshOBDSummary()
        refreshUltraControlAppearance()
    }

    private func refreshOBDSummary() {
        let snap = obdSnapshot
        let now = Date().timeIntervalSince1970
        switch snap.connectionState {
        case .unbound:
            obdTileDot.backgroundColor = .tertiaryLabel
            obdTileValue.text = "未绑定"
            obdTileValue.textColor = .secondaryLabel
        case .scanning:
            obdTileDot.backgroundColor = .systemOrange
            obdTileValue.text = "扫描中"
            obdTileValue.textColor = .systemOrange
        case .connecting:
            obdTileDot.backgroundColor = .systemOrange
            obdTileValue.text = "连接中"
            obdTileValue.textColor = .systemOrange
        case .disconnected:
            obdTileDot.backgroundColor = snap.boundUUID == nil ? .tertiaryLabel : .systemOrange
            obdTileValue.text = snap.boundUUID == nil ? "未绑定" : "重连中"
            obdTileValue.textColor = snap.boundUUID == nil ? .secondaryLabel : .systemOrange
        case .connected:
            if snap.telemetry.isAnyFresh(at: now) {
                var parts: [String] = []
                if let soc = snap.telemetry.soc, snap.telemetry.isBatteryFresh(at: now) {
                    parts.append("\(Int(soc.rounded()))%")
                }
                if let speed = snap.telemetry.speedKmh, snap.telemetry.isMotorFresh(at: now) || snap.telemetry.isDashFresh(at: now) {
                    parts.append("\(Int(max(0, speed).rounded()))km/h")
                }
                obdTileDot.backgroundColor = .systemGreen
                obdTileValue.text = parts.isEmpty ? "已连接" : parts.joined(separator: " ")
                obdTileValue.textColor = .systemGreen
            } else {
                obdTileDot.backgroundColor = .systemTeal
                obdTileValue.text = "待数据"
                obdTileValue.textColor = .systemTeal
            }
        }
    }

    private func refreshUltraControlAppearance() {
        guard let button = ultraToggleButton else { return }
        let isCluster = selectedUltraMode == .fusionMap || selectedUltraMode == .fullCluster
        var config = button.configuration ?? UIButton.Configuration.tinted()
        config.title = isCluster ? "切回 CarPlay" : "融合仪表"
        config.baseBackgroundColor = isCluster ? .systemIndigo : .tintColor
        config.baseForegroundColor = isCluster ? .white : .tintColor
        button.configuration = isCluster ? {
            var filled = UIButton.Configuration.filled()
            filled.title = config.title
            filled.image = config.image
            filled.imagePlacement = config.imagePlacement
            filled.imagePadding = config.imagePadding
            filled.cornerStyle = config.cornerStyle
            filled.titleTextAttributesTransformer = config.titleTextAttributesTransformer
            filled.baseBackgroundColor = .systemIndigo
            filled.baseForegroundColor = .white
            return filled
        }() : {
            var tinted = UIButton.Configuration.tinted()
            tinted.title = config.title
            tinted.image = config.image
            tinted.imagePlacement = config.imagePlacement
            tinted.imagePadding = config.imagePadding
            tinted.cornerStyle = config.cornerStyle
            tinted.titleTextAttributesTransformer = config.titleTextAttributesTransformer
            return tinted
        }()
    }

    private var iconWidthMM: Int {
        ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
    }

    private var selectedZeehoFPS: Int {
        let index = frameRateControl.selectedSegmentIndex
        return ReceiverConfiguration.zeehoFPSOptions.indices.contains(index)
            ? ReceiverConfiguration.zeehoFPSOptions[index]
            : ZeehoOutput.defaultFPS
    }

    private var selectedUltraMode: ReceiverConfiguration.UltraDisplayMode {
        ReceiverConfiguration.UltraDisplayMode(rawValue: ultraModeControl.selectedSegmentIndex) ?? .overlayBar
    }

    private var selectedAutoStop: ReceiverConfiguration.DisconnectAutoStop {
        let all = ReceiverConfiguration.DisconnectAutoStop.allCases
        let idx = autoStopControl.selectedSegmentIndex
        return all.indices.contains(idx) ? all[idx] : .defaultOption
    }

    private var disconnectRemainingSeconds: Int? {
        guard running, let since = wifiDisconnectedSince, selectedAutoStop.rawValue > 0 else { return nil }
        return max(0, Int(ceil(Double(selectedAutoStop.rawValue) - (ProcessInfo.processInfo.systemUptime - since))))
    }

    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let fps = selectedZeehoFPS
        config.width = ZeehoOutput.width
        config.height = ZeehoOutput.height
        config.maxFPS = max(30, fps)
        config.zeehoFPS = fps
        config.videoCodec = .h264
        config.widthPhysicalMM = iconWidthMM
        config.zeehoAddress = zeehoTargetAddress
        config.zeehoKeyControlEnabled = true
        config.zeehoKeyMap = keyMapConfig
        config.ultraDisplayMode = selectedUltraMode
        config.altScreenEnabled = altScreenSwitch.isOn
        config.oemIconPNG = CarPlayInfo.defaultDashboardIconPNG()
        config.oemIconLabel = "极核仪表"
        let screen = view.window?.screen ?? UIScreen.main
        let orientation = view.window?.windowScene?.interfaceOrientation
        let rotation: Int
        switch orientation {
        case .landscapeLeft: rotation = 1
        case .portraitUpsideDown: rotation = 2
        case .landscapeRight: rotation = 3
        default: rotation = 0
        }
        config.zeehoPhoneInfo = ZeehoPhoneInfo(
            package: Bundle.main.bundleIdentifier ?? "ZYNPG_JH",
            versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
            model: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            width: Int(screen.bounds.width * screen.scale),
            height: Int(screen.bounds.height * screen.scale),
            rotation: rotation
        )
        log("画面计划：\(config.width)×\(config.height) @ \(config.maxFPS) FPS H.264（极核 \(fps) FPS 直通推流）")
    }

    @objc private func toggleSettings() { revealSettings() }

    private func handlebarKeyConfigPage() -> HandlebarKeyConfigViewController {
        let controller = HandlebarKeyConfigViewController(keyMap: keyMapConfig)
        controller.onKeyMapChanged = { [weak self] updated in
            guard let self else { return }
            self.keyMapConfig = updated
            self.receiver.updateKeyMap(updated)
            self.reloadVisibleSettings()
        }
        return controller
    }

    @objc private func openAppMarket() {
        view.endEditing(true)
        let host = AppScreenHost.shared
        if host.isActive {
            presentAppMarketAlert(message: "应用市场正在仪表上运行。\n把件只有上下键：↑↓ 选择，SET 确认，BACK 逐级返回，市场首页再按 BACK 回到仪表；再按一次 * 短按也能直接退出。")
            return
        }
        host.activate()
        let core = HongguoCoreBridge.shared
        let coreLine: String
        switch core.state {
        case .running(let port): coreLine = "红果核心已就绪（端口 \(port)）。"
        case .starting: coreLine = "红果核心正在启动，仪表上会自动继续。"
        default: coreLine = "红果核心：\(core.state.detail)。"
        }
        presentAppMarketAlert(message: "应用市场已投到仪表。\(coreLine)\n把件 * 键短按可随时开合市场（↑↓ 选择、SET 确认、BACK 返回）。\n红果短剧一个入口装下推荐、排行榜与历史观看（仪表左侧栏切换）；登录已并入刷剧：进推荐或点播放时仪表会自动弹出二维码，用手机红果 App 扫码即可，扫完自动接着播。")
    }

    private func presentAppMarketAlert(message: String) {
        let alert = UIAlertController(title: "应用市场", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "红果登录", style: .default) { [weak self] _ in
            self?.presentHongguoLogin()
        })
        alert.addAction(UIAlertAction(title: "WorkBuddy", style: .default) { [weak self] _ in
            self?.presentWorkBuddyPanel()
        })
        alert.addAction(UIAlertAction(title: "退出市场", style: .destructive) { _ in
            AppScreenHost.shared.deactivate()
        })
        alert.addAction(UIAlertAction(title: "留在仪表", style: .cancel))
        present(alert, animated: true)
    }

    // MARK: - WorkBuddy（网页版封装）

    /// WorkBuddy 现在是 workbuddy.cn/app 的 WebView 封装：网页负责渲染和业务，
    /// 这台手机负责登录与输入，仪表负责显示抓下来的画面。
    private func presentWorkBuddyPanel() {
        view.endEditing(true)
        let status = WorkBuddyWeb.shared.statusText
        let sheet = UIAlertController(
            title: "WorkBuddy 网页版",
            message: status.isEmpty ? "已加载 workbuddy.cn/app，画面同步投到仪表。" : status,
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: "打开网页（登录 / 输入）", style: .default) { [weak self] _ in
            self?.presentWorkBuddyWeb()
        })
        sheet.addAction(UIAlertAction(title: "语音输入", style: .default) { [weak self] _ in
            self?.presentWorkBuddyWeb(autoListen: true)
        })
        sheet.addAction(UIAlertAction(title: "直接发一条文字", style: .default) { [weak self] _ in
            self?.presentWorkBuddyTextCommand()
        })
        sheet.addAction(UIAlertAction(title: "重新加载网页", style: .default) { _ in
            WorkBuddyWeb.shared.reload()
            AppScreenHost.shared.openWorkBuddy()
        })
        sheet.addAction(UIAlertAction(title: "清除网页登录", style: .destructive) { [weak self] _ in
            WorkBuddyWeb.shared.reset()
            self?.presentAppMarketNotice(title: "已清除",
                                         message: "网页数据（含登录态）已清除，下次打开需要重新登录。")
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    /// 打开手机端网页窗口，并把仪表切到 WorkBuddy 投屏页。
    private func presentWorkBuddyWeb(autoListen: Bool = false) {
        view.endEditing(true)
        WorkBuddyWeb.shared.start()
        AppScreenHost.shared.openWorkBuddy()
        let controller = WorkBuddyWebController()
        controller.autoListenOnAppear = autoListen
        controller.modalPresentationStyle = .fullScreen
        present(controller, animated: true)
    }

    private func presentWorkBuddyBind() {
        let host = WorkBuddyHost.shared
        let alert = UIAlertController(title: "绑定 WorkBuddy 账号",
                                      message: "账号与令牌只存在本机 Keychain，不经过任何中转服务。",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "账号（手机号 / 邮箱）"
            field.text = host.account?.account
            field.autocapitalizationType = .none
        }
        alert.addTextField { field in
            field.placeholder = "访问令牌 / API Key"
            field.isSecureTextEntry = true
            field.text = host.account?.token
        }
        alert.addTextField { field in
            field.placeholder = "昵称（可选，显示在仪表上）"
            field.text = host.account?.nickname
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            let fields = alert?.textFields ?? []
            let name = fields.count > 0 ? (fields[0].text ?? "") : ""
            let token = fields.count > 1 ? (fields[1].text ?? "") : ""
            let nickname = fields.count > 2 ? (fields[2].text ?? "") : ""
            if let error = WorkBuddyHost.shared.bind(account: name, token: token, nickname: nickname) {
                self?.presentAppMarketNotice(title: "绑定失败", message: error)
            } else {
                self?.presentAppMarketNotice(title: "已绑定", message: "仪表 WorkBuddy 页会显示登录账号")
            }
        })
        present(alert, animated: true)
    }

    private func presentWorkBuddyGateway() {
        let host = WorkBuddyHost.shared
        let alert = UIAlertController(title: "AI 网关",
                                      message: "OpenAI 兼容接口，填 https 地址；留空则只执行本机指令。",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "https://api.example.com/v1"
            field.text = host.account?.gateway
            field.keyboardType = .URL
            field.autocapitalizationType = .none
        }
        alert.addTextField { field in
            field.placeholder = "模型名，例如 gpt-4o-mini"
            field.text = host.account?.model
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            let fields = alert?.textFields ?? []
            let url = fields.count > 0 ? (fields[0].text ?? "") : ""
            let model = fields.count > 1 ? (fields[1].text ?? "") : ""
            if let error = WorkBuddyHost.shared.updateGateway(url, model: model) {
                self?.presentAppMarketNotice(title: "保存失败", message: error)
            } else {
                self?.presentAppMarketNotice(title: "已保存", message: url.isEmpty ? "已关闭 AI 问答" : "语音长句会转给该网关")
            }
        })
        present(alert, animated: true)
    }

    private func presentWorkBuddyTextCommand() {
        let alert = UIAlertController(title: "文字指令",
                                      message: "和语音走同一套指令表，识别不准时用这个兜底。",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "例如：打开红果短剧"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "发送", style: .default) { [weak self, weak alert] _ in
            let text = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            AppScreenHost.shared.openWorkBuddy()
            WorkBuddyHost.shared.submit(text)
            self?.presentAppMarketNotice(title: "已发送", message: "结果会显示在仪表 WorkBuddy 页")
        })
        present(alert, animated: true)
    }

    /// 仪表不方便输手机号和验证码，登录动作放在 iPhone 上完成。
    private func presentHongguoLogin() {
        let alert = UIAlertController(title: "登录红果", message: "输入手机号，验证码会发到这台手机", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "手机号"
            field.keyboardType = .numberPad
            field.textContentType = .telephoneNumber
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "发送验证码", style: .default) { [weak self, weak alert] _ in
            let phone = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard phone.count >= 6 else {
                self?.presentAppMarketNotice(title: "手机号无效", message: "请检查后重试")
                return
            }
            AppScreenHost.shared.requestSMSCode(phone: phone) { error in
                guard let self else { return }
                if let error {
                    self.presentAppMarketNotice(title: "验证码发送失败", message: error)
                } else {
                    self.presentHongguoCodeEntry(phone: phone)
                }
            }
        })
        present(alert, animated: true)
    }

    private func presentHongguoCodeEntry(phone: String) {
        let alert = UIAlertController(title: "输入验证码", message: "已向 \(phone) 发送验证码", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "短信验证码"
            field.keyboardType = .numberPad
            field.textContentType = .oneTimeCode
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "登录", style: .default) { [weak self, weak alert] _ in
            let code = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }
            AppScreenHost.shared.loginWithPhone(phone: phone, code: code) { error in
                guard let self else { return }
                if let error {
                    self.presentAppMarketNotice(title: "登录失败", message: error)
                }
            }
        })
        present(alert, animated: true)
    }

    private func presentAppMarketNotice(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    @objc private func openHandlebarKeyConfig() {
        view.endEditing(true)
        let page = handlebarKeyConfigPage()
        if let navigation = settingsNavigation {
            navigation.popToRootViewController(animated: false)
            navigation.pushViewController(page, animated: true)
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        navigation.pushViewController(page, animated: false)
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    @objc private func openOBDSettings() {
        view.endEditing(true)
        let obd = obdPage()
        if let navigation = settingsNavigation {
            navigation.popToRootViewController(animated: false)
            navigation.pushViewController(obd, animated: true)
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        navigation.pushViewController(obd, animated: false)
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    // MARK: - Wi-Fi Presets & QR Binding

    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }

    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshZeehoSummary()
        refreshWiFiPresetMenu()
        refreshNetworkSummary()
    }

    @objc private func presentWiFiQRScanner() {
        guard !running, !waitingForNetwork else {
            alert("请先停止投屏", "停止运行后即可使用扫一扫绑定新的极核 Wi-Fi。")
            return
        }
        view.endEditing(true)
        let scanner = WiFiQRScannerViewController()
        scanner.modalPresentationStyle = .fullScreen
        scanner.onScanned = { [weak self] qr in
            self?.handleScannedWiFiQRCode(qr)
        }
        (settingsNavigation ?? self).present(scanner, animated: true)
    }

    private func handleScannedWiFiQRCode(_ qr: ZeehoWiFiQRCode) {
        guard !running, !waitingForNetwork else { return }
        activeWiFiForm = nil
        do {
            try WiFiCredentials.save(qr.password, for: qr.ssid)
            let bound = WiFiPresetStore.bindFromQRCode(qr, defaultChannel: 36)
            ssidField.text = bound.ssid
            openNetworkSwitch.isOn = bound.isOpen
            passwordField.text = qr.password
            passwordLoadedForSSID = bound.ssid
            passwordStatus.text = "已扫码绑定并保存 Wi-Fi“\(bound.ssid)”"
            refreshZeehoSummary()
            refreshNetworkSummary()
            if let nav = settingsNavigation, nav.viewControllers.count > 1,
               nav.topViewController?.title == "添加 Wi-Fi" {
                nav.popViewController(animated: true)
            } else {
                reloadVisibleSettings()
            }
            log("已扫码绑定极核 Wi-Fi（\(qr.redactedSummary)），已保存为上次绑定网络")
            joinSystemWiFi(preset: bound, password: qr.password, fromScan: true)
        } catch {
            log("扫码保存 Wi-Fi 失败：\(error.localizedDescription)")
            alert("保存 Wi-Fi 失败", error.localizedDescription)
        }
    }

    @objc private func connectLastBoundWiFi() {
        guard let preset = WiFiPresetStore.lastBound() else {
            presentWiFiQRScanner()
            return
        }
        connectBoundWiFi(preset)
    }

    private func connectBoundWiFi(_ preset: WiFiPreset) {
        guard !running, !waitingForNetwork else {
            alert("请先停止投屏", "停止后才能切换或重连绑定的 Wi-Fi。")
            return
        }
        applyWiFiPreset(preset)
        let password = (try? WiFiCredentials.password(for: preset.ssid)) ?? (passwordField.text ?? "")
        if !preset.isOpen && password.isEmpty {
            alert("缺少 Wi-Fi 密码", "未找到“\(preset.ssid)”的保存密码，请重新扫一扫或手动编辑密码。")
            return
        }
        joinSystemWiFi(preset: preset, password: password, fromScan: false)
    }

    private func hotspotConfiguration(for preset: WiFiPreset, password: String) -> NEHotspotConfiguration {
        let configuration: NEHotspotConfiguration
        if preset.isOpen {
            configuration = NEHotspotConfiguration(ssid: preset.ssid)
        } else {
            configuration = NEHotspotConfiguration(ssid: preset.ssid, passphrase: password, isWEP: preset.usesWEP)
        }
        configuration.joinOnce = false
        return configuration
    }

    private func joinSystemWiFi(preset: WiFiPreset, password: String, fromScan: Bool) {
        let configuration = hotspotConfiguration(for: preset, password: password)
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                let nsError = error as NSError?
                let alreadyAssociated = nsError?.domain == NEHotspotConfigurationErrorDomain
                    && nsError?.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
                if error == nil || alreadyAssociated {
                    self.log("系统已接受热点配置：\(preset.ssid)\(alreadyAssociated ? "（当前已关联）" : "")")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.refreshNetworkSummary() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in self?.refreshNetworkSummary() }
                    var detailLines = ["热点名称：\(preset.ssid)"]
                    if let meta = preset.metadataSummary { detailLines.append(meta) }
                    detailLines.append("已保存为上次绑定的 Wi-Fi，下次打开 App 将自动沿用。")
                    self.alert(fromScan ? "扫码绑定成功" : "已请求连接热点", detailLines.joined(separator: "\n"))
                } else {
                    let reason = Self.hotspotErrorDescription(error)
                    self.log("Wi-Fi 预设已保存（系统自动切网未生效：\(reason)）")
                    var detailLines = ["已保存并绑定热点：\(preset.ssid)"]
                    if let meta = preset.metadataSummary { detailLines.append(meta) }
                    detailLines.append("下次打开 App 将自动加载该 Wi-Fi 配置。")
                    detailLines.append("提示：\(reason)若手机尚未连入该热点，可复制密码后前往系统「设置 › Wi-Fi」连接。")
                    let dialog = UIAlertController(
                        title: fromScan ? "已保存绑定 Wi-Fi" : "自动连接未完成",
                        message: detailLines.joined(separator: "\n"),
                        preferredStyle: .alert
                    )
                    if !preset.isOpen, !password.isEmpty {
                        dialog.addAction(UIAlertAction(title: "复制 Wi-Fi 密码", style: .default) {
                            _ in UIPasteboard.general.string = password
                        })
                    }
                    dialog.addAction(UIAlertAction(title: "好", style: .cancel))
                    (self.settingsNavigation ?? self).present(dialog, animated: true)
                }
            }
        }
    }

    private func triggerSilentHotspotJoinIfConfigured() {
        guard !LANSimulator.isActive else {
            log("局域网投屏模拟器：跳过自动加入极核热点（WiFi 绑定），保持当前局域网")
            return
        }
        guard !hotspotEntitlementUnavailable else { return }
        let ssid = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { return }
        let isOpen = openNetworkSwitch.isOn
        let password = isOpen ? "" : ((try? WiFiCredentials.password(for: ssid)) ?? (passwordField.text ?? ""))
        guard isOpen || !password.isEmpty else { return }
        let matched = WiFiPresetStore.presets().first { $0.ssid == ssid }
        let preset = matched ?? WiFiPreset(ssid: ssid, channel: 36, isOpen: isOpen)
        let config = hotspotConfiguration(for: preset, password: password)
        log("当前尚未进入极核 Wi-Fi 网段，尝试自动切换至「\(ssid)」…")
        NEHotspotConfigurationManager.shared.apply(config) { [weak self] error in
            guard let self else { return }
            DispatchQueue.main.async {
                if let error {
                    if let nsError = error as NSError?,
                       nsError.domain == NEHotspotConfigurationErrorDomain,
                       let code = NEHotspotConfigurationError(rawValue: nsError.code),
                       code == .systemConfiguration || code == .systemDenied {
                        self.hotspotEntitlementUnavailable = true
                    }
                    self.log("自动切网未完成：\(Self.hotspotErrorDescription(error))")
                } else {
                    self.log("已向系统发起热点加入请求：\(ssid)")
                }
            }
        }
    }

    private static func hotspotErrorDescription(_ error: Error?) -> String {
        guard let nsError = error as NSError? else { return "未能自动切换系统 Wi-Fi。" }
        if nsError.domain == NEHotspotConfigurationErrorDomain,
           let code = NEHotspotConfigurationError(rawValue: nsError.code) {
            switch code {
            case .userDenied:
                return "你取消了系统加入 Wi-Fi 弹窗。"
            case .internal:
                return "附近暂未搜到该车机热点，或当前个人签名未启用 Hotspot 权限。"
            case .systemConfiguration, .systemDenied:
                return "当前签名未包含自动切换 Wi-Fi（HotspotConfiguration）权限。"
            case .invalidSSID, .invalidWPAPassphrase, .invalidWEPPassphrase:
                return "热点名称或密码格式不被系统接受。"
            case .pending:
                return "系统正在处理上一个 Wi-Fi 连接请求。"
            default:
                break
            }
        }
        return "系统未自动切换至该热点。"
    }

    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            passwordStatus.text = "请输入有效的 Wi-Fi 名称（不超过 32 字节）。"
            return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = "Wi-Fi 密码需要 8–63 字节。"
            return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: 36, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = "已保存并设为默认绑定 Wi-Fi“\(ssid)”"
            refreshZeehoSummary()
            refreshWiFiPresetMenu()
            return true
        } catch {
            passwordStatus.text = "保存 Wi-Fi 预设失败：\(error.localizedDescription)"
            return false
        }
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""
        openNetworkSwitch.isOn = false
        passwordStatus.text = ""
        refreshNetworkSummary()
    }

    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved
                openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = "已读取保存的 Wi-Fi 配置"
            }
        } catch {
            passwordStatus.text = "无法读取已保存的密码，请重新输入。"
        }
    }

    private func refreshNetworkSummary() {
        let currentAnyIP = ReceiverConfiguration.localIPv4Address(inSameSubnet24As: zeehoTargetAddress)
            ?? ReceiverConfiguration.wifiIPv4Address()
        if currentAnyIP != lastObservedWiFiIP {
            lastObservedWiFiIP = currentAnyIP
            detectedCurrentSSID = nil
            refreshDetectedSSIDSilently()
        }

        let boundSSID = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if LANSimulator.isActive, let zeehoIP = currentStartupAddress {
            wifiTileDot.backgroundColor = .systemGreen
            wifiTileValue.text = zeehoIP
            wifiTileValue.textColor = .systemGreen
        } else if boundSSID.isEmpty {
            wifiTileDot.backgroundColor = .tertiaryLabel
            wifiTileValue.text = "未绑定"
            wifiTileValue.textColor = .secondaryLabel
        } else if let zeehoIP = currentStartupAddress {
            if running && wifiDisconnectedSince != nil {
                wifiTileDot.backgroundColor = .systemOrange
                wifiTileValue.text = "已断开"
                wifiTileValue.textColor = .systemOrange
            } else {
                wifiTileDot.backgroundColor = .systemGreen
                wifiTileValue.text = zeehoIP
                wifiTileValue.textColor = .systemGreen
            }
        } else if ReceiverConfiguration.wifiIPv4Address() != nil {
            wifiTileDot.backgroundColor = .systemOrange
            wifiTileValue.text = "非车机 Wi-Fi"
            wifiTileValue.textColor = .systemOrange
        } else {
            wifiTileDot.backgroundColor = .systemOrange
            wifiTileValue.text = "未连接"
            wifiTileValue.textColor = .systemOrange
        }

        if !LANSimulator.isActive, !running && !waitingForNetwork, let zeehoIP = localCarPlayAddress {
            if failedAtStepIndex == 0 {
                failedAtStepIndex = nil
                failureBadgeText = nil
                autoStopBadgeText = nil
                applyUIState(animated: true)
            }
            if let timeoutAt = lastAutoWakeTimeoutAt,
               ProcessInfo.processInfo.systemUptime - timeoutAt <= 120.0,
               identity != nil,
               !stoppingGracefully {
                let reason = lastAutoWakeTriggerReason ?? "蓝牙唤醒延迟连网"
                lastAutoWakeTimeoutAt = nil
                lastAutoWakeTriggerReason = nil
                log("极核 Wi-Fi 已就绪（\(zeehoIP)），自动继续启动 CarPlay")
                startSession(autoTriggered: true, triggerReason: reason)
                return
            }
        }
        refreshConnectionSteps()
    }

    private func refreshDetectedSSIDSilently() {
        guard canDetectWiFiName else { return }
        let authorization = locationManager.authorizationStatus
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else { return }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                let nextSSID = network?.ssid
                if self.detectedCurrentSSID != nextSSID {
                    self.detectedCurrentSSID = nextSSID
                    self.refreshNetworkSummary()
                }
            }
        }
    }

    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }

    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true
            locationManager.requestWhenInUseAuthorization()
            return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = "可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。"
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    self.detectedCurrentSSID = nil
                    if requestPermission {
                        self.passwordStatus.text = "无法读取 Wi-Fi 名称，请手动填写。"
                        self.reloadVisibleSettings()
                    }
                    return
                }
                self.detectedCurrentSSID = network.ssid
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid
                    self.networkNameChanged()
                    self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }

    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        do {
            try WiFiCredentials.save(config.password, for: config.ssid)
        } catch {
            setStatus("保存失败", badge: "无法保存 Wi-Fi 密码", tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
            return false
        }
        passwordStatus.text = "Wi-Fi 密码已保存到 Keychain"
        UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
        UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
        WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
        refreshWiFiPresetMenu()
        saveDisplaySettings()
        return true
    }

    // MARK: - Async Initial Boot (Keychain & Identity off main thread)

    private func loadInitialStateAsync(initialSSID: String) {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = WiFiPresetStore.lastBound()
            let savedPassword = try? WiFiCredentials.password(for: initialSSID)
            let identityResult: Result<(identity: AccessoryIdentity, sourceLabel: String, log: String), Error>
            do {
                if importing {
                    let loaded = try AccessoryIdentityStore.importFromDocuments()
                    identityResult = .success((loaded, AccessoryIdentityStore.Source.documents.shortLabel, "MFi 身份验证通过并已保存到本机 Keychain"))
                } else {
                    let available = try AccessoryIdentityStore.loadAvailable()
                    identityResult = .success((available.identity, available.source.shortLabel, available.source.logMessage))
                }
            } catch {
                identityResult = .failure(error)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !initialSSID.isEmpty, self.ssidField.text == initialSSID, let savedPassword {
                    self.passwordField.text = savedPassword
                    self.openNetworkSwitch.isOn = savedPassword.isEmpty
                    self.passwordLoadedForSSID = initialSSID
                    self.passwordStatus.text = "已读取保存的 Wi-Fi 配置"
                }
                switch identityResult {
                case let .success((loaded, label, logMessage)):
                    self.identity = loaded
                    self.identitySourceLabel = label
                    self.log(logMessage)
                    if !self.running && !self.waitingForNetwork {
                        self.applyUIState(animated: true)
                    }
                case let .failure(error):
                    self.identity = nil
                    self.identitySourceLabel = "未载入"
                    self.startButton.isEnabled = false
                    self.applyUIState(animated: true)
                    self.log("MFi 身份未就绪，可在设置 › MFi 认证证书中导入或恢复默认证书。错误：\(error.localizedDescription)")
                }
                self.reloadVisibleSettings()
                if !LANSimulator.isActive { self.obdManager.startIfBound() }
                if self.identity != nil, let queuedReason = self.pendingAutoStartReason {
                    self.pendingAutoStartReason = nil
                    self.handleAutoStartTrigger(reason: queuedReason)
                }
            }
        }
    }

    // MARK: - Session Start / Stop

    @objc private func toggleReceiver() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        guard !stoppingGracefully else { return }
        if running {
            AppAutoStartCoordinator.shared.recordManualStop()
            stop(endNavigationIfEnabled: true, reason: "手动停止投屏")
            return
        }
        if waitingForNetwork {
            AppAutoStartCoordinator.shared.recordManualStop()
            stop()
            return
        }
        startSession(autoTriggered: false, triggerReason: nil)
    }

    private func handleAutoStartTrigger(reason: String) {
        if LANSimulator.isActive {
            log("局域网投屏模拟器：忽略车机蓝牙自动唤醒（\(reason)），该模式不依赖蓝牙绑定")
            return
        }
        guard !running, !waitingForNetwork, !stoppingGracefully else {
            log("收到自动唤醒（\(reason)）：CarPlay 已在运行或正在连接，忽略重复触发")
            return
        }
        if identity == nil {
            pendingAutoStartReason = reason
            log("收到自动唤醒（\(reason)）：正在等待 MFi 身份载入后启动")
            return
        }
        log("自动唤醒触发启动 CarPlay：\(reason)")
        startSession(autoTriggered: true, triggerReason: reason)
    }

    private func handleExternalStop(reason: String) {
        if LANSimulator.isActive {
            log("局域网投屏模拟器：忽略车机蓝牙外部停止（\(reason)），该模式不依赖蓝牙绑定")
            return
        }
        guard !stoppingGracefully else { return }
        if running {
            log("收到外部停止请求：\(reason)")
            stop(endNavigationIfEnabled: true, reason: reason)
        } else if waitingForNetwork {
            stop()
        }
    }

    private func beginAutoStartBackgroundTask() {
        guard autoStartBackgroundTask == .invalid else { return }
        autoStartBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ZYNPG_JH.BluetoothAutoStart") { [weak self] in
            self?.endAutoStartBackgroundTask()
        }
    }

    private func endAutoStartBackgroundTask() {
        guard autoStartBackgroundTask != .invalid else { return }
        let task = autoStartBackgroundTask
        autoStartBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    /// 局域网投屏模拟器：纯调试路径，与真机链路完全隔离。
    /// 跳过 WiFi 热点绑定（SSID / 密码 / 加入热点）、蓝牙绑定认证
    /// （MFi 证书、iAP2 配件会话、车机蓝牙自动唤醒、CarPlay 控制连接看门狗），
    /// 也不跑「极核热点断网自动关闭」看门狗；只把 ZeehoOutput 自绘画面推给 PC。
    private func startSimulatorSession(autoTriggered: Bool, triggerReason: String?) {
        if !restartingAutomatically { networkRestartCount = 0 }
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        failedAtStepIndex = nil
        failureBadgeText = nil
        autoStopBadgeText = nil
        // MFi / CarPlay 两步在模拟器模式直接算完成（根本没有这两步）。
        probeStep = .controlConnected
        zeehoPhase = .idle
        if !autoTriggered { view.endEditing(true) }
        refreshNetworkSummary()

        guard let local = LANSimulator.localAddress else {
            setStatus("未连接局域网", badge: "请连接与 PC 同一个 Wi-Fi", tint: .systemOrange,
                      symbol: "wifi.exclamationmark", pulsing: false)
            log("局域网投屏模拟器：本机没有可用 Wi-Fi 地址，无法连接 \(LANSimulator.host):\(LANSimulator.port)")
            return
        }

        var config = ReceiverConfiguration(
            name: "ZYNPG_JH",
            address: local,
            ssid: "",
            password: "",
            wifiChannel: 36,
            audioEnabled: false,
            deviceID: ReceiverConfiguration.persistentDeviceID()
        )
        config.skipsWiFiJoin = true
        configureDisplay(&config)
        do {
            try config.validate(requiresWiFiCredentials: false)
        } catch {
            setStatus("配置无效", badge: error.localizedDescription, tint: .systemRed,
                      symbol: "exclamationmark.triangle.fill", pulsing: false)
            return
        }
        // 不把空 SSID 写进 Wi-Fi 预设，只保存画面设置。
        saveDisplaySettings()

        log("局域网投屏模拟器：已跳过蓝牙绑定 / WiFi 热点绑定 / MFi 认证 / iAP2 CarPlay 会话（纯调试推流）")
        log("局域网投屏模拟器：使用本机 \(local) → \(LANSimulator.host):\(LANSimulator.port)")

        keepAlive.start()
        running = true
        receivedVideo = false
        // 不启动断网看门狗：模拟器没有极核热点，Wi-Fi 变化不应触发「30 秒后自动关闭 CarPlay」。
        stopDisconnectWatchdog()
        setEditing(false)
        applyUIState(animated: true)
        UIApplication.shared.isIdleTimerDisabled = true
        updateZeehoStatus("正在连接 \(LANSimulator.host):\(LANSimulator.port)…")

        // 不建 RTSP 监听、不传 MFi 身份、不启动 sameDevice（iAP2 认证）。
        receiver.onListening = nil
        receiver.startSimulator(configuration: config)
        // 不 watchStartupAddress：模拟器不因地址变化重启 CarPlay。
        refreshConnectionSteps()
    }

    private func startSession(autoTriggered: Bool, triggerReason: String?) {
        if LANSimulator.isActive {
            startSimulatorSession(autoTriggered: autoTriggered, triggerReason: triggerReason)
            return
        }
        if !restartingAutomatically { networkRestartCount = 0 }
        failedAtStepIndex = nil
        failureBadgeText = nil
        autoStopBadgeText = nil
        probeStep = .idle
        zeehoPhase = .idle
        if !autoTriggered {
            view.endEditing(true)
        }
        refreshNetworkSummary()

        // 局域网投屏模拟器只关心同网段能否推到 PC，不要求绑定极核热点。
        let simulator = LANSimulator.isActive
        guard simulator || !(ssidField.text ?? "").isEmpty else {
            failedAtStepIndex = 0
            failureBadgeText = "未绑定 Wi-Fi"
            refreshConnectionSteps()
            setStatus("未绑定 Wi-Fi", badge: "请扫码绑定车机热点", tint: .systemOrange, symbol: "qrcode.viewfinder", pulsing: false)
            if autoTriggered {
                log("自动启动 CarPlay 已中止：尚未绑定极核 Wi-Fi")
                if UIApplication.shared.applicationState != .active {
                    btAutoStartManager.postBackgroundWakeNotification(
                        title: "无法自动启动 CarPlay",
                        body: "尚未绑定极核 Wi-Fi，请打开 ZYNPG_JH 扫码绑定"
                    )
                }
            } else {
                revealSettings(wifi: true)
            }
            return
        }
        guard simulator || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            failedAtStepIndex = 0
            failureBadgeText = "缺少 Wi-Fi 密码"
            refreshConnectionSteps()
            setStatus("缺少密码", badge: "请填写热点密码", tint: .systemOrange, symbol: "wifi.exclamationmark", pulsing: false)
            if autoTriggered {
                log("自动启动 CarPlay 已中止：缺少 Wi-Fi 密码")
                if UIApplication.shared.applicationState != .active {
                    btAutoStartManager.postBackgroundWakeNotification(
                        title: "无法自动启动 CarPlay",
                        body: "缺少极核 Wi-Fi 密码，请打开 ZYNPG_JH 设置"
                    )
                }
            } else {
                revealSettings(wifi: true)
            }
            return
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard let identity else { return }

        if autoTriggered {
            keepAlive.start()
            beginAutoStartBackgroundTask()
        }

        let address: String
        if simulator {
            guard let local = LANSimulator.localAddress else {
                setStatus("未连接局域网", badge: "请连接与 PC 同一个 Wi-Fi", tint: .systemOrange,
                          symbol: "wifi.exclamationmark", pulsing: false)
                log("局域网投屏模拟器：本机没有可用 Wi-Fi 地址，无法连接 \(LANSimulator.host)")
                return
            }
            address = local
            log("局域网投屏模拟器：使用本机 \(local) → \(LANSimulator.host):\(LANSimulator.port)")
        } else {
            guard let local = localCarPlayAddress else {
                waitForLocalNetwork(autoTriggered: autoTriggered, triggerReason: triggerReason)
                return
            }
            address = local
        }

        var config = ReceiverConfiguration(
            name: "ZYNPG_JH",
            address: address,
            ssid: simulator ? "" : (ssidField.text ?? ""),
            password: password,
            wifiChannel: 36,
            audioEnabled: false,
            deviceID: ReceiverConfiguration.persistentDeviceID()
        )
        config.skipsWiFiJoin = simulator
        configureDisplay(&config)
        do {
            try config.validate(requiresWiFiCredentials: !simulator)
        } catch {
            endAutoStartBackgroundTask()
            if !autoTriggered {
                revealSettings(wifi: error.localizedDescription.contains("Wi-Fi"))
            }
            setStatus("配置无效", badge: error.localizedDescription, tint: .systemRed, symbol: "exclamationmark.triangle.fill", pulsing: false)
            return
        }
        if simulator {
            // 不能把空 SSID 写进 Wi-Fi 预设，只保存画面设置。
            saveDisplaySettings()
        } else if !saveSettings(config) {
            endAutoStartBackgroundTask()
            return
        }

        keepAlive.start()

        running = true
        receivedVideo = false
        startDisconnectWatchdog()
        setEditing(false)
        applyUIState(animated: true)
        UIApplication.shared.isIdleTimerDisabled = true
        updateZeehoStatus("正在连接 \(zeehoTargetAddress)…")

        if autoTriggered && UIApplication.shared.applicationState != .active {
            btAutoStartManager.postBackgroundWakeNotification(
                title: "CarPlay 正在后台自动启动",
                body: "\(triggerReason ?? "车机蓝牙已连接") · 已接入极核 Wi-Fi"
            )
        }

        let startupID = UUID()
        localStartupID = startupID
        receiver.onListening = { [weak self] port in
            guard let self, self.running, self.localStartupID == startupID else { return }
            if LANSimulator.isActive {
                // PC 上没有真正的车机，iOS 无处建立 CarPlay 会话；这里不再走 iAP2，
                // 否则 30 秒等不到控制连接就会把整条推流关掉。应用市场/WorkBuddy 画面
                // 由 ZeehoOutput 自绘直接推给 PC，不影响调试。
                self.probeStep = .controlConnected
                self.log("局域网投屏模拟器：跳过 CarPlay 会话（PC 端无车机），直接推应用画面")
                self.refreshConnectionSteps()
                return
            }
            var live = config
            live.port = port
            self.sameDevice.start(configuration: live, identity: identity)
        }
        receiver.start(configuration: config, identity: identity)
        watchStartupAddress(address)
    }

    /// 当前推流用的本机地址：模拟器模式只看 Wi-Fi 在不在，不要求落在极核网段。
    private var currentStartupAddress: String? {
        LANSimulator.isActive ? LANSimulator.localAddress : localCarPlayAddress
    }

    private var localCarPlayAddress: String? {
        let boundSSID = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !boundSSID.isEmpty,
              let ip = ReceiverConfiguration.localIPv4Address(inSameSubnet24As: self.zeehoTargetAddress) else {
            return nil
        }
        if let detected = detectedCurrentSSID, !detected.isEmpty, detected != boundSSID {
            return nil
        }
        return ip
    }

    private func waitForLocalNetwork(autoTriggered: Bool = false, triggerReason: String? = nil) {
        waitingForNetwork = true
        lastAutoWakeTimeoutAt = nil
        lastAutoWakeTriggerReason = nil
        setEditing(false)
        applyUIState(animated: true)
        triggerSilentHotspotJoinIfConfigured()
        if autoTriggered && UIApplication.shared.applicationState != .active {
            btAutoStartManager.postBackgroundWakeNotification(
                title: "检测到车机蓝牙已连接",
                body: "正在自动加入极核 Wi-Fi 并启动 CarPlay…"
            )
        }
        let maxAttempts = autoTriggered ? 180 : 60
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for attempt in 0..<maxAttempts {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                if attempt % 4 == 0 {
                    self.refreshNetworkSummary()
                }
                if autoTriggered && (attempt == 24 || attempt == 64) && self.localCarPlayAddress == nil {
                    self.triggerSilentHotspotJoinIfConfigured()
                }
                let address = self.localCarPlayAddress
                let canContinueInCurrentState = autoTriggered || UIApplication.shared.applicationState == .active
                if let address, address == candidate, canContinueInCurrentState {
                    self.waitingForNetwork = false
                    self.setEditing(true)
                    self.restartingAutomatically = self.networkRestartCount > 0
                    self.startSession(autoTriggered: autoTriggered, triggerReason: triggerReason)
                    self.restartingAutomatically = false
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.stop(preserveFailure: true)
            self.failedAtStepIndex = 0
            self.failureBadgeText = "未连入极核 Wi-Fi"
            if autoTriggered {
                self.lastAutoWakeTimeoutAt = ProcessInfo.processInfo.systemUptime
                self.lastAutoWakeTriggerReason = triggerReason
                self.log("自动等待极核 Wi-Fi 超时（45 秒），后续连入 \(Self.defaultZeehoAddress) 网段后将自动继续启动 CarPlay")
            }
            self.refreshConnectionSteps()
            self.setStatus("热点未连接", badge: "请在系统设置连入极核 Wi-Fi", tint: .systemRed, symbol: "wifi.slash", pulsing: false)
            if autoTriggered && UIApplication.shared.applicationState != .active {
                self.btAutoStartManager.postBackgroundWakeNotification(
                    title: "等待极核 Wi-Fi 加入",
                    body: "45 秒内未检测到极核热点，系统连入后将自动继续启动 CarPlay"
                )
            }
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled, let self, self.running, !self.receivedVideo else { return }
                let address = self.currentStartupAddress
                self.refreshNetworkSummary()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 2,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log("启动期间 Wi-Fi 已切换或恢复，使用当前地址 \(address) 重新连接 CarPlay")
                self.stop()
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

    private func stop(preserveFailure: Bool = false,
                      endNavigationIfEnabled: Bool = false,
                      reason: String = "退出 CarPlay",
                      onComplete: (() -> Void)? = nil) {
        if endNavigationIfEnabled && running && stopNavigationOnExitSwitch.isOn {
            guard !stoppingGracefully else { return }
            stoppingGracefully = true
            startButton.isEnabled = false
            stopDisconnectWatchdog()
            receiver.requestStopNavigation(reason: reason) { [weak self] in
                guard let self else {
                    onComplete?()
                    return
                }
                self.stoppingGracefully = false
                self.finishStop(preserveFailure: preserveFailure)
                onComplete?()
            }
            return
        }
        finishStop(preserveFailure: preserveFailure)
        onComplete?()
    }

    private func finishStop(preserveFailure: Bool) {
        stoppingGracefully = false
        endAutoStartBackgroundTask()
        stopDisconnectWatchdog()
        localStartupID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        running = false
        receivedVideo = false
        probeStep = .idle
        zeehoPhase = .idle
        if !preserveFailure {
            failedAtStepIndex = nil
            failureBadgeText = nil
            lastAutoWakeTimeoutAt = nil
            lastAutoWakeTriggerReason = nil
        }
        keepAlive.stop()
        receiver.onListening = nil
        sameDevice.stop()
        receiver.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        setEditing(true)
        updateIdleSummary()
        log("CarPlay 推流已停止")
    }

    private func startDisconnectWatchdog() {
        stopDisconnectWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.evaluateDisconnectWatchdog()
        }
        disconnectWatchdog = timer
        timer.resume()
    }

    private func stopDisconnectWatchdog() {
        disconnectWatchdog?.cancel()
        disconnectWatchdog = nil
        wifiDisconnectedSince = nil
    }

    private func evaluateDisconnectWatchdog() {
        guard running, !stoppingGracefully, !LANSimulator.isActive else { return }
        let lostWiFi = (currentStartupAddress == nil)
        let lostZeeho = (zeehoPhase == .retrying)
        if lostWiFi || lostZeeho {
            let now = ProcessInfo.processInfo.systemUptime
            let timeout = selectedAutoStop.rawValue
            if wifiDisconnectedSince == nil {
                wifiDisconnectedSince = now
                let reason = lostWiFi ? "Wi-Fi 已离开极核网段" : "极核仪表连接中断"
                if timeout > 0 {
                    log("\(reason)，若 \(timeout) 秒内未重连将自动关闭 CarPlay")
                } else {
                    log("\(reason)，当前已关闭断网自动停止")
                }
            }
            refreshNetworkSummary()
            applyUIState(animated: false)
            if timeout > 0, let since = wifiDisconnectedSince, now - since >= Double(timeout) {
                log("极核 Wi-Fi / 仪表持续断开已达 \(timeout) 秒，自动关闭 CarPlay 与后台保活")
                stop(endNavigationIfEnabled: true, reason: "断网自动关闭") { [weak self] in
                    guard let self else { return }
                    self.autoStopBadgeText = "极核 Wi-Fi 断开，已自动关闭 CarPlay"
                    self.applyUIState(animated: true)
                }
            }
        } else if wifiDisconnectedSince != nil {
            wifiDisconnectedSince = nil
            log("极核 Wi-Fi 与仪表连接已恢复，已取消自动关闭 CarPlay")
            refreshNetworkSummary()
            applyUIState(animated: true)
        }
    }

    private func updateIdleSummary() {
        refreshNetworkSummary()
        refreshZeehoSummary()
        applyUIState(animated: false)
        refreshCurrentNetwork(requestPermission: false)
        reloadVisibleSettings()
    }

    private func setEditing(_ value: Bool) {
        [ssidField, passwordField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        scanWiFiButton.isEnabled = value
        reconnectWiFiButton.isEnabled = value && WiFiPresetStore.lastBound() != nil
        reconnectWiFiButton.isHidden = WiFiPresetStore.lastBound() == nil
        frameRateControl.isEnabled = value
        iconSizeControl.isEnabled = value
    }

    // MARK: - Lifecycle & Background Keep-Alive

    private func startIdleNetworkPoller() {
        guard idleNetworkPollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, !self.running else { return }
            self.refreshNetworkSummary()
        }
        idleNetworkPollTimer = timer
        timer.resume()
    }

    private func stopIdleNetworkPoller() {
        idleNetworkPollTimer?.cancel()
        idleNetworkPollTimer = nil
    }

    @objc private func willResignActive() {
        heroBanner.pause()
        guard running else { return }
        keepAlive.start()
    }

    @objc private func becameActive() {
        if viewIfLoaded?.window != nil { heroBanner.resume() }
        audioRouteManager.refresh(logChange: false)
        startIdleNetworkPoller()
        refreshDetectedSSIDSilently()
        refreshNetworkSummary()
        if running { keepAlive.start() }
    }

    @objc private func foregrounded() {
        if viewIfLoaded?.window != nil { heroBanner.resume() }
        audioRouteManager.refresh(logChange: false)
        startIdleNetworkPoller()
        refreshDetectedSSIDSilently()
        refreshNetworkSummary()
        guard running else {
            if !waitingForNetwork { updateIdleSummary() }
            return
        }
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }

    @objc private func backgrounded() {
        heroBanner.pause()
        stopIdleNetworkPoller()
        guard running else { return }
        if !keepAlive.isRunning {
            keepAlive.start()
            log("后台保持已请求启动")
        }
        if keepAlive.isRunning {
            log("App 已进入后台，CarPlay 与极核直连推流继续运行")
        } else {
            log("警告：静音后台保活尚未就绪，后台可能被系统挂起")
        }
    }

    // MARK: - Controls & Settings Actions

    private func presentSystemAudioPickerIfForeground() -> Bool {
        guard UIApplication.shared.applicationState == .active, viewIfLoaded?.window != nil else {
            return false
        }
        let picker = (settingsNavigation?.viewIfLoaded?.window != nil) ? settingsAudioRoutePicker : navAudioRoutePicker
        if let button = picker.subviews.compactMap({ $0 as? UIButton }).first {
            button.sendActions(for: .touchUpInside)
            return true
        }
        return false
    }

    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        refreshZeehoSummary()
        if !waitingForNetwork { applyUIState(animated: false) }
        reloadVisibleSettings()
    }

    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(selectedZeehoFPS, forKey: "zeehoTargetFPS")
        defaults.set(iconWidthMM, forKey: "widthPhysicalMM")
    }

    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }

    @objc private func ultraModeChanged() {
        let mode = selectedUltraMode
        UserDefaults.standard.set(mode.rawValue, forKey: "ultraDisplayMode")
        receiver.setUltraDisplayMode(mode)
        refreshZeehoSummary()
        reloadVisibleSettings()
    }

    @objc private func autoStopChanged() {
        let option = selectedAutoStop
        UserDefaults.standard.set(option.rawValue, forKey: "wifiDisconnectAutoStopSeconds")
        if running {
            evaluateDisconnectWatchdog()
        }
        reloadVisibleSettings()
    }

    @objc private func stopNavigationOnExitChanged() {
        UserDefaults.standard.set(stopNavigationOnExitSwitch.isOn, forKey: "stopNavigationOnCarPlayExit")
        reloadVisibleSettings()
    }

    @objc private func btAutoStartSwitchChanged() {
        let wantsEnable = btAutoStartSwitch.isOn
        if wantsEnable && !btAutoStartManager.snapshot.hasAnyBinding {
            btAutoStartSwitch.isOn = false
            alert("请先绑定车机蓝牙", "请先在下方选择一个 BLE 设备（如 OBD）或当前已连接的车机经典蓝牙，再开启自动唤醒。")
            return
        }
        btAutoStartManager.setEnabled(wantsEnable)
        reloadVisibleSettings()
    }

    @objc private func showAllAutoWakeBleSwitchChanged() {
        btAutoStartManager.setShowAllBLE(showAllAutoWakeBleSwitch.isOn)
    }

    @objc private func altScreenSwitchChanged() {
        UserDefaults.standard.set(altScreenSwitch.isOn, forKey: "carPlayAltScreenEnabled_v2")
        ultraProbeReport.altScreenEnabled = altScreenSwitch.isOn
        if running {
            log("已\(altScreenSwitch.isOn ? "开启" : "关闭")苹果副屏地图流（将在下次启动投屏时生效）")
        }
        reloadVisibleSettings()
    }

    @objc private func showAllBleSwitchChanged() {
        obdManager.setShowAllDevices(showAllBleSwitch.isOn)
    }

    // MARK: - 局域网投屏模拟器（调试）

    @objc private func lanSimulatorSwitchChanged() {
        LANSimulator.isEnabled = lanSimulatorSwitch.isOn
        if lanSimulatorSwitch.isOn, !LANSimulator.hasValidHost {
            log("局域网投屏模拟器已开启，但还没有填写 PC 地址；请在「模拟器地址」里填 PC 的局域网 IP")
            simulatorStatus.text = "先点「PC 地址」填上 Soft_Tool 顶栏的 IP，开关才会生效"
        } else if lanSimulatorSwitch.isOn {
            log("局域网投屏模拟器已开启，推流目标 \(LANSimulator.host):\(LANSimulator.port)（\(running ? "下次启动生效" : "启动后生效")）")
            simulatorStatus.text = "\(LANSimulator.host):\(LANSimulator.port) · \(running ? "下次启动投屏生效" : "启动后生效")"
        } else {
            log("局域网投屏模拟器已关闭，恢复直连实车仪表 \(LANSimulator.defaultZeehoAddress)")
            simulatorStatus.text = "已关闭，推流回到实车仪表 \(LANSimulator.defaultZeehoAddress)"
        }
        simulatorPageSwitch.isOn = lanSimulatorSwitch.isOn
        // 只刷文字，不重建 cell：开关正在响应点击，整页 reload 会把控件从父视图里挪走并卡住页面。
        (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
    }

    @objc private func simulatorPageSwitchChanged() {
        lanSimulatorSwitch.isOn = simulatorPageSwitch.isOn
        lanSimulatorSwitchChanged()
    }

    /// 用弹窗输入地址，避开表格里的键盘 / cell 复用问题（之前在这一步卡死过）。
    @objc private func simulatorEditHost() {
        settingsNavigation?.view.endEditing(true)
        let alert = UIAlertController(
            title: "PC 地址",
            message: "填 Soft_Tool 顶栏显示的本机 IP，端口固定 \(LANSimulator.port)。",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.text = LANSimulator.host
            field.placeholder = "例如 192.168.1.20"
            field.keyboardType = .numbersAndPunctuation
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.smartQuotesType = .no
            field.smartDashesType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let value = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.applySimulatorHost(value)
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func applySimulatorHost(_ value: String) {
        LANSimulator.host = value
        if value.isEmpty {
            simulatorStatus.text = "未填 PC 地址，模拟器开关不会生效"
        } else if !LANSimulator.hasValidHost {
            simulatorStatus.text = "「\(value)」不是有效 IPv4 地址，请照 Soft_Tool 顶栏填写"
        } else if LANSimulator.isEnabled {
            simulatorStatus.text = "已保存 \(value):\(LANSimulator.port) · \(running ? "下次启动投屏生效" : "启动后生效")"
            log("局域网投屏模拟器目标地址改为 \(value):\(LANSimulator.port)")
        } else {
            simulatorStatus.text = "已保存 \(value):\(LANSimulator.port)，打开上面的开关后生效"
        }
        reloadVisibleSettings()
    }

    @objc private func simulatorProbePort() {
        guard LANSimulator.hasValidHost else {
            simulatorStatus.text = "先点「PC 地址」填一个有效 IPv4 再测试"
            return
        }
        simulatorStatus.text = "正在探测 \(LANSimulator.host):\(LANSimulator.port)…"
        LANSimulator.probe { [weak self] message in
            self?.simulatorStatus.text = message
        }
    }

    fileprivate func simulatorPage() -> SettingsPageController {
        let editable = !running
        let controller = page("局域网投屏模拟器") { [unowned self] in
            simulatorPageSwitch.isOn = LANSimulator.isEnabled
            var rows: [SettingsRow] = [
                .control("启用局域网投屏模拟器", icon: ("desktopcomputer", .systemIndigo), simulatorPageSwitch),
                .action("PC 地址", icon: ("network", .systemTeal), detail: {
                    if LANSimulator.hasValidHost { return "\(LANSimulator.host) · \(LANSimulator.port)" }
                    return LANSimulator.host.isEmpty ? "点一下填写 PC 的 IP" : "\(LANSimulator.host) · 格式不对"
                }) { [unowned self] in
                    self.simulatorEditHost()
                }
            ]
            if editable {
                rows.append(.action("测试连接（\(LANSimulator.port)）", icon: ("antenna.radiowaves.left.and.right", .systemTeal)) { [unowned self] in
                    self.simulatorProbePort()
                })
            }
            var sections = [
                SettingsSection(footer: editable ? "地址与开关只管推流目标，不影响上车时的极核热点绑定。" : "CarPlay 运行中，改动会在下次启动投屏时生效。", rows),
                SettingsSection("怎么用", footer: nil, [
                    .guide("1. PC 打开 Soft_Tool", icon: ("1.circle.fill", .systemBlue),
                           "勾选左侧「极核投屏模拟器（ZYNPG_JH）」，点「启动模拟终端」，记住顶栏显示的本机 IP。"),
                    .guide("2. 手机与 PC 同一局域网", icon: ("2.circle.fill", .systemBlue),
                           "不需要绑极核热点；手机连同一个 Wi-Fi 即可，PC 防火墙需放行 \(LANSimulator.port)。"),
                    .guide("3. 这里填 PC 地址并启用", icon: ("3.circle.fill", .systemBlue),
                           "点「PC 地址」填上一步的 PC IP，打开开关后回主界面点启动，画面会推到 PC。"),
                    .guide("4. PC 键盘当把件", icon: ("4.circle.fill", .systemBlue),
                           "Soft_Tool 窗口里 ↑↓ 移动、Enter 确认、Esc 返回、M 开合应用市场。")
                ])
            ]
            if let local = LANSimulator.localAddress {
                sections.append(SettingsSection("本机", footer: "调试时用这张网卡的地址启动，不要求绑定极核热点。", [
                    .info("本机 Wi-Fi 地址", "\(local)")
                ]))
            }
            if simulatorStatus.text?.isEmpty == false {
                sections.append(SettingsSection([.note(simulatorStatus)]))
            }
            return sections
        }
        return controller
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }

    private func refreshHomeCardBorders() {
        let border = UIColor.separator.withAlphaComponent(0.32).cgColor
        stepsCard.layer.borderColor = border
        controlCard.layer.borderColor = border
        statusTileCards.forEach { $0.layer.borderColor = border }
    }

    private func applyAppearance() {
        refreshHomeCardBorders()
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }

    private func makeControlButton(_ control: CarPlayControl, label: String) -> UIButton {
        var configuration = UIButton.Configuration.tinted()
        configuration.title = label
        configuration.image = UIImage(systemName: control.symbol,
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        configuration.imagePlacement = .top
        configuration.imagePadding = 4
        configuration.cornerStyle = .medium
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 11, weight: .medium)
            return outgoing
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        button.heightAnchor.constraint(equalToConstant: 52).isActive = true
        button.accessibilityLabel = control.title
        return button
    }

    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }

    @objc private func clearLog() {
        lines.removeAll()
        pendingLogRefresh = false
        logView.text = ""
    }

    private func log(_ message: String) {
        // 按应用归类写一份，设置页的「应用市场日志」与系统 os_log 都能看到。
        AppDebugLog.shared.logAuto(message)
        let timestamp = Self.logTimeFormatter.string(from: Date())
        lines.append("\(timestamp)  \(message)")
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if logView.window != nil, !pendingLogRefresh {
            pendingLogRefresh = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.pendingLogRefresh = false
                guard self.logView.window != nil else { return }
                self.logView.text = self.lines.joined(separator: "\n")
                if !self.logView.text.isEmpty {
                    self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1))
                }
            }
        }
        NSLog("[ZYNPG_JH] %@", message)
    }
}

// MARK: - Settings Pages

extension ReceiverViewController {
    fileprivate func configureSettingsControls() {
        let defaults = UserDefaults.standard

        let savedFPS = defaults.object(forKey: "zeehoTargetFPS") as? Int ?? ZeehoOutput.defaultFPS
        frameRateControl.selectedSegmentIndex = ReceiverConfiguration.zeehoFPSOptions.firstIndex(of: savedFPS) ?? 0
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        [frameRateControl, iconSizeControl].forEach {
            $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged)
        }

        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)

        let savedUltraMode = defaults.object(forKey: "ultraDisplayMode") as? Int ?? ReceiverConfiguration.UltraDisplayMode.overlayBar.rawValue
        ultraModeControl.selectedSegmentIndex = ReceiverConfiguration.UltraDisplayMode(rawValue: savedUltraMode)?.rawValue ?? 0
        ultraModeControl.addTarget(self, action: #selector(ultraModeChanged), for: .valueChanged)
        receiver.setUltraDisplayMode(selectedUltraMode)

        let savedAutoStop = defaults.object(forKey: "wifiDisconnectAutoStopSeconds") as? Int
            ?? ReceiverConfiguration.DisconnectAutoStop.defaultOption.rawValue
        let autoStopOption = ReceiverConfiguration.DisconnectAutoStop(rawValue: savedAutoStop) ?? .defaultOption
        autoStopControl.selectedSegmentIndex = ReceiverConfiguration.DisconnectAutoStop.allCases.firstIndex(of: autoStopOption) ?? 1
        autoStopControl.addTarget(self, action: #selector(autoStopChanged), for: .valueChanged)

        let stopNaviDefault = defaults.object(forKey: "stopNavigationOnCarPlayExit") as? Bool ?? true
        stopNavigationOnExitSwitch.isOn = stopNaviDefault
        stopNavigationOnExitSwitch.addTarget(self, action: #selector(stopNavigationOnExitChanged), for: .valueChanged)

        btAutoStartSwitch.isOn = btAutoStartManager.snapshot.enabled
        btAutoStartSwitch.addTarget(self, action: #selector(btAutoStartSwitchChanged), for: .valueChanged)
        showAllAutoWakeBleSwitch.isOn = false
        showAllAutoWakeBleSwitch.addTarget(self, action: #selector(showAllAutoWakeBleSwitchChanged), for: .valueChanged)

        let altDefault = defaults.object(forKey: "carPlayAltScreenEnabled_v2") as? Bool ?? false
        altScreenSwitch.isOn = altDefault
        ultraProbeReport.altScreenEnabled = altDefault
        altScreenSwitch.addTarget(self, action: #selector(altScreenSwitchChanged), for: .valueChanged)

        showAllBleSwitch.isOn = false
        showAllBleSwitch.addTarget(self, action: #selector(showAllBleSwitchChanged), for: .valueChanged)

        lanSimulatorSwitch.isOn = LANSimulator.isEnabled
        lanSimulatorSwitch.addTarget(self, action: #selector(lanSimulatorSwitchChanged), for: .valueChanged)
        simulatorPageSwitch.isOn = LANSimulator.isEnabled
        simulatorPageSwitch.addTarget(self, action: #selector(simulatorPageSwitchChanged), for: .valueChanged)

        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password

        [ssidField, passwordField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            let field = $0
            let toolbar = UIToolbar()
            toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                field?.resignFirstResponder()
            })]
            toolbar.sizeToFit()
            field.inputAccessoryView = toolbar
        }
    }

    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }

    func revealSettings(wifi: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        refreshNetworkSummary()
        refreshZeehoSummary()
        if !running && !waitingForNetwork { applyUIState(animated: false) }
    }

    private var editingLockedFooter: String? { running ? "CarPlay 运行中，停止后才能修改这些设置。" : nil }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page("设置") { [unowned self] in
            var connection: [SettingsRow] = []
            if !running && !waitingForNetwork {
                connection.append(.action("扫一扫绑定 Wi-Fi", icon: ("qrcode.viewfinder", .systemCyan)) { [unowned self] in
                    self.presentWiFiQRScanner()
                })
            }
            connection.append(.page("Wi-Fi 预设与绑定", icon: ("wifi", .systemBlue), detail: {
                (WiFiPresetStore.lastBound() ?? WiFiPresetStore.selected())?.ssid ?? "未绑定"
            }) { [unowned self] in self.presetsPage() })
            connection.append(.page("车机蓝牙自动唤醒", icon: ("bolt.horizontal.circle.fill", .systemBlue), detail: { [unowned self] in
                self.btAutoStartManager.snapshot.summaryText
            }) { [unowned self] in self.bluetoothAutoStartPage() })
            connection.append(.control("断网自动关闭 CarPlay", icon: ("wifi.slash", .systemOrange), autoStopControl))
            connection.append(.control("退出 CarPlay 自动结束导航", icon: ("location.slash.fill", .systemRed), stopNavigationOnExitSwitch))

            return [
                SettingsSection("连接与自动唤醒", footer: "支持绑定车机 BLE 蓝牙或系统经典蓝牙后自动唤醒并加入极核热点启动 CarPlay；离开极核热点达到设定时间自动关闭，退出前可发送车机导航接管指令通知高德/苹果地图结束行程。", connection),
                SettingsSection("CarPlay Ultra 与 OBD", footer: "支持「融合地图仪表」（苹果副屏 111 地图 + OBD 实时数据合成）、「全屏数字仪表」和「CarPlay + 悬浮条」；在 CarPlay 应用列表点击「极核仪表」或把件即可实时切屏。", [
                    .page("OBD 蓝牙设备", icon: ("dot.radiowaves.left.and.right", .systemTeal), detail: { [unowned self] in
                        let snap = self.obdSnapshot
                        if let name = snap.boundName, !name.isEmpty {
                            return "\(name) · \(snap.connectionState.title)"
                        }
                        return snap.connectionState.title
                    }) { [unowned self] in self.obdPage() },
                    .control("仪表显示模式", icon: ("gauge.open.with.lines.needle.33percent", .systemIndigo), ultraModeControl),
                    .page("把件按键配置", icon: ("gamecontroller.fill", .systemOrange), detail: { [unowned self] in
                        self.keyMapConfig.summaryText
                    }) { [unowned self] in self.handlebarKeyConfigPage() },
                    .control("苹果副屏地图 (altScreen 111)", icon: ("map.fill", .systemGreen), altScreenSwitch),
                    .page("副屏协议状态", icon: ("antenna.radiowaves.left.and.right.circle", .systemBlue), detail: { [unowned self] in
                        self.ultraProbeReport.summaryText
                    }) { [unowned self] in self.ultraProbePage() }
                ]),
                SettingsSection("音乐与音频输出", footer: "默认优先级为「耳机 > 车机 > 手机」。极核 Wi-Fi 投屏仅传输画面，音乐与导航播报走 iOS 音频通道；后台静音保活采用混音模式，不抢占音乐焦点。", [
                    .page("音乐播放通道", icon: ("headphones", .systemBlue), detail: { [unowned self] in
                        self.audioRouteManager.snapshot.summaryText
                    }) { [unowned self] in self.audioRoutePage() }
                ]),
                SettingsSection("仪表画面", footer: editingLockedFooter ?? "以 1024×600 H.264 默认直连 \(Self.defaultZeehoAddress) 推流并开启把件旋钮控制；锁屏或后台依赖静音音频与蓝牙后台模式自动保活，请确认系统「锁定时允许 CarPlay」已打开。", [
                    .control("投屏帧率", icon: ("gauge.with.dots.needle.67percent", .systemGreen), frameRateControl),
                    .control("CarPlay 图标大小", icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl),
                    .control("CarPlay 外观", icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl)
                ]),
                SettingsSection("调试（默认关闭）", footer: "「局域网投屏模拟器」打开后，1024×600 画面推到同一局域网的 PC（Soft_Tool 勾选「极核投屏模拟器」并启动），不需要极核仪表和极核热点，用来调试应用市场与 WorkBuddy；关闭时仍直连 \(Self.defaultZeehoAddress)。", [
                    .control("局域网投屏模拟器", icon: ("desktopcomputer", .systemIndigo), lanSimulatorSwitch),
                    .page("模拟器地址", icon: ("network", .systemTeal), detail: {
                        LANSimulator.isActive ? "\(LANSimulator.host):\(LANSimulator.port) · 已启用"
                            : LANSimulator.isEnabled ? "未填地址 · 不生效" : "未启用"
                    }) { [unowned self] in self.simulatorPage() }
                ]),
                SettingsSection("固件、证书与日志", [
                    .page("Wi-Fi 固件 OTA", icon: ("arrow.down.circle.fill", .systemGray), detail: {
                        ZeehoWiFiOTAClient.shared.isEnabled ? "已启用" : "未启用"
                    }) { [unowned self] in self.wifiOtaPage() },
                    .page("MFi 认证证书", icon: ("key.fill", .systemGreen), detail: { [unowned self] in
                        self.identity != nil ? self.identitySourceLabel : "未导入"
                    }) { [unowned self] in self.identityPage() },
                    .page("运行日志", icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() },
                    .page("应用市场日志", icon: ("square.grid.2x2.fill", .systemPurple), detail: {
                        "市场 / 红果 / WorkBuddy / 按键 · \(AppDebugLog.shared.recent().count) 条"
                    }) { [unowned self] in self.appLogPage() }
                ])
            ]
        }
    }

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""
            passwordField.text = ""
            openNetworkSwitch.isOn = false
            passwordLoadedForSSID = nil
            passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? "添加 Wi-Fi" : editable ? "编辑 Wi-Fi" : "Wi-Fi 与网络"
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if editable {
                current.append(.action("扫一扫识别极核投屏二维码", icon: ("qrcode.viewfinder", .systemCyan)) { [unowned self] in
                    self.presentWiFiQRScanner()
                })
            }
            if canDetectWiFiName && editable {
                current.append(.action("读取当前 Wi-Fi", icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
            }
            let fields: [SettingsRow] = [
                .field("Wi-Fi 名称", ssidField),
                .field("密码", passwordField, placeholder: "开放网络留空"),
                .control("开放网络（无密码）", openNetworkSwitch)
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? "返回自动保存并设为默认绑定 Wi-Fi。", fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert("Wi-Fi 未保存", reason)
                }
            }
        }
        return controller
    }

    private func presetsPage() -> SettingsPageController {
        page("Wi-Fi 预设与绑定") { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let lastBound = WiFiPresetStore.lastBound()
            let editable = !running && !waitingForNetwork
            var sections: [SettingsSection] = []

            if editable {
                sections.append(SettingsSection([
                    .action("扫一扫添加极核 Wi-Fi", icon: ("qrcode.viewfinder", .systemCyan)) { [unowned self] in
                        self.presentWiFiQRScanner()
                    },
                    .page("手动添加 Wi-Fi", icon: ("plus", .systemBlue)) { [unowned self] in
                        self.wifiForm(adding: true)
                    }
                ]))
            }

            if let bound = lastBound {
                var boundRows: [SettingsRow] = [
                    .info("热点名称（SSID）", bound.ssid)
                ]
                if let mac = bound.mac, !mac.isEmpty {
                    boundRows.append(.info("车机 MAC", mac))
                }
                if let sn = bound.serialNumber, !sn.isEmpty {
                    let modelPrefix = bound.modelID.map { "型号 \($0) · " } ?? ""
                    boundRows.append(.info("设备序列号", "\(modelPrefix)SN \(sn)"))
                }
                if let boundAt = bound.lastBoundAt {
                    let formatted = DateFormatter.localizedString(from: boundAt, dateStyle: .short, timeStyle: .short)
                    boundRows.append(.info("最近绑定时间", formatted))
                }
                if editable {
                    boundRows.append(.action("请求系统连接此热点", icon: ("wifi.circle.fill", .systemGreen)) { [unowned self] in
                        self.connectBoundWiFi(bound)
                    })
                }
                sections.append(SettingsSection("上一次绑定的 Wi-Fi", footer: "下次打开 App 自动沿用该热点，一键启动时若未连入将自动尝试切换。", boundRows))
            }

            guard !presets.isEmpty else {
                if sections.isEmpty {
                    sections.append(SettingsSection(footer: editingLockedFooter, []))
                }
                return sections
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if let summary = preset.metadataSummary {
                    row.subtitle = { summary }
                }
                row.checked = { (WiFiPresetStore.lastBound() ?? WiFiPresetStore.selected())?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert("删除失败", "无法删除保存的密码，请重试。"); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.lastBound() ?? WiFiPresetStore.selected() {
                            self.applyWiFiPreset(next)
                        } else {
                            self.ssidField.text = ""
                            self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil
                            self.openNetworkSwitch.isOn = false
                            self.refreshZeehoSummary()
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            sections.append(SettingsSection("全部已存 Wi-Fi", footer: editable ? "轻点切换为当前绑定网络，左滑后确认删除。" : editingLockedFooter, rows))
            if editable {
                sections.append(SettingsSection([.page("编辑当前 Wi-Fi 参数", icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }]))
            }
            return sections
        }
    }

    private func identityPage() -> SettingsPageController {
        page("MFi 认证证书") { [unowned self] in
            let statusRows: [SettingsRow] = [
                .info("当前状态", identity != nil ? "已就绪（ECDSA P-256 自检通过）" : "未载入"),
                .info("证书来源", identity != nil ? identitySourceLabel : "无"),
                .info("内置默认证书", AccessoryIdentityStore.hasBundledDefault ? "已内置（App/authentication）" : "未内置")
            ]
            var sections = [
                SettingsSection("证书状态", footer: "启动时默认自动载入并导入内置 authentication 证书至本机 Keychain；如需替换可从文件或文件夹导入外部证书。", statusRows)
            ]
            if !running {
                var actions: [SettingsRow] = [
                    .action("从文件导入证书（.p7b + .pk8 / .x963）", icon: ("doc.badge.plus", .systemBlue)) { [unowned self] in
                        self.pickIdentityFiles()
                    },
                    .action("从文件夹导入证书目录", icon: ("folder.badge.plus", .systemIndigo)) { [unowned self] in
                        self.pickIdentityFolder()
                    }
                ]
                if AccessoryIdentityStore.hasBundledDefault {
                    actions.append(.action("恢复 / 重新导入内置默认证书", icon: ("arrow.counterclockwise.circle.fill", .systemGreen)) { [unowned self] in
                        self.restoreDefaultIdentity()
                    })
                }
                sections.append(SettingsSection("导入与管理", footer: "文件导入支持同时多选 certificate.p7b 与 identity.pk8（或 private.x963），也支持分两次逐个点选。", actions))
            } else {
                sections.append(SettingsSection(footer: editingLockedFooter, []))
            }
            return sections
        }
    }

    private func pickIdentityFiles() {
        guard !running else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func pickIdentityFolder() {
        guard !running else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func restoreDefaultIdentity() {
        guard !running else { return }
        do {
            AccessoryIdentityStore.deleteStoredIdentity()
            let result = try AccessoryIdentityStore.importBundledDefault()
            identity = result.identity
            let source: AccessoryIdentityStore.Source = result.persisted ? .bundleImported : .bundleInMemory
            identitySourceLabel = source.shortLabel
            if !running && !waitingForNetwork { applyUIState(animated: false) }
            log(source.logMessage)
            reloadVisibleSettings()
            alert("已恢复默认证书", "内置 authentication 证书已通过 ECDSA 自检并设为当前 MFi 认证身份。")
        } catch {
            log("恢复内置默认证书失败：\(error.localizedDescription)")
            alert("恢复失败", error.localizedDescription)
        }
    }

    private func obdPage() -> SettingsPageController {
        let controller = page("OBD 蓝牙设备") { [unowned self] in
            let snap = self.obdSnapshot
            let now = Date().timeIntervalSince1970
            var sections: [SettingsSection] = []

            var statusRows: [SettingsRow] = [
                .info("当前状态", snap.connectionState.title),
                .info("已绑定设备", snap.boundName ?? "未绑定")
            ]
            if let error = snap.lastError, !error.isEmpty {
                statusRows.append(.info("提示信息", error))
            }
            if snap.boundUUID != nil && snap.connectionState != .connected && snap.connectionState != .connecting {
                statusRows.append(.action("立即重新连接", icon: ("arrow.clockwise.circle.fill", .systemGreen)) { [unowned self] in
                    self.obdManager.reconnectBound()
                })
            }
            if snap.boundUUID != nil {
                statusRows.append(.action("断开并解绑此设备", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                    self.obdManager.unbindAndDisconnect()
                })
            }
            sections.append(SettingsSection("绑定状态", footer: "支持自动过滤极核 I6328A 透传模块（XLCX / XLBLE / I6328 / BLE 前缀或 FFE0 服务），绑定后启动 App 将在后台自动回连。", statusRows))

            if snap.connectionState == .connected || snap.telemetry.isAnyFresh(at: now) {
                let t = snap.telemetry
                let motorFresh = t.isMotorFresh(at: now)
                let batteryFresh = t.isBatteryFresh(at: now)
                let speedStr = t.speedKmh.map { String(format: "%.1f km/h", max(0, $0)) } ?? "--"
                var gearParts: [String] = [t.driveGear ?? "-", t.isCruise ? "巡航" : t.driveMode.description]
                if let rs = t.runStateText { gearParts.append(rs) }
                if motorFresh && t.sideStandDown { gearParts.append("边撑放下") }
                if t.speedLimitUnlocked { gearParts.append("已解限速") }
                if motorFresh && t.etcsActive { gearParts.append("eTCS 介入") }
                let gearMode = gearParts.joined(separator: " · ")

                let socStr = t.soc.map { String(format: "%.0f%%", min(100, max(0, $0))) } ?? "--"
                let availStr = t.availableSoc.map { String(format: "可用 %.0f%%", min(100, max(0, $0))) } ?? "可用 --"
                let rangeStr: String = {
                    if let eff = t.effectiveRange(at: now) {
                        return String(format: "%.1f km（%@）", eff.km, eff.source.label)
                    }
                    return "--"
                }()
                let voltCur = "\(t.voltageV.map { String(format: "%.1f V", $0) } ?? "--") / \(t.currentA.map { String(format: "%.1f A", $0) } ?? "--")"
                let powerStr = t.powerW.map { String(format: "%.2f kW", $0 / 1000.0) } ?? "--"
                let rpmStr = t.rpm.map { "\($0) RPM" } ?? "--"
                let torqueStr = t.torqueNm.map { String(format: "%.1f Nm", $0) } ?? "--"
                let throttleStr = t.throttlePercent.map { "\($0)%" } ?? "--"
                let ctrlTempStr = t.controllerTempC.map { String(format: "%.0f℃", $0) } ?? "--"
                let batTempStr = (batteryFresh ? t.batteryTempC : nil).map { String(format: "%.0f℃", $0) } ?? "--"
                let tempDetail = t.motorTempC.map {
                    String(format: "控 %@ · 电 %@ · 机 %.0f℃", ctrlTempStr, batTempStr, $0)
                } ?? "控温 \(ctrlTempStr) · 电温 \(batTempStr)"
                let faultStr: String = {
                    if t.hasFault {
                        let dtc = t.motorDtcHex ?? "00000000"
                        return "告警 F\(t.sysFaultLevel)/W\(t.warnLevel) · DTC \(dtc)"
                    }
                    return t.warnLevel > 0 ? "提示等级 \(t.warnLevel)" : "正常（无故障）"
                }()
                let frameStr = t.matrixVersion.map {
                    "\(snap.totalFrames) 帧（校验错 \(snap.sumFailures) · 矩阵 v\($0)）"
                } ?? "\(snap.totalFrames) 帧（校验错 \(snap.sumFailures)）"

                var rows: [SettingsRow] = [
                    .info("车速", speedStr),
                    .info("档位 · 状态", gearMode),
                    .info("电量 / 续航", "\(socStr)（\(availStr)）· \(rangeStr)")
                ]
                if t.batterySpecText != nil || t.sohPercent != nil || t.soeWh != nil {
                    var specParts: [String] = []
                    if let spec = t.batterySpecText { specParts.append(spec) }
                    if let soh = t.sohPercent { specParts.append("SOH \(soh)%") }
                    if let soe = t.soeWh { specParts.append(String(format: "SoE %.0f Wh", soe)) }
                    rows.append(.info("电池规格 / 健康", specParts.joined(separator: " · ")))
                }
                rows.append(contentsOf: [
                    .info("电压 / 电流 / 功率", "\(voltCur) · \(powerStr)"),
                    .info("转速 / 扭矩 / 转把", "\(rpmStr) · \(torqueStr) · \(throttleStr)"),
                    .info("温度监测", tempDetail),
                    .info("故障诊断", faultStr),
                    .info("已解码帧", frameStr)
                ])
                sections.append(SettingsSection("实时总线车况", rows))
            }

            var scanActions: [SettingsRow] = [
                .action(snap.isScanning ? "停止扫描" : "扫描附近 OBD 蓝牙设备",
                        icon: (snap.isScanning ? "stop.circle.fill" : "magnifyingglass.circle.fill",
                               snap.isScanning ? .systemOrange : .systemBlue)) { [unowned self] in
                    if self.obdSnapshot.isScanning {
                        self.obdManager.stopScan()
                    } else {
                        self.obdManager.startScan(showAll: self.showAllBleSwitch.isOn)
                    }
                },
                .control("显示全部蓝牙设备（未过滤）", icon: ("line.3.horizontal.decrease.circle", .systemGray), showAllBleSwitch)
            ]
            sections.append(SettingsSection("扫描与配对", scanActions))

            if !snap.discovered.isEmpty {
                let deviceRows = snap.discovered.map { device -> SettingsRow in
                    var row = SettingsRow.action(device.name) { [unowned self] in
                        self.obdManager.bindAndConnect(id: device.id, name: device.name)
                    }
                    let tag = device.isLikelyMatch ? "极核 485" : "其他蓝牙"
                    row.subtitle = { "\(tag) · 信号 \(device.rssi) dBm · \(device.id.uuidString.prefix(8))" }
                    row.checked = { snap.boundUUID == device.id }
                    return row
                }
                sections.append(SettingsSection("发现的蓝牙设备", footer: "轻点设备即可绑定并自动订阅 FFE2 实时车况。", deviceRows))
            }

            return sections
        }
        controller.onAppear = { [weak self] in
            guard let self else { return }
            if self.obdSnapshot.boundUUID == nil && !self.obdSnapshot.isScanning {
                self.obdManager.startScan(showAll: self.showAllBleSwitch.isOn)
            }
        }
        controller.onLeave = { [weak self] in
            self?.obdManager.stopScan()
        }
        return controller
    }

    private func bluetoothAutoStartPage() -> SettingsPageController {
        let controller = page("车机蓝牙自动唤醒") { [unowned self] in
            let snap = self.btAutoStartManager.snapshot
            self.btAutoStartSwitch.isOn = snap.enabled
            self.showAllAutoWakeBleSwitch.isOn = snap.showAllBLE

            let bleDetail: String = {
                guard let name = snap.boundBLEName, snap.boundBLEUUID != nil else { return "未绑定" }
                return "\(name) · \(snap.bleConnected ? "已连接" : "待唤醒")"
            }()
            let classicDetail: String = {
                guard let name = snap.boundClassicName, snap.boundClassicUID != nil else { return "未绑定" }
                return "\(name) · \(snap.classicConnected ? "已连接" : "未连接")"
            }()

            var statusRows: [SettingsRow] = [
                .control("连接车机蓝牙自动启动 CarPlay", icon: ("bolt.horizontal.circle.fill", .systemBlue), self.btAutoStartSwitch),
                .info("BLE 唤醒设备", bleDetail),
                .info("经典蓝牙（音频/免提）", classicDetail)
            ]
            if let last = snap.lastTriggerDescription {
                statusRows.append(.info("最近触发", last))
            }
            if snap.hasAnyBinding {
                statusRows.append(.action("立即测试自动启动流程", icon: ("play.circle.fill", .systemGreen)) { [unowned self] in
                    self.handleAutoStartTrigger(reason: "手动测试蓝牙自动唤醒")
                })
            }

            var bleRows: [SettingsRow] = []
            let obdSnap = self.obdSnapshot
            if let obdID = obdSnap.boundUUID, obdID != snap.boundBLEUUID {
                let obdName = obdSnap.boundName ?? "极核 OBD"
                bleRows.append(.action("一键复用已绑定的 OBD 蓝牙（\(obdName)）", icon: ("link.badge.plus", .systemTeal)) { [unowned self] in
                    self.btAutoStartManager.bindBLE(id: obdID, name: obdName)
                })
            }
            bleRows.append(.action(
                snap.isScanningBLE ? "停止扫描 BLE 设备" : "扫描车机 BLE 蓝牙设备",
                icon: (snap.isScanningBLE ? "stop.circle.fill" : "magnifyingglass.circle.fill",
                       snap.isScanningBLE ? .systemOrange : .systemBlue)
            ) { [unowned self] in
                if self.btAutoStartManager.snapshot.isScanningBLE {
                    self.btAutoStartManager.stopBLEScan()
                } else {
                    self.btAutoStartManager.startBLEScan(showAll: self.showAllAutoWakeBleSwitch.isOn)
                }
            })
            bleRows.append(.control("显示全部 BLE 设备（未过滤）", icon: ("line.3.horizontal.decrease.circle", .systemGray), self.showAllAutoWakeBleSwitch))
            for device in snap.discoveredBLE {
                var row = SettingsRow.action(device.name) { [unowned self] in
                    self.btAutoStartManager.bindBLE(id: device.id, name: device.name)
                }
                let tag = device.isLikelyVehicle ? "极核/车辆候选" : "BLE 设备"
                row.subtitle = { "\(tag) · 信号 \(device.rssi) dBm · \(device.id.uuidString.prefix(8))" }
                row.checked = { snap.boundBLEUUID == device.id }
                bleRows.append(row)
            }
            if snap.boundBLEUUID != nil {
                bleRows.append(.action("解绑 BLE 自动唤醒设备", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                    self.btAutoStartManager.unbindBLE()
                })
            }

            var classicRows: [SettingsRow] = [
                .action("刷新已连接的系统蓝牙设备", icon: ("arrow.clockwise.circle.fill", .systemBlue)) { [unowned self] in
                    self.btAutoStartManager.refreshClassicDevices()
                }
            ]
            if snap.connectedClassicDevices.isEmpty {
                classicRows.append(.info("当前系统已连接蓝牙音频/免提", "暂无（请先在系统设置连入极核仪表蓝牙）"))
            } else {
                for device in snap.connectedClassicDevices {
                    var row = SettingsRow.action("绑定「\(device.name)」") { [unowned self] in
                        self.btAutoStartManager.bindClassic(uid: device.uid, name: device.name)
                    }
                    row.subtitle = { "通道类型：\(device.portType)" }
                    row.checked = {
                        (!device.uid.isEmpty && snap.boundClassicUID == device.uid)
                            || (snap.boundClassicName == device.name && snap.boundClassicUID != nil)
                    }
                    classicRows.append(row)
                }
            }
            if snap.boundClassicUID != nil {
                classicRows.append(.action("解绑经典蓝牙设备", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                    self.btAutoStartManager.unbindClassic()
                })
            }

            let shortcutGuide = """
            【ZYNPG_JH 蓝牙全自动 CarPlay 配置步骤】
            1. 打开苹果「快捷指令」App → 底部切换「自动化」→ 右上角「+」；
            2. 选择「蓝牙」→ 选中您的极核仪表蓝牙 → 勾选「已连接」与「立即运行」；
            3. 下一步添加 App 操作「启动极核 CarPlay」（或「打开 URL：zynpgjh://start」）。
            配置完成后，即便 App 被杀后台，连接车机蓝牙即可自动前台拉起并启动 CarPlay。
            """
            let shortcutRows: [SettingsRow] = [
                .action("打开系统「快捷指令」App", icon: ("wand.and.stars", .systemPurple)) {
                    if let url = URL(string: "shortcuts://") {
                        UIApplication.shared.open(url)
                    }
                },
                .action("复制快捷指令自动化步骤", icon: ("doc.on.doc", .systemBlue)) { [unowned self] in
                    UIPasteboard.general.string = shortcutGuide
                    self.alert("已复制配置步骤", "前往系统「快捷指令 › 自动化」选择车机蓝牙，添加「启动极核 CarPlay」操作即可实现杀后台全自动拉起。")
                }
            ]

            return [
                SettingsSection("自动唤醒状态", footer: "开启后，检测到已绑定车机 BLE 或经典蓝牙连接时，会自动切入极核 Wi-Fi 并启动 CarPlay。建议同时完成手机本地蓝牙广播授权，并允许通知以便在后台提醒一键进屏。", statusRows),
                SettingsSection("绑定车机 BLE 蓝牙（支持后台唤醒）", footer: "基于 iOS CoreBluetooth 后台状态恢复机制：手机开机或 App 处于后台时，BLE 一旦连接成功即可唤醒 App 自动启动（强杀后台后需重新打开一次或配合下方快捷指令）。", bleRows),
                SettingsSection("绑定车机经典蓝牙（系统蓝牙音频/免提）", footer: "若车辆未开放 BLE 唤醒广播，可先在 iOS「设置 › 蓝牙」连上极核车机，再回到此处点击绑定。", classicRows),
                SettingsSection("杀后台 / 锁屏全自动拉起（系统快捷指令）", footer: "已内置 App Intent「启动极核 CarPlay」及 URL Scheme「zynpgjh://start」。配好 iOS 快捷指令蓝牙自动化后，即使 App 完全被清理，上车连蓝牙也能立即前台启动 CarPlay。", shortcutRows)
            ]
        }
        controller.onAppear = { [weak self] in
            self?.btAutoStartManager.refreshClassicDevices()
        }
        controller.onLeave = { [weak self] in
            self?.btAutoStartManager.stopBLEScan()
        }
        return controller
    }

    private func wifiOtaPage() -> SettingsPageController {
        page("Wi-Fi 固件 OTA") { [unowned self] in
            let ota = ZeehoWiFiOTAClient.shared
            let cfg = ota.config
            let targetsText = cfg.supportedTargets.map(\.rawValue).joined(separator: " / ")
            return [
                SettingsSection(
                    "接口状态",
                    footer: "近场 Wi-Fi 固件升级通道与 LinkPhone 壁纸通道（:10950）、CarPlay 投屏通道（:10920）完全隔离。当前版本仅完成接口预留与防误刷门禁，实车升级功能默认关闭。",
                    [
                        .info("当前状态", ota.state.summaryText),
                        .info("功能开关", ota.isEnabled ? "已启用" : "未启用（安全锁定）"),
                        .info("目标地址", "\(cfg.host):\(cfg.port)"),
                        .info("支持节点", targetsText),
                        .info("安全策略", cfg.requireVerifiedSignature ? "强制签名校验（防回滚）" : "未校签")
                    ]
                ),
                SettingsSection("预留操作", [
                    .action("检测固件服务（未启用）", icon: ("antenna.radiowaves.left.and.right.slash", .systemGray)) { [unowned self] in
                        ota.probeEndpoint { result in
                            DispatchQueue.main.async {
                                switch result {
                                case let .success(ver):
                                    self.alert("Wi-Fi 固件服务在线", "车机版本：\(ver)")
                                case let .failure(err):
                                    self.alert("接口未启用", err.localizedDescription)
                                }
                            }
                        }
                    }
                ])
            ]
        }
    }

    private func ultraProbePage() -> SettingsPageController {
        page("副屏协议状态") { [unowned self] in
            let report = self.ultraProbeReport
            let proposed = report.proposedFeatures.isEmpty ? "尚未收到（请先启动一次 CarPlay 会话）" : report.proposedFeatures.joined(separator: ", ")
            let enabled = report.enabledFeatures.isEmpty ? "无" : report.enabledFeatures.joined(separator: ", ")
            let extra = report.extraStreamTypes.isEmpty ? "无" : report.extraStreamTypes.map(String.init).joined(separator: ", ")
            let cmds = report.observedCommands.isEmpty ? "暂无" : report.observedCommands.joined(separator: ", ")
            return [
                SettingsSection("CarPlay 副屏协商状态", footer: "启用苹果副屏地图（altScreen 111）后，iPhone 会同步下发一路实时仪表导航视频流；切换「融合地图仪表」模式即可将该流与极核 OBD 数据合成推送。", [
                    .info("副屏开关", report.altScreenEnabled ? "已开启" : "已关闭"),
                    .info("iPhone 提议功能", proposed),
                    .info("已回复启用功能", enabled),
                    .info("副屏流 type=111", report.altScreenRequested ? "已连接（收到 \(report.altScreenFrames) 帧）" : "未请求"),
                    .info("扩展流类型", extra),
                    .info("观测到的事件/命令", cmds)
                ]),
                SettingsSection([
                    .page("查看完整运行日志", icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() }
                ])
            ]
        }
    }

    private func audioRoutePage() -> SettingsPageController {
        let controller = page("音乐播放通道") { [unowned self] in
            let snap = self.audioRouteManager.snapshot
            let currentSection = SettingsSection("当前播放通道", [
                .info("当前输出设备", snap.portName),
                .info("通道归属与顺位", "\(snap.channel.title)（第 \(snap.rankIndex + 1) 优先级）"),
                .info("优先级状态", snap.statusText),
                .control("系统切换输出设备", icon: ("airplayaudio", .systemBlue), self.settingsAudioRoutePicker)
            ])

            var priorityRows: [SettingsRow] = snap.priority.enumerated().map { idx, channel in
                let tint: UIColor = idx == 0 ? .systemGreen : (idx == 1 ? .systemBlue : .systemGray)
                var row = SettingsRow.action("第 \(idx + 1) 优先级 · \(channel.title)", icon: (channel.sfSymbol, tint)) { [unowned self] in
                    if idx > 0 {
                        self.audioRouteManager.promoteChannel(at: idx)
                    }
                }
                row.subtitle = {
                    idx == 0 ? "最高优先 · \(channel.subtitle)" : "轻点上移为第 \(idx) 优先级 · \(channel.subtitle)"
                }
                row.checked = { snap.channel == channel }
                return row
            }
            if snap.priority != AudioOutputChannel.defaultPriority {
                priorityRows.append(.action("恢复默认顺序（耳机 > 车机 > 手机）", icon: ("arrow.counterclockwise", .systemBlue)) { [unowned self] in
                    self.audioRouteManager.resetDefaultPriority()
                })
            }
            let prioritySection = SettingsSection(
                "输出优先级排序（轻点上移）",
                footer: "默认顺序为「耳机 > 车机 > 手机」。受 iOS 系统音频沙盒限制，第三方 App 无法在后台静默强切其他音乐 App 的蓝牙 A2DP 设备；此优先级用于通道识别与状态提醒，轻点上方系统开关按钮可一键指定设备。",
                priorityRows
            )

            var sections = [currentSection, prioritySection]
            if !snap.isBuiltIn || self.audioRouteManager.hasDeviceTags {
                var calibrationRows: [SettingsRow] = []
                if !snap.isBuiltIn {
                    var asHeadphone = SettingsRow.action("将「\(snap.portName)」标记为耳机", icon: ("headphones", .systemGreen)) { [unowned self] in
                        self.audioRouteManager.tagCurrentDevice(as: .headphone)
                    }
                    asHeadphone.checked = { snap.channel == .headphone }
                    calibrationRows.append(asHeadphone)

                    var asCar = SettingsRow.action("将「\(snap.portName)」标记为车机", icon: ("car.fill", .systemBlue)) { [unowned self] in
                        self.audioRouteManager.tagCurrentDevice(as: .car)
                    }
                    asCar.checked = { snap.channel == .car }
                    calibrationRows.append(asCar)
                }
                if self.audioRouteManager.hasDeviceTags {
                    calibrationRows.append(.action("清除已保存的设备标记", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                        self.audioRouteManager.clearDeviceTags()
                    })
                }
                sections.append(SettingsSection("外接设备通道校准", footer: "若当前蓝牙设备名称未包含车机关键词，可手动指定其属于耳机还是车机通道。", calibrationRows))
            }
            return sections
        }
        controller.onAppear = { [weak self] in
            self?.audioRouteManager.refresh(logChange: false)
        }
        return controller
    }

    /// 应用市场专用日志页：按 市场 / 红果 / WorkBuddy / 按键 分类过滤。
    private func appLogPage() -> SettingsPageController {
        let filter = UISegmentedControl(items: ["全部", "市场", "红果", "WorkBuddy", "按键"])
        filter.selectedSegmentIndex = appLogFilterIndex
        filter.addTarget(self, action: #selector(appLogFilterChanged(_:)), for: .valueChanged)

        appLogView.isEditable = false
        appLogView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        appLogView.backgroundColor = .secondarySystemBackground
        appLogView.layer.cornerRadius = 12
        appLogView.heightAnchor.constraint(equalToConstant: 380).isActive = true

        let stack = UIStackView(arrangedSubviews: [filter, appLogView])
        stack.axis = .vertical
        stack.spacing = 8

        let controller = page("应用市场日志") { [unowned self] in
            [
                SettingsSection(footer: "每个应用独立分类，同时写入系统 os_log（subsystem: local.zynpg.jh.appmarket），可用 syslog 抓取。", [.view(stack)]),
                SettingsSection([
                    .action("复制当前分类日志", icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        UIPasteboard.general.string = AppDebugLog.shared.text(filter: self.selectedAppLogFilter())
                        self.alert("已复制", "当前分类日志已复制到剪贴板。")
                    },
                    .action("清空应用市场日志", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                        AppDebugLog.shared.clear()
                        self.refreshAppLogView()
                    }
                ])
            ]
        }
        controller.onAppear = { [unowned self] in self.refreshAppLogView() }
        return controller
    }

    private func selectedAppLogFilter() -> Set<AppLogCategory>? {
        guard appLogFilterIndex > 0 else { return nil }
        return [AppLogCategory.allCases[appLogFilterIndex - 1]]
    }

    @objc private func appLogFilterChanged(_ sender: UISegmentedControl) {
        appLogFilterIndex = sender.selectedSegmentIndex
        refreshAppLogView()
    }

    private func refreshAppLogView() {
        appLogView.text = AppDebugLog.shared.text(filter: selectedAppLogFilter())
        if !appLogView.text.isEmpty {
            appLogView.scrollRangeToVisible(NSRange(location: appLogView.text.utf16.count - 1, length: 1))
        }
    }

    private func logPage() -> SettingsPageController {
        let controller = page("运行日志") { [unowned self] in
            [
                SettingsSection(footer: "最近 200 条，不含 Wi-Fi 密码和 MFi 私钥。", [.view(logView)]),
                SettingsSection([
                    .action("复制日志", icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        self.copyLog()
                        self.alert("已复制", "日志已复制到剪贴板。")
                    },
                    .action("清空日志", icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                        self.clearLog()
                    }
                ])
            ]
        }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty {
                self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1))
            }
        }
        return controller
    }
}

private final class ConnectionStepView: UIView {
    enum State {
        case pending, active, done, failed
    }

    private let index: Int
    private let circle = UIView()
    private let numberLabel = UILabel()
    private let checkIcon = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()

    func setTitle(_ title: String) { titleLabel.text = title }

    init(index: Int, title: String) {
        self.index = index
        super.init(frame: .zero)

        circle.translatesAutoresizingMaskIntoConstraints = false
        circle.layer.cornerRadius = 14
        circle.layer.borderWidth = 1.5
        circle.widthAnchor.constraint(equalToConstant: 28).isActive = true
        circle.heightAnchor.constraint(equalToConstant: 28).isActive = true

        numberLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
        numberLabel.text = "\(index)"
        numberLabel.textAlignment = .center
        numberLabel.translatesAutoresizingMaskIntoConstraints = false

        checkIcon.contentMode = .scaleAspectFit
        checkIcon.tintColor = .white
        checkIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        checkIcon.translatesAutoresizingMaskIntoConstraints = false

        spinner.hidesWhenStopped = true
        spinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        circle.addSubview(numberLabel)
        circle.addSubview(checkIcon)
        circle.addSubview(spinner)
        NSLayoutConstraint.activate([
            numberLabel.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            numberLabel.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            checkIcon.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            checkIcon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: circle.centerYAnchor)
        ])

        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 1
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.8

        let stack = UIStackView(arrangedSubviews: [circle, titleLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        apply(state: .pending)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(state: State) {
        switch state {
        case .pending:
            circle.backgroundColor = .clear
            circle.layer.borderColor = UIColor.tertiaryLabel.withAlphaComponent(0.45).cgColor
            numberLabel.isHidden = false
            numberLabel.textColor = .secondaryLabel
            checkIcon.isHidden = true
            spinner.stopAnimating()
            titleLabel.textColor = .secondaryLabel
        case .active:
            circle.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.14)
            circle.layer.borderColor = UIColor.systemOrange.cgColor
            numberLabel.isHidden = true
            checkIcon.isHidden = true
            spinner.color = .systemOrange
            spinner.startAnimating()
            titleLabel.textColor = .systemOrange
        case .done:
            circle.backgroundColor = .systemGreen
            circle.layer.borderColor = UIColor.systemGreen.cgColor
            numberLabel.isHidden = true
            checkIcon.image = UIImage(systemName: "checkmark")
            checkIcon.isHidden = false
            spinner.stopAnimating()
            titleLabel.textColor = .label
        case .failed:
            circle.backgroundColor = .systemRed
            circle.layer.borderColor = UIColor.systemRed.cgColor
            numberLabel.isHidden = true
            checkIcon.image = UIImage(systemName: "xmark")
            checkIcon.isHidden = false
            spinner.stopAnimating()
            titleLabel.textColor = .systemRed
        }
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        settingsDismissed()
    }
}

extension ReceiverViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        do {
            let imported = try AccessoryIdentityStore.importFromURLs(urls)
            identity = imported
            identitySourceLabel = AccessoryIdentityStore.Source.keychainCustom.shortLabel
            if !running && !waitingForNetwork { applyUIState(animated: false) }
            log(AccessoryIdentityStore.Source.keychainCustom.logMessage)
            reloadVisibleSettings()
            alert("证书导入成功", "外部 MFi 证书已通过 ECDSA P-256 自检并存入本机 Keychain。")
        } catch let error as AccessoryIdentityStore.StoreError {
            if case .partialSelection(let hint) = error {
                reloadVisibleSettings()
                alert("请继续选择配对文件", hint)
                return
            }
            log("导入 MFi 证书失败：\(error.localizedDescription)")
            alert("证书导入失败", error.localizedDescription)
        } catch {
            log("导入 MFi 证书失败：\(error.localizedDescription)")
            alert("证书导入失败", error.localizedDescription)
        }
    }
}
