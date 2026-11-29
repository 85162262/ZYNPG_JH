import AVFoundation
import CoreBluetooth
import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Manages vehicle Bluetooth binding and auto-wake triggers:
/// - BLE peripheral binding using CoreBluetooth State Restoration (`central.connect` pending request);
/// - Classic Bluetooth (A2DP / HFP / CarAudio) route binding via `AVAudioSession`;
/// - Reuses `ZeehoOBDBleManager.shared` when the same BLE peripheral is bound as OBD so CoreBluetooth
///   never issues competing connections for the same device.
final class VehicleBluetoothAutoStartManager: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    struct DiscoveredBLEDevice: Equatable, Sendable {
        let id: UUID
        let name: String
        var rssi: Int
        let isLikelyVehicle: Bool
    }

    struct ClassicBluetoothDevice: Equatable, Sendable {
        let uid: String
        let name: String
        let portType: String
    }

    struct Snapshot: Equatable, Sendable {
        var enabled: Bool
        var bluetoothState: CBManagerState
        var isScanningBLE: Bool
        var showAllBLE: Bool
        var boundBLEUUID: UUID?
        var boundBLEName: String?
        var bleConnected: Bool
        var boundClassicUID: String?
        var boundClassicName: String?
        var classicConnected: Bool
        var connectedClassicDevices: [ClassicBluetoothDevice]
        var discoveredBLE: [DiscoveredBLEDevice]
        var lastTriggerDescription: String?

        var hasAnyBinding: Bool {
            boundBLEUUID != nil || boundClassicUID != nil
        }

        var summaryText: String {
            guard hasAnyBinding else { return "未绑定" }
            guard enabled else { return "已关闭" }
            let primaryName = boundBLEName ?? boundClassicName ?? "已绑定车机"
            return "已开启 · \(primaryName)"
        }
    }

    static let shared = VehicleBluetoothAutoStartManager()

    private static let enabledKey = "vehicleBTAutoStartEnabled"
    private static let boundBLEUUIDKey = "vehicleBTBoundBLEUUID"
    private static let boundBLENameKey = "vehicleBTBoundBLEName"
    private static let boundClassicUIDKey = "vehicleBTBoundClassicUID"
    private static let boundClassicNameKey = "vehicleBTBoundClassicName"
    private static let restoreIdentifier = "local.zynpg.jh.vehicle-autowake-ble"

    private static let vehicleKeywords = [
        "zeeho", "cfmoto", "极核", "春风", "xlcx", "xlble", "i6328", "car", "moto", "bike"
    ]

    private let bleQueue = DispatchQueue(label: "local.zynpg.jh.vehicle-bt-autowake", qos: .userInitiated)
    private let lock = NSLock()

    private var central: CBCentralManager?
    private var pendingPeripheral: CBPeripheral?
    private var connectedPeripheral: CBPeripheral?
    private var routeObserver: NSObjectProtocol?
    private var manualScanRequested = false
    private var userDisconnecting = false

    private var _enabled: Bool
    private var _bluetoothState: CBManagerState = .unknown
    private var _isScanningBLE = false
    private var _showAllBLE = false
    private var _boundBLEUUID: UUID?
    private var _boundBLEName: String?
    private var _bleConnected = false
    private var _boundClassicUID: String?
    private var _boundClassicName: String?
    private var _classicConnected = false
    private var _connectedClassicDevices: [ClassicBluetoothDevice] = []
    private var _discoveredBLE: [DiscoveredBLEDevice] = []
    private var _lastTriggerDescription: String?

    var onLog: ((String) -> Void)?
    var onSnapshotChanged: ((Snapshot) -> Void)?
    var onTriggerAutoStart: ((String) -> Void)?

    private override init() {
        let defaults = UserDefaults.standard
        _enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        _boundBLEUUID = defaults.string(forKey: Self.boundBLEUUIDKey).flatMap(UUID.init(uuidString:))
        _boundBLEName = defaults.string(forKey: Self.boundBLENameKey)
        _boundClassicUID = defaults.string(forKey: Self.boundClassicUIDKey)
        _boundClassicName = defaults.string(forKey: Self.boundClassicNameKey)
        super.init()

        let devices = Self.currentBluetoothAudioDevices()
        _connectedClassicDevices = devices
        if let uid = _boundClassicUID {
            _classicConnected = Self.matchesClassicBinding(devices: devices, boundUID: uid, boundName: _boundClassicName)
        }
    }

    var snapshot: Snapshot {
        lock.withLock { makeSnapshotLocked() }
    }

    private func makeSnapshotLocked() -> Snapshot {
        Snapshot(
            enabled: _enabled,
            bluetoothState: _bluetoothState,
            isScanningBLE: _isScanningBLE,
            showAllBLE: _showAllBLE,
            boundBLEUUID: _boundBLEUUID,
            boundBLEName: _boundBLEName,
            bleConnected: _bleConnected,
            boundClassicUID: _boundClassicUID,
            boundClassicName: _boundClassicName,
            classicConnected: _classicConnected,
            connectedClassicDevices: _connectedClassicDevices,
            discoveredBLE: _discoveredBLE,
            lastTriggerDescription: _lastTriggerDescription
        )
    }

    // MARK: - Lifecycle & Control

    func startIfConfigured() {
        installClassicRouteObserver()
        wireOBDAutoTrigger()
        bleQueue.async { [weak self] in
            guard let self else { return }
            let shouldInitBLE = self.lock.withLock { self._boundBLEUUID != nil }
            guard shouldInitBLE else { return }
            self.ensureCentralOnQueue()
            if self.central?.state == .poweredOn {
                self.armBLEConnectionOnQueue()
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        lock.withLock { _enabled = enabled }
        if enabled {
            requestNotificationAuthorizationIfNeeded()
            installClassicRouteObserver()
            wireOBDAutoTrigger()
        }
        bleQueue.async { [weak self] in
            guard let self else { return }
            if enabled {
                if self.lock.withLock({ self._boundBLEUUID != nil }) {
                    self.ensureCentralOnQueue()
                    self.armBLEConnectionOnQueue()
                }
            } else {
                self.disarmBLEConnectionOnQueue()
            }
            self.emitSnapshotNowOnQueue()
        }
        emitLog("已\(enabled ? "开启" : "关闭")车机蓝牙自动唤醒启动 CarPlay")
        notifySnapshot(snapshot)
    }

    func setShowAllBLE(_ showAll: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._showAllBLE = showAll }
            if self.manualScanRequested, self.central?.state == .poweredOn {
                self.lock.withLock { self._discoveredBLE.removeAll() }
                self.stopBLEScanInternalOnQueue()
                self.beginBLEScanOnQueue()
            } else {
                self.emitSnapshotNowOnQueue()
            }
        }
    }

    func startBLEScan(showAll: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self._showAllBLE = showAll
                self._discoveredBLE.removeAll()
            }
            self.manualScanRequested = true
            self.ensureCentralOnQueue()
            if self.central?.state == .poweredOn {
                self.beginBLEScanOnQueue()
            } else {
                self.emitSnapshotNowOnQueue()
            }
        }
    }

    func stopBLEScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.manualScanRequested = false
            self.stopBLEScanInternalOnQueue()
            self.emitSnapshotNowOnQueue()
        }
    }

    func bindBLE(id: UUID, name: String) {
        let resolvedName = name.isEmpty ? "BLE-\(id.uuidString.prefix(6))" : name
        UserDefaults.standard.set(id.uuidString, forKey: Self.boundBLEUUIDKey)
        UserDefaults.standard.set(resolvedName, forKey: Self.boundBLENameKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        requestNotificationAuthorizationIfNeeded()
        wireOBDAutoTrigger()

        let obdState = ZeehoOBDBleManager.shared.currentSnapshot()
        let alreadyConnectedOBD = (obdState.boundUUID == id && obdState.connectionState == .connected)

        bleQueue.async { [weak self] in
            guard let self else { return }
            self.manualScanRequested = false
            self.stopBLEScanInternalOnQueue()
            self.disarmBLEConnectionOnQueue()

            self.lock.withLock {
                self._enabled = true
                self._boundBLEUUID = id
                self._boundBLEName = resolvedName
                self._bleConnected = alreadyConnectedOBD
            }
            self.emitLog("已绑定车机唤醒 BLE 蓝牙：\(resolvedName)（并开启自动启动 CarPlay）")
            self.ensureCentralOnQueue()
            self.armBLEConnectionOnQueue()
            self.emitSnapshotNowOnQueue()
        }
    }

    func unbindBLE() {
        UserDefaults.standard.removeObject(forKey: Self.boundBLEUUIDKey)
        UserDefaults.standard.removeObject(forKey: Self.boundBLENameKey)
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.disarmBLEConnectionOnQueue()
            self.lock.withLock {
                self._boundBLEUUID = nil
                self._boundBLEName = nil
                self._bleConnected = false
                if self._boundClassicUID == nil {
                    self._enabled = false
                    UserDefaults.standard.set(false, forKey: Self.enabledKey)
                }
            }
            self.emitLog("已解绑车机唤醒 BLE 蓝牙")
            self.emitSnapshotNowOnQueue()
        }
    }

    func refreshClassicDevices() {
        let devices = Self.currentBluetoothAudioDevices()
        let isConnected: Bool = lock.withLock {
            _connectedClassicDevices = devices
            if let uid = _boundClassicUID {
                let matched = Self.matchesClassicBinding(devices: devices, boundUID: uid, boundName: _boundClassicName)
                _classicConnected = matched
                return matched
            }
            _classicConnected = false
            return false
        }
        _ = isConnected
        notifySnapshot(snapshot)
    }

    func bindClassic(uid: String, name: String) {
        UserDefaults.standard.set(uid, forKey: Self.boundClassicUIDKey)
        UserDefaults.standard.set(name, forKey: Self.boundClassicNameKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        requestNotificationAuthorizationIfNeeded()
        installClassicRouteObserver()

        let devices = Self.currentBluetoothAudioDevices()
        let connected = Self.matchesClassicBinding(devices: devices, boundUID: uid, boundName: name)
        lock.withLock {
            _enabled = true
            _boundClassicUID = uid
            _boundClassicName = name
            _connectedClassicDevices = devices
            _classicConnected = connected
        }
        emitLog("已绑定车机经典蓝牙：\(name)（并开启自动启动 CarPlay）")
        notifySnapshot(snapshot)
    }

    func unbindClassic() {
        UserDefaults.standard.removeObject(forKey: Self.boundClassicUIDKey)
        UserDefaults.standard.removeObject(forKey: Self.boundClassicNameKey)
        lock.withLock {
            _boundClassicUID = nil
            _boundClassicName = nil
            _classicConnected = false
            if _boundBLEUUID == nil {
                _enabled = false
                UserDefaults.standard.set(false, forKey: Self.enabledKey)
            }
        }
        emitLog("已解绑车机经典蓝牙")
        notifySnapshot(snapshot)
    }

    func postBackgroundWakeNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "local.zynpg.jh.autowake.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    // MARK: - OBD & Classic Bluetooth Monitoring

    private func wireOBDAutoTrigger() {
        ZeehoOBDBleManager.shared.onBoundDeviceConnected = { [weak self] uuid, name in
            guard let self else { return }
            let shouldFire = self.lock.withLock { () -> Bool in
                guard self._enabled, self._boundBLEUUID == uuid else { return false }
                self._bleConnected = true
                return true
            }
            if shouldFire {
                self.notifySnapshot(self.snapshot)
                self.fireTrigger(reason: "OBD / 车机 BLE「\(name)」已连接")
            }
        }
    }

    private func installClassicRouteObserver() {
        let alreadyInstalled = lock.withLock { routeObserver != nil }
        guard !alreadyInstalled else {
            refreshClassicDevices()
            return
        }
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            self?.handleAudioRouteChanged()
        }
        lock.withLock { routeObserver = token }
        refreshClassicDevices()
    }

    private func handleAudioRouteChanged() {
        let devices = Self.currentBluetoothAudioDevices()
        let transition: (triggerName: String?, changed: Bool) = lock.withLock {
            _connectedClassicDevices = devices
            guard let boundUID = _boundClassicUID else {
                let changed = _classicConnected
                _classicConnected = false
                return (nil, changed)
            }
            let wasConnected = _classicConnected
            let isNowConnected = Self.matchesClassicBinding(devices: devices, boundUID: boundUID, boundName: _boundClassicName)
            _classicConnected = isNowConnected
            if _enabled && !wasConnected && isNowConnected {
                let matchedName = devices.first(where: { $0.uid == boundUID || $0.name == _boundClassicName })?.name
                    ?? _boundClassicName
                    ?? "车机蓝牙"
                return (matchedName, true)
            }
            return (nil, wasConnected != isNowConnected)
        }
        if transition.changed {
            notifySnapshot(snapshot)
        }
        if let name = transition.triggerName {
            fireTrigger(reason: "经典蓝牙「\(name)」已连接")
        }
    }

    private static func currentBluetoothAudioDevices() -> [ClassicBluetoothDevice] {
        let session = AVAudioSession.sharedInstance()
        let ports = session.currentRoute.outputs + (session.availableInputs ?? [])
        var seenKeys = Set<String>()
        var devices: [ClassicBluetoothDevice] = []
        for port in ports {
            switch port.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio:
                let key = !port.uid.isEmpty ? port.uid : port.portName
                guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
                let name = port.portName.isEmpty ? port.portType.rawValue : port.portName
                devices.append(ClassicBluetoothDevice(uid: port.uid, name: name, portType: port.portType.rawValue))
            default:
                continue
            }
        }
        return devices
    }

    private static func matchesClassicBinding(devices: [ClassicBluetoothDevice], boundUID: String, boundName: String?) -> Bool {
        if devices.contains(where: { !$0.uid.isEmpty && $0.uid == boundUID }) {
            return true
        }
        if let boundName, !boundName.isEmpty,
           devices.contains(where: { $0.name == boundName }) {
            return true
        }
        return false
    }

    // MARK: - BLE State Restoration & Connection (bleQueue only)

    private func ensureCentralOnQueue() {
        guard central == nil else { return }
        let manager = CBCentralManager(delegate: self, queue: bleQueue, options: [
            CBCentralManagerOptionShowPowerAlertKey: false,
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier
        ])
        central = manager
        lock.withLock { _bluetoothState = manager.state }
    }

    private func beginBLEScanOnQueue() {
        guard let central, central.state == .poweredOn else { return }
        stopBLEScanInternalOnQueue()
        lock.withLock { _isScanningBLE = true }
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true
        ])
        emitSnapshotNowOnQueue()
    }

    private func stopBLEScanInternalOnQueue() {
        if lock.withLock({ _isScanningBLE }) {
            central?.stopScan()
            lock.withLock { _isScanningBLE = false }
        }
    }

    private func armBLEConnectionOnQueue() {
        let (enabled, boundID) = lock.withLock { (_enabled, _boundBLEUUID) }
        guard enabled, let boundID else { return }
        // If OBD manager already manages the exact same BLE peripheral, avoid fighting over connect().
        if ZeehoOBDBleManager.shared.currentSnapshot().boundUUID == boundID {
            let obdConnected = ZeehoOBDBleManager.shared.currentSnapshot().connectionState == .connected
            lock.withLock { _bleConnected = obdConnected }
            return
        }
        guard let central, central.state == .poweredOn else { return }
        if let connected = connectedPeripheral, connected.identifier == boundID, connected.state == .connected {
            lock.withLock { _bleConnected = true }
            return
        }
        guard let target = central.retrievePeripherals(withIdentifiers: [boundID]).first else { return }
        pendingPeripheral = target
        userDisconnecting = false
        central.connect(target, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    private func disarmBLEConnectionOnQueue() {
        if let p = connectedPeripheral ?? pendingPeripheral, let central {
            userDisconnecting = true
            central.cancelPeripheralConnection(p)
        }
        connectedPeripheral = nil
        pendingPeripheral = nil
        lock.withLock { _bleConnected = false }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let targetID = lock.withLock({ _boundBLEUUID }),
              let matched = peripherals.first(where: { $0.identifier == targetID }) else { return }

        if matched.state == .connected {
            connectedPeripheral = matched
            let name = (matched.name?.isEmpty == false ? matched.name : nil)
                ?? lock.withLock { _boundBLEName }
                ?? "车机 BLE"
            let shouldTrigger = lock.withLock { () -> Bool in
                _bleConnected = true
                _boundBLEName = name
                return _enabled
            }
            emitSnapshotNowOnQueue()
            if shouldTrigger {
                fireTrigger(reason: "车机 BLE「\(name)」后台唤醒连接")
            }
        } else {
            pendingPeripheral = matched
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        lock.withLock { _bluetoothState = central.state }
        switch central.state {
        case .poweredOn:
            if manualScanRequested {
                beginBLEScanOnQueue()
            } else {
                armBLEConnectionOnQueue()
                emitSnapshotNowOnQueue()
            }
        case .poweredOff, .unauthorized, .unsupported:
            connectedPeripheral = nil
            pendingPeripheral = nil
            lock.withLock {
                _isScanningBLE = false
                _bleConnected = false
            }
            emitSnapshotNowOnQueue()
        default:
            emitSnapshotNowOnQueue()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard manualScanRequested else { return }
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let resolvedName = (peripheral.name?.isEmpty == false ? peripheral.name : advName) ?? ""
        let lower = resolvedName.lowercased()
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        let hasZeehoService = serviceUUIDs?.contains(CBUUID(string: "FFE0")) == true
        let isLikely = hasZeehoService || Self.vehicleKeywords.contains(where: { lower.contains($0) })
        let showAll = lock.withLock { _showAllBLE }
        guard !resolvedName.isEmpty && (isLikely || showAll) || showAll else { return }

        let displayName = resolvedName.isEmpty ? "BLE-\(peripheral.identifier.uuidString.prefix(6))" : resolvedName
        let rssiValue = RSSI.intValue == 127 ? -99 : RSSI.intValue

        lock.withLock {
            if let idx = _discoveredBLE.firstIndex(where: { $0.id == peripheral.identifier }) {
                _discoveredBLE[idx].rssi = rssiValue
            } else {
                _discoveredBLE.append(DiscoveredBLEDevice(
                    id: peripheral.identifier,
                    name: displayName,
                    rssi: rssiValue,
                    isLikelyVehicle: isLikely
                ))
            }
            _discoveredBLE.sort {
                if $0.isLikelyVehicle != $1.isLikelyVehicle { return $0.isLikelyVehicle }
                return $0.rssi > $1.rssi
            }
        }
        emitSnapshotNowOnQueue()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedPeripheral = peripheral
        pendingPeripheral = nil
        let resolvedName = (peripheral.name?.isEmpty == false ? peripheral.name : nil)
            ?? lock.withLock { _boundBLEName }
            ?? "车机 BLE"
        UserDefaults.standard.set(resolvedName, forKey: Self.boundBLENameKey)
        let shouldFire = lock.withLock { () -> Bool in
            _boundBLEName = resolvedName
            _bleConnected = true
            return _enabled && _boundBLEUUID == peripheral.identifier
        }
        emitSnapshotNowOnQueue()
        if shouldFire {
            fireTrigger(reason: "车机 BLE「\(resolvedName)」已连接")
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if pendingPeripheral?.identifier == peripheral.identifier {
            pendingPeripheral = nil
        }
        lock.withLock { _bleConnected = false }
        emitSnapshotNowOnQueue()
        bleQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.armBLEConnectionOnQueue()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if connectedPeripheral?.identifier == peripheral.identifier {
            connectedPeripheral = nil
        }
        if pendingPeripheral?.identifier == peripheral.identifier {
            pendingPeripheral = nil
        }
        lock.withLock { _bleConnected = false }
        emitSnapshotNowOnQueue()
        if userDisconnecting {
            userDisconnecting = false
            return
        }
        // Re-arm pending connection immediately so iOS wakes ZYNPG_JH on next ride.
        armBLEConnectionOnQueue()
    }

    // MARK: - Helpers

    private func fireTrigger(reason: String) {
        let now = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lock.withLock { _lastTriggerDescription = "\(now) · \(reason)" }
        notifySnapshot(snapshot)
        emitLog("蓝牙触发自动唤醒：\(reason)")
        let cb = onTriggerAutoStart
        DispatchQueue.main.async {
            cb?(reason)
        }
    }

    private func requestNotificationAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func emitSnapshotNowOnQueue() {
        notifySnapshot(snapshot)
    }

    private func notifySnapshot(_ snap: Snapshot) {
        let cb = onSnapshotChanged
        if Thread.isMainThread {
            cb?(snap)
        } else {
            DispatchQueue.main.async { cb?(snap) }
        }
    }

    private func emitLog(_ message: String) {
        let cb = onLog
        if Thread.isMainThread {
            cb?(message)
        } else {
            DispatchQueue.main.async { cb?(message) }
        }
    }
}

/// Bridges early app-launch / Intent / URL triggers into `ReceiverViewController` once the scene UI is ready.
final class AppAutoStartCoordinator: @unchecked Sendable {
    static let shared = AppAutoStartCoordinator()

    private static let triggerCooldownSeconds: TimeInterval = 15
    private static let manualStopSuppressSeconds: TimeInterval = 20

    private let lock = NSLock()
    private var attached = false
    private var onStart: ((String) -> Void)?
    private var onStop: ((String) -> Void)?
    private var pendingStartReason: String?
    private var pendingStopReason: String?
    private var lastTriggerUptime = -Double.infinity
    private var lastManualStopUptime = -Double.infinity
    private var bootstrapped = false

    private init() {}

    func bootstrapOnLaunch() {
        let shouldBootstrap = lock.withLock { () -> Bool in
            guard !bootstrapped else { return false }
            bootstrapped = true
            return true
        }
        guard shouldBootstrap else { return }
        VehicleBluetoothAutoStartManager.shared.onTriggerAutoStart = { [weak self] reason in
            self?.requestStart(reason: reason, bypassCooldown: false)
        }
        ZeehoOBDBleManager.shared.startIfBound()
        VehicleBluetoothAutoStartManager.shared.startIfConfigured()
    }

    func attach(onStart: @escaping (String) -> Void, onStop: @escaping (String) -> Void) {
        let (startReason, stopReason) = lock.withLock { () -> (String?, String?) in
            self.attached = true
            self.onStart = onStart
            self.onStop = onStop
            let s = self.pendingStartReason
            let st = self.pendingStopReason
            self.pendingStartReason = nil
            self.pendingStopReason = nil
            return (s, st)
        }
        if let startReason {
            DispatchQueue.main.async { onStart(startReason) }
        } else if let stopReason {
            DispatchQueue.main.async { onStop(stopReason) }
        }
    }

    func recordManualStop() {
        lock.withLock {
            lastManualStopUptime = ProcessInfo.processInfo.systemUptime
            pendingStartReason = nil
        }
    }

    func requestStart(reason: String, bypassCooldown: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        enum Outcome {
            case dispatch((String) -> Void)
            case queuedNeedsNotification
            case suppressed
        }
        let outcome: Outcome = lock.withLock {
            if !bypassCooldown {
                if now - lastManualStopUptime < Self.manualStopSuppressSeconds {
                    return .suppressed
                }
                if now - lastTriggerUptime < Self.triggerCooldownSeconds {
                    return .suppressed
                }
            }
            lastTriggerUptime = now
            if attached, let onStart {
                return .dispatch(onStart)
            }
            pendingStartReason = reason
            pendingStopReason = nil
            return .queuedNeedsNotification
        }

        switch outcome {
        case .dispatch(let handler):
            DispatchQueue.main.async { handler(reason) }
        case .queuedNeedsNotification:
            VehicleBluetoothAutoStartManager.shared.postBackgroundWakeNotification(
                title: "已检测到车机蓝牙连接",
                body: "\(reason) · 轻点打开 ZYNPG_JH 启动 CarPlay"
            )
        case .suppressed:
            break
        }
    }

    func requestStop(reason: String) {
        let handler = lock.withLock { () -> ((String) -> Void)? in
            if attached, let onStop {
                pendingStartReason = nil
                return onStop
            }
            pendingStopReason = reason
            pendingStartReason = nil
            return nil
        }
        if let handler {
            DispatchQueue.main.async { handler(reason) }
        }
    }
}
