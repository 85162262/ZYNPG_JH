import Foundation

struct FusionMenuItem: Equatable, Sendable {
    let title: String
    let detail: String
    let badge: String?
}

struct FusionOverlayState: Equatable, Sendable {
    let audioSummary: String
    let audioChannel: AudioOutputChannel
    let audioIsTopPriority: Bool
    let menuOpen: Bool
    let selectedIndex: Int
    let menuItems: [FusionMenuItem]
    let toastText: String?

    static let empty = FusionOverlayState(
        audioSummary: "耳机 · 默认",
        audioChannel: .headphone,
        audioIsTopPriority: true,
        menuOpen: false,
        selectedIndex: 0,
        menuItems: [],
        toastText: nil
    )
}

enum FusionQuickAction: Int, CaseIterable, Sendable {
    case playPause = 0
    case cycleAudioPriority = 1
    case openSystemAudioPicker = 2
    case calibrateBluetoothDevice = 3
    case toggleClusterLayout = 4
    case returnToCarPlay = 5

    var title: String {
        switch self {
        case .playPause: "播放 / 暂停音乐"
        case .cycleAudioPriority: "切换音频输出优先级"
        case .openSystemAudioPicker: "打开系统音频切换"
        case .calibrateBluetoothDevice: "校准当前蓝牙归属"
        case .toggleClusterLayout: "切换仪表样式"
        case .returnToCarPlay: "返回 CarPlay 主屏"
        }
    }
}

enum FusionHandleEffect: Sendable {
    case none
    case sendCarPlay(CarPlayControl)
    case switchMode(ReceiverConfiguration.UltraDisplayMode, reason: String)
    case presentSystemAudioPicker
}

enum FusionHandleResult: Sendable {
    case consumed(FusionHandleEffect)
    case passthrough
}

/// Manages handlebar shortcut state, quick-control overlay menu, and transient toasts
/// inside `.fusionMap` and `.fullCluster` dashboard modes.
final class FusionDashboardController: @unchecked Sendable {
    private static let menuTimeout: TimeInterval = 10.0
    private static let toastDuration: TimeInterval = 2.2

    private static let priorityPresets: [[AudioOutputChannel]] = [
        [.headphone, .car, .phone],
        [.car, .headphone, .phone],
        [.phone, .headphone, .car]
    ]

    private let lock = NSLock()
    private var menuOpen = false
    private var selectedIndex = 0
    private var menuExpiresAt: TimeInterval = 0
    private var toastText: String?
    private var toastExpiresAt: TimeInterval = 0

    func closeMenu() {
        lock.withLock {
            menuOpen = false
            menuExpiresAt = 0
        }
    }

    func showToast(_ message: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            toastText = message
            toastExpiresAt = now + Self.toastDuration
        }
    }

    func handle(
        _ control: CarPlayControl,
        currentMode: ReceiverConfiguration.UltraDisplayMode,
        audioManager: AudioRouteManager?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FusionHandleResult {
        guard currentMode == .fusionMap || currentMode == .fullCluster else {
            return .passthrough
        }

        let isOpen: Bool = lock.withLock {
            if menuOpen && now >= menuExpiresAt {
                menuOpen = false
                menuExpiresAt = 0
            }
            return menuOpen
        }

        if !isOpen {
            switch control {
            case .select:
                lock.withLock {
                    menuOpen = true
                    selectedIndex = 0
                    menuExpiresAt = now + Self.menuTimeout
                }
                return .consumed(.none)
            case .knobPrevious:
                showToast("⏮ 上一曲", now: now)
                return .consumed(.sendCarPlay(.previous))
            case .knobNext:
                showToast("⏭ 下一曲", now: now)
                return .consumed(.sendCarPlay(.next))
            case .back, .home:
                return .consumed(.switchMode(.overlayBar, reason: "把件返回 CarPlay 主屏"))
            default:
                return .passthrough
            }
        }

        let count = FusionQuickAction.allCases.count
        switch control {
        case .knobPrevious:
            lock.withLock {
                selectedIndex = (selectedIndex - 1 + count) % count
                menuExpiresAt = now + Self.menuTimeout
            }
            return .consumed(.none)
        case .knobNext:
            lock.withLock {
                selectedIndex = (selectedIndex + 1) % count
                menuExpiresAt = now + Self.menuTimeout
            }
            return .consumed(.none)
        case .back:
            closeMenu()
            return .consumed(.none)
        case .home:
            closeMenu()
            return .consumed(.switchMode(.overlayBar, reason: "把件返回 CarPlay 主屏"))
        case .select:
            let idx = lock.withLock { () -> Int in
                menuExpiresAt = now + Self.menuTimeout
                return min(max(0, selectedIndex), count - 1)
            }
            let action = FusionQuickAction.allCases[idx]
            return executeAction(action, currentMode: currentMode, audioManager: audioManager, now: now)
        default:
            return .passthrough
        }
    }

    func renderSnapshot(
        mode: ReceiverConfiguration.UltraDisplayMode,
        audioManager: AudioRouteManager?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FusionOverlayState {
        let audioSnap = audioManager?.snapshot
        let audioSummary = audioSnap?.summaryText ?? "耳机 · 默认"
        let audioChannel = audioSnap?.channel ?? .headphone
        let audioIsTop = audioSnap?.isTopPriority ?? true

        let (isOpen, idx, activeToast) = lock.withLock { () -> (Bool, Int, String?) in
            if menuOpen && now >= menuExpiresAt {
                menuOpen = false
                menuExpiresAt = 0
            }
            if let text = toastText, now >= toastExpiresAt {
                toastText = nil
                toastExpiresAt = 0
            } else if toastText != nil {
                return (menuOpen, selectedIndex, toastText)
            }
            return (menuOpen, selectedIndex, nil)
        }

        let items: [FusionMenuItem]
        if isOpen {
            let priorityText = audioSnap?.prioritySummaryText ?? "耳机 > 车机 > 手机"
            let devDetail: String
            if let audioSnap, !audioSnap.isBuiltIn {
                devDetail = "\(audioSnap.portName) → 当前为\(audioSnap.channel.title)"
            } else {
                devDetail = "当前使用手机扬声器（外接蓝牙时可校准）"
            }
            let nextModeTitle = (mode == .fusionMap) ? "全屏数字仪表" : "融合地图仪表"
            items = FusionQuickAction.allCases.map { action in
                switch action {
                case .playPause:
                    return FusionMenuItem(title: action.title, detail: "控制当前媒体播放/暂停", badge: "媒体")
                case .cycleAudioPriority:
                    return FusionMenuItem(title: action.title, detail: priorityText, badge: audioSnap?.priority.first?.title)
                case .openSystemAudioPicker:
                    return FusionMenuItem(title: action.title, detail: "需手机亮屏前台时呼出 iOS 路由面板", badge: audioChannel.title)
                case .calibrateBluetoothDevice:
                    return FusionMenuItem(title: action.title, detail: devDetail, badge: audioSnap?.isBuiltIn == false ? "校准" : nil)
                case .toggleClusterLayout:
                    return FusionMenuItem(title: action.title, detail: "切换至「\(nextModeTitle)」", badge: nil)
                case .returnToCarPlay:
                    return FusionMenuItem(title: action.title, detail: "切回 CarPlay + 悬浮条模式", badge: nil)
                }
            }
        } else {
            items = []
        }

        return FusionOverlayState(
            audioSummary: audioSummary,
            audioChannel: audioChannel,
            audioIsTopPriority: audioIsTop,
            menuOpen: isOpen,
            selectedIndex: idx,
            menuItems: items,
            toastText: activeToast
        )
    }

    // MARK: - Helpers

    private func executeAction(
        _ action: FusionQuickAction,
        currentMode: ReceiverConfiguration.UltraDisplayMode,
        audioManager: AudioRouteManager?,
        now: TimeInterval
    ) -> FusionHandleResult {
        switch action {
        case .playPause:
            showToast("⏯ 播放 / 暂停", now: now)
            return .consumed(.sendCarPlay(.playPause))
        case .cycleAudioPriority:
            guard let audioManager else {
                showToast("音频管理器未就绪", now: now)
                return .consumed(.none)
            }
            let currentOrder = audioManager.snapshot.priority
            let currentPresetIndex = Self.priorityPresets.firstIndex(of: currentOrder) ?? -1
            let nextOrder = Self.priorityPresets[(currentPresetIndex + 1) % Self.priorityPresets.count]
            audioManager.setPriorityOrder(nextOrder)
            showToast("优先级：\(audioManager.snapshot.prioritySummaryText)", now: now)
            return .consumed(.none)
        case .openSystemAudioPicker:
            return .consumed(.presentSystemAudioPicker)
        case .calibrateBluetoothDevice:
            guard let audioManager else {
                showToast("音频管理器未就绪", now: now)
                return .consumed(.none)
            }
            let snap = audioManager.snapshot
            guard !snap.isBuiltIn else {
                showToast("当前为手机扬声器，无需校准", now: now)
                return .consumed(.none)
            }
            let target: AudioOutputChannel = (snap.channel == .headphone) ? .car : .headphone
            audioManager.tagCurrentDevice(as: target)
            showToast("已将「\(snap.portName)」标记为\(target.title)", now: now)
            return .consumed(.none)
        case .toggleClusterLayout:
            closeMenu()
            let nextMode: ReceiverConfiguration.UltraDisplayMode = (currentMode == .fusionMap) ? .fullCluster : .fusionMap
            return .consumed(.switchMode(nextMode, reason: "把件切换仪表样式：\(nextMode.title)"))
        case .returnToCarPlay:
            closeMenu()
            return .consumed(.switchMode(.overlayBar, reason: "把件返回 CarPlay 主屏"))
        }
    }
}
