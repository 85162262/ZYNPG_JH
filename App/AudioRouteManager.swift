import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Logical music/navigation audio output buckets, ordered by default user priority:
/// headphones (helmet / AirPods / wired) > car audio (vehicle Bluetooth / CarAudio) > iPhone speaker.
enum AudioOutputChannel: String, CaseIterable, Codable, Sendable {
    case headphone = "headphone"
    case car = "car"
    case phone = "phone"

    static let defaultPriority: [AudioOutputChannel] = [.headphone, .car, .phone]

    var title: String {
        switch self {
        case .headphone: "耳机"
        case .car: "车机"
        case .phone: "手机"
        }
    }

    var subtitle: String {
        switch self {
        case .headphone: "蓝牙头盔耳机 / AirPods / 有线耳机"
        case .car: "车载 / 仪表蓝牙音频 (CarAudio)"
        case .phone: "iPhone 扬声器 / 听筒"
        }
    }

    var sfSymbol: String {
        switch self {
        case .headphone: "headphones"
        case .car: "car.fill"
        case .phone: "iphone"
        }
    }
}

struct AudioRouteSnapshot: Equatable, Sendable {
    let portName: String
    let portUID: String
    let portTypeRaw: String
    let isBuiltIn: Bool
    let channel: AudioOutputChannel
    let priority: [AudioOutputChannel]

    var rankIndex: Int {
        priority.firstIndex(of: channel) ?? (priority.count - 1)
    }

    var isTopPriority: Bool {
        rankIndex == 0
    }

    var summaryText: String {
        "\(channel.title) · \(portName)"
    }

    var prioritySummaryText: String {
        priority.map(\.title).joined(separator: " > ")
    }

    var statusText: String {
        if isTopPriority {
            return "符合第 1 优先级（\(channel.title)）"
        }
        return "当前为第 \(rankIndex + 1) 优先级（\(channel.title)），首选为\(priority[0].title)"
    }
}

/// Monitors the active iOS audio output route and persists the user's preferred priority order
/// plus manual device-type overrides (for Bluetooth peripherals whose names do not identify car vs headset).
final class AudioRouteManager: @unchecked Sendable {
    private static let priorityDefaultsKey = "audioOutputPriorityOrder"
    private static let overridesDefaultsKey = "audioOutputDeviceOverrides"

    private static let vehicleKeywords = [
        "zeeho", "cfmoto", "极核", "春风", "car", "carplay", "auto", "sync",
        "bmw", "audi", "benz", "mercedes", "tesla", "byd", "honda", "yamaha",
        "kawasaki", "ducati", "ktm", "vespa", "ninebot", "niu", "车机", "车载", "仪表"
    ]

    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var priorityOrder: [AudioOutputChannel]
    private var deviceOverrides: [String: AudioOutputChannel]
    private var currentSnapshot: AudioRouteSnapshot

    var onSnapshotChanged: ((AudioRouteSnapshot) -> Void)?
    var onLog: ((String) -> Void)?

    var snapshot: AudioRouteSnapshot {
        lock.withLock { currentSnapshot }
    }

    var hasDeviceTags: Bool {
        lock.withLock { !deviceOverrides.isEmpty }
    }

    init(defaults: UserDefaults = .standard) {
        let loadedPriority = Self.loadPriorityOrder(from: defaults)
        let loadedOverrides = Self.loadDeviceOverrides(from: defaults)
        self.priorityOrder = loadedPriority
        self.deviceOverrides = loadedOverrides
        self.currentSnapshot = Self.inspectSystemRoute(priority: loadedPriority, overrides: loadedOverrides)
    }

    deinit {
        stopMonitoring()
    }

    func startMonitoring() {
        let center = NotificationCenter.default
        let alreadyObserving = lock.withLock { observer != nil }
        guard !alreadyObserving else {
            refresh(logChange: false)
            return
        }
        let token = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            self?.refresh(logChange: true)
        }
        lock.withLock { observer = token }
        refresh(logChange: false)
    }

    func stopMonitoring() {
        let token = lock.withLock { () -> NSObjectProtocol? in
            let existing = observer
            observer = nil
            return existing
        }
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refresh(logChange: Bool = false) {
        let (previous, next) = lock.withLock { () -> (AudioRouteSnapshot, AudioRouteSnapshot) in
            let prev = currentSnapshot
            let inspected = Self.inspectSystemRoute(priority: priorityOrder, overrides: deviceOverrides)
            currentSnapshot = inspected
            return (prev, inspected)
        }
        guard next != previous else { return }
        if logChange {
            emitLog("音频输出切换：\(next.summaryText)（\(next.statusText)）")
        }
        notifySnapshot(next)
    }

    func promoteChannel(at index: Int) {
        let (updated, changed) = lock.withLock { () -> (AudioRouteSnapshot, Bool) in
            guard index > 0 && index < priorityOrder.count else {
                return (currentSnapshot, false)
            }
            priorityOrder.swapAt(index, index - 1)
            Self.savePriorityOrder(priorityOrder)
            currentSnapshot = Self.inspectSystemRoute(priority: priorityOrder, overrides: deviceOverrides)
            return (currentSnapshot, true)
        }
        guard changed else { return }
        emitLog("已更新音乐输出优先级：\(updated.prioritySummaryText)")
        notifySnapshot(updated)
    }

    func setPriorityOrder(_ order: [AudioOutputChannel]) {
        let sanitized = Self.sanitizePriority(order)
        let updated = lock.withLock { () -> AudioRouteSnapshot in
            priorityOrder = sanitized
            Self.savePriorityOrder(sanitized)
            currentSnapshot = Self.inspectSystemRoute(priority: priorityOrder, overrides: deviceOverrides)
            return currentSnapshot
        }
        emitLog("已更新音乐输出优先级：\(updated.prioritySummaryText)")
        notifySnapshot(updated)
    }

    func resetDefaultPriority() {
        setPriorityOrder(AudioOutputChannel.defaultPriority)
    }

    func tagCurrentDevice(as channel: AudioOutputChannel) {
        let (updated, taggedName) = lock.withLock { () -> (AudioRouteSnapshot, String?) in
            let snap = currentSnapshot
            guard !snap.isBuiltIn else { return (snap, nil) }
            if !snap.portUID.isEmpty {
                deviceOverrides[snap.portUID] = channel
            }
            if !snap.portName.isEmpty {
                deviceOverrides[snap.portName] = channel
            }
            Self.saveDeviceOverrides(deviceOverrides)
            currentSnapshot = Self.inspectSystemRoute(priority: priorityOrder, overrides: deviceOverrides)
            return (currentSnapshot, snap.portName)
        }
        guard let taggedName else { return }
        emitLog("已将音频设备「\(taggedName)」标记为\(channel.title)")
        notifySnapshot(updated)
    }

    func clearDeviceTags() {
        let updated = lock.withLock { () -> AudioRouteSnapshot in
            deviceOverrides.removeAll()
            Self.saveDeviceOverrides(deviceOverrides)
            currentSnapshot = Self.inspectSystemRoute(priority: priorityOrder, overrides: deviceOverrides)
            return currentSnapshot
        }
        emitLog("已清除自定义音频设备标记")
        notifySnapshot(updated)
    }

    // MARK: - Classification & Persistence

    private static func inspectSystemRoute(
        priority: [AudioOutputChannel],
        overrides: [String: AudioOutputChannel]
    ) -> AudioRouteSnapshot {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let port = outputs.first else {
            return AudioRouteSnapshot(
                portName: "iPhone 扬声器",
                portUID: "",
                portTypeRaw: AVAudioSession.Port.builtInSpeaker.rawValue,
                isBuiltIn: true,
                channel: .phone,
                priority: priority
            )
        }
        let portType = port.portType
        let isBuiltIn = (portType == .builtInSpeaker || portType == .builtInReceiver)
        let channel = classify(port: port, overrides: overrides)
        let displayName = port.portName.isEmpty ? (isBuiltIn ? "iPhone 扬声器" : portType.rawValue) : port.portName
        return AudioRouteSnapshot(
            portName: displayName,
            portUID: port.uid,
            portTypeRaw: portType.rawValue,
            isBuiltIn: isBuiltIn,
            channel: channel,
            priority: priority
        )
    }

    private static func classify(
        port: AVAudioSessionPortDescription,
        overrides: [String: AudioOutputChannel]
    ) -> AudioOutputChannel {
        if !port.uid.isEmpty, let override = overrides[port.uid] {
            return override
        }
        if !port.portName.isEmpty, let override = overrides[port.portName] {
            return override
        }
        switch port.portType {
        case .carAudio:
            return .car
        case .builtInSpeaker, .builtInReceiver:
            return .phone
        case .headphones, .usbAudio:
            return .headphone
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .airPlay:
            let lower = port.portName.lowercased()
            if vehicleKeywords.contains(where: { lower.contains($0) }) {
                return .car
            }
            return .headphone
        default:
            return .phone
        }
    }

    private static func sanitizePriority(_ raw: [AudioOutputChannel]) -> [AudioOutputChannel] {
        var result: [AudioOutputChannel] = []
        for ch in raw where !result.contains(ch) {
            result.append(ch)
        }
        for ch in AudioOutputChannel.defaultPriority where !result.contains(ch) {
            result.append(ch)
        }
        return result
    }

    private static func loadPriorityOrder(from defaults: UserDefaults) -> [AudioOutputChannel] {
        guard let raw = defaults.stringArray(forKey: priorityDefaultsKey) else {
            return AudioOutputChannel.defaultPriority
        }
        let parsed = raw.compactMap(AudioOutputChannel.init(rawValue:))
        return sanitizePriority(parsed)
    }

    private static func savePriorityOrder(_ order: [AudioOutputChannel], defaults: UserDefaults = .standard) {
        defaults.set(order.map(\.rawValue), forKey: priorityDefaultsKey)
    }

    private static func loadDeviceOverrides(from defaults: UserDefaults) -> [String: AudioOutputChannel] {
        guard let raw = defaults.dictionary(forKey: overridesDefaultsKey) as? [String: String] else {
            return [:]
        }
        var result: [String: AudioOutputChannel] = [:]
        for (key, value) in raw {
            if let ch = AudioOutputChannel(rawValue: value) {
                result[key] = ch
            }
        }
        return result
    }

    private static func saveDeviceOverrides(_ overrides: [String: AudioOutputChannel], defaults: UserDefaults = .standard) {
        let encoded = overrides.mapValues(\.rawValue)
        defaults.set(encoded, forKey: overridesDefaultsKey)
    }

    private func notifySnapshot(_ snapshot: AudioRouteSnapshot) {
        let callback = onSnapshotChanged
        if Thread.isMainThread {
            callback?(snapshot)
        } else {
            DispatchQueue.main.async {
                callback?(snapshot)
            }
        }
    }

    private func emitLog(_ message: String) {
        let callback = onLog
        if Thread.isMainThread {
            callback?(message)
        } else {
            DispatchQueue.main.async {
                callback?(message)
            }
        }
    }
}
