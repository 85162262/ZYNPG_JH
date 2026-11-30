import Foundation

enum ZeehoKeyEvent: Equatable {
    case pxcButton(code: Int, type: Int)
    case systemKey(keyValue: Int16)
    case switchFront
}

enum ZeehoCustomLeftDoubleTapAction: Int, CaseIterable {
    case playPause = 0
    case hookSwitch = 1
    case disabled = 2
    case toggleUltraCluster = 3

    var title: String {
        switch self {
        case .playPause: "播放 / 暂停"
        case .hookSwitch: "接听 / 挂断电话"
        case .disabled: "关闭（单击无延迟）"
        case .toggleUltraCluster: "切换 Ultra 全屏仪表"
        }
    }

    var control: CarPlayControl? {
        switch self {
        case .playPause: .playPause
        case .hookSwitch: .hookSwitch
        case .disabled: nil
        case .toggleUltraCluster: .toggleUltraCluster
        }
    }

    var buttonAction: ZeehoButtonAction {
        switch self {
        case .playPause: .playPause
        case .hookSwitch: .hookSwitch
        case .disabled: .none
        case .toggleUltraCluster: .toggleUltraCluster
        }
    }
}

enum ZeehoButtonAction: String, CaseIterable, Codable, Sendable {
    case none
    case home
    case back
    case select
    case knobPrevious
    case knobNext
    case previous
    case next
    case playPause
    case siri
    case hookSwitch
    case toggleUltraCluster
    case openAppMarket

    var title: String {
        switch self {
        case .none: "无动作（关闭）"
        case .home: "CarPlay 主页"
        case .back: "返回 / 退出仪表"
        case .select: "确认 / 快捷菜单 (SET)"
        case .knobPrevious: "上一项 / 菜单上移"
        case .knobNext: "下一项 / 菜单下移"
        case .previous: "上一曲"
        case .next: "下一曲"
        case .playPause: "播放 / 暂停音乐"
        case .siri: "唤醒 Siri"
        case .hookSwitch: "接听 / 挂断电话"
        case .toggleUltraCluster: "切换融合地图仪表"
        case .openAppMarket: "打开 / 关闭应用市场"
        }
    }

    var shortLabel: String {
        switch self {
        case .none: "无"
        case .home: "主页"
        case .back: "返回"
        case .select: "确认"
        case .knobPrevious: "上移"
        case .knobNext: "下移"
        case .previous: "上一曲"
        case .next: "下一曲"
        case .playPause: "播/停"
        case .siri: "Siri"
        case .hookSwitch: "通话"
        case .toggleUltraCluster: "融合屏"
        case .openAppMarket: "应用市场"
        }
    }

    var control: CarPlayControl? {
        switch self {
        case .none: nil
        case .home: .home
        case .back: .back
        case .select: .select
        case .knobPrevious: .knobPrevious
        case .knobNext: .knobNext
        case .previous: .previous
        case .next: .next
        case .playPause: .playPause
        case .siri: .siri
        case .hookSwitch: .hookSwitch
        case .toggleUltraCluster: .toggleUltraCluster
        case .openAppMarket: .openAppMarket
        }
    }
}

struct ZeehoKeyMapConfig: Equatable, Codable, Sendable {
    private static let storageKey = "zeehoKeyMapConfigV2"
    private static let migratedKey = "zeehoKeyMapConfigV3"
    private static let legacyDoubleTapKey = "zeehoCustomLeftDoubleTapAction"

    /// 默认把 `*` 短按留给应用市场：极核把件只有上/下/SET/BACK，
    /// 这是仪表上唯一能用按键打开的入口；默认给“主页”会让用户找不到市场。
    var customShort: ZeehoButtonAction = .openAppMarket
    var customDouble: ZeehoButtonAction = .playPause
    var customLong: ZeehoButtonAction = .siri
    var upAction: ZeehoButtonAction = .knobPrevious
    var downAction: ZeehoButtonAction = .knobNext
    var setAction: ZeehoButtonAction = .select
    var backAction: ZeehoButtonAction = .back

    static let defaults = ZeehoKeyMapConfig()

    static func load(defaults: UserDefaults = .standard) -> ZeehoKeyMapConfig {
        var config: ZeehoKeyMapConfig
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(ZeehoKeyMapConfig.self, from: data) {
            config = decoded
        } else {
            config = ZeehoKeyMapConfig.defaults
            if let legacyRaw = defaults.object(forKey: legacyDoubleTapKey) as? Int,
               let legacy = ZeehoCustomLeftDoubleTapAction(rawValue: legacyRaw) {
                config.customDouble = legacy.buttonAction
            }
        }
        // V3 一次性升级：老配置里 `*` 短按是旧默认值“CarPlay 主页”，等于没有市场入口。
        // 只把仍等于旧默认值的那一档改成“打开应用市场”，其它自定义键位保持不动。
        if !defaults.bool(forKey: migratedKey) {
            if config.customShort == .home { config.customShort = .openAppMarket }
            defaults.set(true, forKey: migratedKey)
            config.save(defaults: defaults)
        }
        return config
    }

    func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    var summaryText: String {
        if customDouble == .none {
            return "* 短按·\(customShort.shortLabel) · 长按·\(customLong.shortLabel)"
        }
        return "* 双击·\(customDouble.shortLabel)"
    }
}

/// 极核（EasyConnect / CarbitLink）物理把件按键手势状态机：
/// - 上(`0x1050`) / 下(`0x1051`)：默认焦点的上/下移动（映射为上/下移动时按下即发 + 0.4s 后连发）
/// - SET(`0x1070`)：默认确认 / 融合界面快捷菜单
/// - BACK(`0x0414`)：默认返回（带 0.55s 松开回声抑制）
/// - `*` 自定义键(`0x1030`)：支持短按 / 双击 / 长按 0.45s 分别映射动作
final class ZeehoKeyTranslator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.zynpg.jh.key-translator")
    private var keyMap: ZeehoKeyMapConfig
    private let echoWindow: TimeInterval
    private let onControl: ((CarPlayControl) -> Void)?
    private let onLog: ((String) -> Void)?

    private var pendingSystemKeyEcho: (key: Int16, at: TimeInterval)?
    private var pendingSwitchFrontEcho: TimeInterval?

    // 上/下键长按连发定时器
    private var heldRepeatCode: Int?
    private var repeatTimer: DispatchSourceTimer?
    private var repeatCount = 0

    // `*` 自定义键 (0x1030)：短按 / 长按 / 可选双击
    private var customLeftDown = false
    private var customLeftLongFired = false
    private var customLeftLongWork: DispatchWorkItem?
    private var customLeftSingleTapWork: DispatchWorkItem?

    private static let repeatDelay: TimeInterval = 0.40
    private static let repeatInterval: TimeInterval = 0.15
    private static let maximumRepeatCount = 30
    private static let customLeftLongDelay: TimeInterval = 0.45
    private static let doubleTapWindow: TimeInterval = 0.28

    init(keyMap: ZeehoKeyMapConfig = .defaults,
         echoWindow: TimeInterval = 0.55,
         onControl: ((CarPlayControl) -> Void)? = nil,
         onLog: ((String) -> Void)? = nil) {
        self.keyMap = keyMap
        self.echoWindow = echoWindow
        self.onControl = onControl
        self.onLog = onLog
    }

    convenience init(doubleTapAction: ZeehoCustomLeftDoubleTapAction,
                     echoWindow: TimeInterval = 0.55,
                     onControl: ((CarPlayControl) -> Void)? = nil,
                     onLog: ((String) -> Void)? = nil) {
        var map = ZeehoKeyMapConfig.defaults
        map.customDouble = doubleTapAction.buttonAction
        self.init(keyMap: map, echoWindow: echoWindow, onControl: onControl, onLog: onLog)
    }

    func updateKeyMap(_ newMap: ZeehoKeyMapConfig) {
        queue.async { [weak self] in
            self?.keyMap = newMap
        }
    }

    func handle(_ event: ZeehoKeyEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        queue.async { [weak self] in
            self?.process(event, now: now)
        }
    }

    func reset() {
        queue.async { [weak self] in
            self?.resetState()
        }
    }

    deinit {
        repeatTimer?.cancel()
        repeatTimer = nil
        customLeftLongWork?.cancel()
        customLeftLongWork = nil
        customLeftSingleTapWork?.cancel()
        customLeftSingleTapWork = nil
    }

    private func resetState() {
        stopRepeatTimer()
        customLeftDown = false
        customLeftLongFired = false
        customLeftLongWork?.cancel()
        customLeftLongWork = nil
        customLeftSingleTapWork?.cancel()
        customLeftSingleTapWork = nil
        pendingSystemKeyEcho = nil
        pendingSwitchFrontEcho = nil
    }

    private func process(_ event: ZeehoKeyEvent, now: TimeInterval) {
        switch event {
        case let .pxcButton(code, type):
            handlePXCButton(code: code, type: type)

        case let .systemKey(keyValue):
            let hexValue = String(format: "0x%04X", UInt16(bitPattern: keyValue))
            if let pending = pendingSystemKeyEcho,
               pending.key == keyValue,
               now - pending.at <= echoWindow {
                pendingSystemKeyEcho = nil
                onLog?("极核系统键 \(hexValue)（\(keyValue)）已抑制配对松开回声")
                return
            }
            pendingSystemKeyEcho = (keyValue, now)
            if let mapped = mapSystemKey(keyValue) {
                onLog?("极核系统键 \(hexValue)（\(keyValue)）→ \(mapped.title)")
                onControl?(mapped)
            } else {
                onLog?("极核未知系统键 \(hexValue)（\(keyValue)）")
            }

        case .switchFront:
            if let pendingAt = pendingSwitchFrontEcho, now - pendingAt <= echoWindow {
                pendingSwitchFrontEcho = nil
                onLog?("极核切回前台 (0x10490) 已抑制配对松开回声")
                return
            }
            pendingSwitchFrontEcho = now
            onLog?("极核切回前台 (0x10490) → \(CarPlayControl.home.title)")
            onControl?(.home)
        }
    }

    private func handlePXCButton(code: Int, type: Int) {
        if code == 0x1030 {
            handleCustomLeftButton(type: type)
            return
        }

        let hexCode = String(format: "0x%04X", code)
        if type == 0 {
            if heldRepeatCode == code { stopRepeatTimer() }
            onLog?("极核按键松开 \(hexCode)（\(code)，type=0）")
            return
        }

        guard type == 2 || type == 1 else {
            onLog?("极核按键事件 \(hexCode)（\(code)，type=\(type)）未触发控制")
            return
        }

        if code == 0x1050 || code == 0x1051 {
            guard let mapped = mapPXCButton(code) else {
                onLog?("极核按键按下 \(hexCode)（\(code)，type=\(type)）→ 无动作")
                return
            }
            onLog?("极核按键按下 \(hexCode)（\(code)，type=\(type)）→ \(mapped.title)")
            onControl?(mapped)
            if mapped == .knobPrevious || mapped == .knobNext {
                startRepeatTimer(code: code, control: mapped)
            }
            return
        }

        if let direction = repeatableDirection(for: code) {
            onLog?("极核按键按下 \(hexCode)（\(code)，type=\(type)）→ \(direction.title)")
            onControl?(direction)
            startRepeatTimer(code: code, control: direction)
            return
        }

        if let mapped = mapPXCButton(code) {
            onLog?("极核按键按下 \(hexCode)（\(code)，type=\(type)）→ \(mapped.title)")
            onControl?(mapped)
        } else {
            onLog?("极核按键按下 \(hexCode)（\(code)，type=\(type)）暂无对应 CarPlay 动作")
        }
    }

    private func handleCustomLeftButton(type: Int) {
        if type == 0 {
            customLeftLongWork?.cancel()
            customLeftLongWork = nil
            guard customLeftDown else {
                onLog?("极核 * 键松开 0x1030（type=0）")
                return
            }
            customLeftDown = false
            if customLeftLongFired {
                customLeftLongFired = false
                onLog?("极核 * 键松开 0x1030（type=0）")
                return
            }

            guard let doubleControl = keyMap.customDouble.control else {
                if let shortControl = keyMap.customShort.control {
                    onLog?("极核 * 键短按 0x1030 → \(shortControl.title)")
                    onControl?(shortControl)
                } else {
                    onLog?("极核 * 键短按 0x1030 → 无动作")
                }
                return
            }

            _ = doubleControl
            customLeftSingleTapWork?.cancel()
            let singleTap = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.customLeftSingleTapWork = nil
                if let shortControl = self.keyMap.customShort.control {
                    self.onLog?("极核 * 键短按 0x1030 → \(shortControl.title)")
                    self.onControl?(shortControl)
                } else {
                    self.onLog?("极核 * 键短按 0x1030 → 无动作")
                }
            }
            customLeftSingleTapWork = singleTap
            queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: singleTap)
            return
        }

        guard type == 2 || type == 1 else {
            onLog?("极核 * 键事件 0x1030（type=\(type)）未触发控制")
            return
        }
        guard !customLeftDown else { return }
        customLeftDown = true

        if let pendingSingleTap = customLeftSingleTapWork,
           let doubleControl = keyMap.customDouble.control {
            pendingSingleTap.cancel()
            customLeftSingleTapWork = nil
            customLeftLongFired = true
            onLog?("极核 * 键双击 0x1030 → \(doubleControl.title)")
            onControl?(doubleControl)
            return
        }

        customLeftLongFired = false
        customLeftLongWork?.cancel()
        let longPress = DispatchWorkItem { [weak self] in
            guard let self, self.customLeftDown else { return }
            self.customLeftLongFired = true
            self.customLeftLongWork = nil
            if let longControl = self.keyMap.customLong.control {
                self.onLog?("极核 * 键长按 0x1030 → \(longControl.title)")
                self.onControl?(longControl)
            } else {
                self.onLog?("极核 * 键长按 0x1030 → 无动作")
            }
        }
        customLeftLongWork = longPress
        queue.asyncAfter(deadline: .now() + Self.customLeftLongDelay, execute: longPress)
    }

    private func startRepeatTimer(code: Int, control: CarPlayControl) {
        stopRepeatTimer()
        heldRepeatCode = code
        repeatCount = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.repeatDelay, repeating: Self.repeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.heldRepeatCode == code else { return }
            self.repeatCount += 1
            if self.repeatCount > Self.maximumRepeatCount {
                self.stopRepeatTimer()
                return
            }
            if self.repeatCount == 1 {
                self.onLog?(String(format: "极核按键长按连发 0x%04X → %@", code, control.title))
            }
            self.onControl?(control)
        }
        repeatTimer = timer
        timer.resume()
    }

    private func stopRepeatTimer() {
        repeatTimer?.cancel()
        repeatTimer = nil
        heldRepeatCode = nil
        repeatCount = 0
    }

    private func repeatableDirection(for code: Int) -> CarPlayControl? {
        switch code {
        case 0x1090: .knobPrevious
        case 0x1091: .knobNext
        default: nil
        }
    }

    private func mapPXCButton(_ code: Int) -> CarPlayControl? {
        switch code {
        case 0x1050: keyMap.upAction.control
        case 0x1051: keyMap.downAction.control
        case 0x1070: keyMap.setAction.control
        case 0x1060: .select
        case 0x1010, 0x1040, 0x1080: .home
        case 0x1020: .back
        // 真机的 BACK / HOME 走 0x20 系统键帧；局域网模拟器把 0x0414 / 0x0412 当 PXC 按键发，
        // 这里同样接住，否则模拟器上返回键毫无反应。
        case 0x0414: keyMap.backAction.control
        case 0x0412: .home
        case 0x1041: .next
        case 0x1042: .previous
        case 0x1043, 0x1047: .playPause
        case 0x1092, 0x10A2: .hookSwitch
        default: nil
        }
    }

    private func mapSystemKey(_ keyValue: Int16) -> CarPlayControl? {
        switch keyValue {
        case 0x0412: .home
        case 0x0414: keyMap.backAction.control
        default: nil
        }
    }
}
