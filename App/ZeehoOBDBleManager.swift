import CoreBluetooth
import Foundation

/// 后台队列运行的极核 I6328A BLE-485 透传模块管理器：
/// - 所有 CoreBluetooth 回调均运行在专用串行队列 `local.zynpg.jh.obd-ble`，绝不阻塞主线程；
/// - 使用 `NSLock` 提供线程安全的遥测快照供 `ZeehoOutput` 60FPS 推流线程无锁感读取；
/// - 若已绑定过设备，App 启动后在后台静默自动重连；未绑定时不主动触发系统蓝牙弹窗。
final class ZeehoOBDBleManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    enum ConnectionState: Equatable, Sendable {
        case unbound
        case disconnected
        case scanning
        case connecting
        case connected

        var title: String {
            switch self {
            case .unbound: "未绑定"
            case .disconnected: "未连接"
            case .scanning: "扫描中…"
            case .connecting: "连接中…"
            case .connected: "已连接"
            }
        }
    }

    struct DiscoveredDevice: Equatable, Sendable {
        let id: UUID
        let name: String
        var rssi: Int
        let isLikelyMatch: Bool
    }

    struct Snapshot: Equatable, Sendable {
        var bluetoothState: CBManagerState
        var connectionState: ConnectionState
        var isScanning: Bool
        var showAllDevices: Bool
        var boundUUID: UUID?
        var boundName: String?
        var discovered: [DiscoveredDevice]
        var telemetry: ZeehoVehicleTelemetry
        var totalFrames: Int
        var sumFailures: Int
        var lastAddr: UInt8?
        var lastError: String?
    }

    private static let serviceUUID = CBUUID(string: "FFE0")
    private static let writeCharUUID = CBUUID(string: "FFE1")
    private static let notifyCharUUID = CBUUID(string: "FFE2")

    private static let boundUUIDKey = "obdBoundUUID"
    private static let boundNameKey = "obdBoundName"
    private static let restoreIdentifier = "local.zynpg.jh.obd-ble"
    private static let retryDelays: [TimeInterval] = [1.0, 2.0, 4.0, 6.0]
    private static let snapshotThrottleInterval: TimeInterval = 0.20

    static let shared = ZeehoOBDBleManager()

    private let bleQueue = DispatchQueue(label: "local.zynpg.jh.obd-ble", qos: .userInitiated)
    private let lock = NSLock()

    // Protected by bleQueue unless synced via lock-backed snapshot
    private var central: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?
    private var pendingPeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?

    private let parser = ZeehoCfStreamParser()
    private let decoder = ZeehoCfDecoder()

    private var _bluetoothState: CBManagerState = .unknown
    private var _connectionState: ConnectionState = .unbound
    private var _isScanning = false
    private var _showAllDevices = false
    private var _boundUUID: UUID?
    private var _boundName: String?
    private var _discovered: [DiscoveredDevice] = []
    private var _telemetry: ZeehoVehicleTelemetry = .empty
    private var _totalFrames = 0
    private var _sumFailures = 0
    private var _lastAddr: UInt8?
    private var _lastError: String?

    private var shouldAutoConnect = false
    private var manualScanRequested = false
    private var userDisconnecting = false
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var scanConnectTimeoutWork: DispatchWorkItem?
    private var lastSnapshotEmitAt: TimeInterval = 0
    private var throttledEmitWork: DispatchWorkItem?
    private var loggedFirstRawPacket = false
    private var loggedFirstDecodedFrame = false

    var onLog: ((String) -> Void)?
    var onSnapshotChanged: ((Snapshot) -> Void)?
    var onBoundDeviceConnected: ((UUID, String) -> Void)?

    override init() {
        let savedUUID = UserDefaults.standard.string(forKey: Self.boundUUIDKey).flatMap(UUID.init(uuidString:))
        let savedName = UserDefaults.standard.string(forKey: Self.boundNameKey)
        self._boundUUID = savedUUID
        self._boundName = savedName
        self._connectionState = savedUUID == nil ? .unbound : .disconnected
        super.init()
    }

    // MARK: - Thread-safe readers (for ZeehoOutput 60FPS & UI)

    func currentTelemetry() -> ZeehoVehicleTelemetry {
        lock.withLock { _telemetry }
    }

    func currentConnectionSummary() -> (telemetry: ZeehoVehicleTelemetry, connected: Bool, boundName: String?) {
        lock.withLock {
            (_telemetry, _connectionState == .connected, _boundName)
        }
    }

    func currentSnapshot() -> Snapshot {
        lock.withLock { makeSnapshotLocked() }
    }

    private func makeSnapshotLocked() -> Snapshot {
        Snapshot(
            bluetoothState: _bluetoothState,
            connectionState: _connectionState,
            isScanning: _isScanning,
            showAllDevices: _showAllDevices,
            boundUUID: _boundUUID,
            boundName: _boundName,
            discovered: _discovered,
            telemetry: _telemetry,
            totalFrames: _totalFrames,
            sumFailures: _sumFailures,
            lastAddr: _lastAddr,
            lastError: _lastError
        )
    }

    // MARK: - Device Filter (01-BLE-I6328A §2)

    static func isLikelyANT(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        let upper = name.uppercased()
        return upper.contains("ANT-BMS") || upper.contains("ANT_BMS") || upper.contains("ANTBLE") || upper.hasPrefix("ANT")
    }

    static func isLikelyI6328(name: String?, serviceUUIDs: [CBUUID]?) -> Bool {
        if isLikelyANT(name) { return false }
        if let serviceUUIDs, serviceUUIDs.contains(serviceUUID) {
            return true
        }
        guard let name, !name.isEmpty else { return false }
        let upper = name.uppercased()
        return upper.contains("XLCX")
            || upper.contains("XLBLE")
            || upper.contains("I6328")
            || upper.hasPrefix("BLE")
    }

    // MARK: - Public Controls

    /// 仅当已绑定过 OBD 设备时才初始化蓝牙并自动回连，避免首次冷启动弹窗打扰未绑定的用户。
    func startIfBound() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let bound = self.lock.withLock { self._boundUUID }
            guard bound != nil else { return }
            self.shouldAutoConnect = true
            self.ensureCentralOnQueue()
            if self.central?.state == .poweredOn {
                self.attemptAutoConnectOnQueue()
            }
        }
    }

    func startScan(showAll: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self._showAllDevices = showAll
                self._discovered.removeAll()
                self._lastError = nil
            }
            self.manualScanRequested = true
            self.ensureCentralOnQueue()
            if self.central?.state == .poweredOn {
                self.beginScanOnQueue()
            } else {
                self.emitSnapshotNowOnQueue()
            }
        }
    }

    func setShowAllDevices(_ showAll: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._showAllDevices = showAll }
            if self.manualScanRequested, self.central?.state == .poweredOn {
                self.lock.withLock { self._discovered.removeAll() }
                self.stopScanInternalOnQueue()
                self.beginScanOnQueue()
            } else {
                self.emitSnapshotNowOnQueue()
            }
        }
    }

    func stopScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.manualScanRequested = false
            self.stopScanInternalOnQueue()
            self.emitSnapshotNowOnQueue()
        }
    }

    func bindAndConnect(id: UUID, name: String) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.scanConnectTimeoutWork?.cancel()
            self.scanConnectTimeoutWork = nil
            self.reconnectAttempt = 0
            self.manualScanRequested = false
            self.shouldAutoConnect = true
            self.userDisconnecting = false

            UserDefaults.standard.set(id.uuidString, forKey: Self.boundUUIDKey)
            UserDefaults.standard.set(name, forKey: Self.boundNameKey)

            self.lock.withLock {
                self._boundUUID = id
                self._boundName = name
                self._lastError = nil
            }
            self.log("已绑定 OBD 蓝牙设备：\(name)")

            self.ensureCentralOnQueue()
            guard let central = self.central, central.state == .poweredOn else {
                self.lock.withLock { self._connectionState = .disconnected }
                self.emitSnapshotNowOnQueue()
                return
            }

            self.stopScanInternalOnQueue()
            self.connectToUUIDOnQueue(id)
        }
    }

    func reconnectBound() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let id = self.lock.withLock({ self._boundUUID }) else { return }
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.reconnectAttempt = 0
            self.shouldAutoConnect = true
            self.userDisconnecting = false
            self.ensureCentralOnQueue()
            guard self.central?.state == .poweredOn else { return }
            self.connectToUUIDOnQueue(id)
        }
    }

    func unbindAndDisconnect() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.scanConnectTimeoutWork?.cancel()
            self.scanConnectTimeoutWork = nil
            self.shouldAutoConnect = false
            self.manualScanRequested = false
            self.reconnectAttempt = 0
            self.stopScanInternalOnQueue()

            UserDefaults.standard.removeObject(forKey: Self.boundUUIDKey)
            UserDefaults.standard.removeObject(forKey: Self.boundNameKey)

            if let p = self.connectedPeripheral ?? self.pendingPeripheral {
                self.userDisconnecting = true
                self.central?.cancelPeripheralConnection(p)
            } else {
                self.userDisconnecting = false
            }

            self.connectedPeripheral = nil
            self.pendingPeripheral = nil
            self.writeChar = nil
            self.notifyChar = nil
            self.parser.reset()
            self.decoder.reset()

            self.lock.withLock {
                self._boundUUID = nil
                self._boundName = nil
                self._connectionState = .unbound
                self._telemetry = .empty
                self._totalFrames = 0
                self._sumFailures = 0
                self._lastAddr = nil
                self._lastError = nil
            }
            self.log("已断开并解绑 OBD 蓝牙设备")
            self.emitSnapshotNowOnQueue()
        }
    }

    // MARK: - Internal CoreBluetooth Helpers (bleQueue only)

    private func ensureCentralOnQueue() {
        guard central == nil else { return }
        let manager = CBCentralManager(delegate: self, queue: bleQueue, options: [
            CBCentralManagerOptionShowPowerAlertKey: false,
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier
        ])
        central = manager
        lock.withLock { _bluetoothState = manager.state }
    }

    private func beginScanOnQueue() {
        guard let central, central.state == .poweredOn else { return }
        stopScanInternalOnQueue()
        lock.withLock {
            _isScanning = true
            if _connectionState == .disconnected || _connectionState == .unbound {
                _connectionState = .scanning
            }
        }
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true
        ])
        emitSnapshotNowOnQueue()
    }

    private func stopScanInternalOnQueue() {
        if lock.withLock({ _isScanning }) {
            central?.stopScan()
            lock.withLock {
                _isScanning = false
                if _connectionState == .scanning {
                    _connectionState = _boundUUID == nil ? .unbound : .disconnected
                }
            }
        }
    }

    private func attemptAutoConnectOnQueue() {
        guard shouldAutoConnect, let boundID = lock.withLock({ _boundUUID }) else { return }
        connectToUUIDOnQueue(boundID)
    }

    private func connectToUUIDOnQueue(_ uuid: UUID) {
        guard let central, central.state == .poweredOn else { return }
        if let active = connectedPeripheral, active.identifier == uuid, active.state == .connected {
            return
        }
        if let active = connectedPeripheral, active.identifier != uuid {
            userDisconnecting = true
            central.cancelPeripheralConnection(active)
            connectedPeripheral = nil
        }

        let known = central.retrievePeripherals(withIdentifiers: [uuid])
        if let target = known.first {
            connectPeripheralOnQueue(target)
        } else {
            // 未缓存时先短暂扫描寻找该 UUID
            lock.withLock {
                _isScanning = true
                _connectionState = .connecting
            }
            central.scanForPeripherals(withServices: nil, options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: false
            ])
            scanConnectTimeoutWork?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.connectedPeripheral == nil, self.pendingPeripheral == nil else { return }
                if !self.manualScanRequested {
                    self.stopScanInternalOnQueue()
                    self.scheduleReconnectOnQueue(reason: "未在附近搜到已绑定的 OBD 设备")
                }
            }
            scanConnectTimeoutWork = timeout
            bleQueue.asyncAfter(deadline: .now() + 8.0, execute: timeout)
            emitSnapshotNowOnQueue()
        }
    }

    private func connectPeripheralOnQueue(_ peripheral: CBPeripheral) {
        guard let central, central.state == .poweredOn else { return }
        scanConnectTimeoutWork?.cancel()
        scanConnectTimeoutWork = nil
        if !manualScanRequested {
            stopScanInternalOnQueue()
        }
        peripheral.delegate = self
        pendingPeripheral = peripheral
        lock.withLock {
            _connectionState = .connecting
            _lastError = nil
        }
        central.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
        emitSnapshotNowOnQueue()
    }

    private func scheduleReconnectOnQueue(reason: String) {
        reconnectWork?.cancel()
        reconnectWork = nil
        guard shouldAutoConnect, lock.withLock({ _boundUUID }) != nil, central?.state == .poweredOn else {
            lock.withLock {
                _connectionState = _boundUUID == nil ? .unbound : .disconnected
                _lastError = reason
            }
            emitSnapshotNowOnQueue()
            return
        }
        let index = min(reconnectAttempt, Self.retryDelays.count - 1)
        let delay = Self.retryDelays[index]
        reconnectAttempt += 1
        lock.withLock {
            _connectionState = .disconnected
            _lastError = reason
        }
        if reconnectAttempt == 1 || reconnectAttempt % 5 == 0 {
            log("OBD 蓝牙将在 \(Int(delay)) 秒后重连（\(reason)）")
        }
        emitSnapshotNowOnQueue()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.attemptAutoConnectOnQueue()
        }
        reconnectWork = work
        bleQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func resetStreamingStateOnQueue() {
        parser.reset()
        decoder.reset()
        loggedFirstRawPacket = false
        loggedFirstDecodedFrame = false
        lock.withLock {
            _telemetry = .empty
            _totalFrames = 0
            _sumFailures = 0
            _lastAddr = nil
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let targetID = lock.withLock({ _boundUUID }) else { return }
        guard let matched = peripherals.first(where: { $0.identifier == targetID }) else { return }
        matched.delegate = self
        if matched.state == .connected {
            connectedPeripheral = matched
            let resolvedName = (matched.name?.isEmpty == false ? matched.name : nil)
                ?? lock.withLock { _boundName }
                ?? "极核 OBD"
            lock.withLock {
                _boundName = resolvedName
                _connectionState = .connected
                _lastError = nil
            }
            log("OBD 蓝牙后台唤醒恢复已连接：\(resolvedName)")
            emitSnapshotNowOnQueue()
            matched.discoverServices([Self.serviceUUID])
            let cb = onBoundDeviceConnected
            let id = matched.identifier
            DispatchQueue.main.async { cb?(id, resolvedName) }
        } else {
            pendingPeripheral = matched
            lock.withLock { _connectionState = .connecting }
            emitSnapshotNowOnQueue()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        lock.withLock { _bluetoothState = central.state }
        switch central.state {
        case .poweredOn:
            log("手机蓝牙已就绪")
            if manualScanRequested {
                beginScanOnQueue()
            } else if shouldAutoConnect {
                attemptAutoConnectOnQueue()
            } else {
                emitSnapshotNowOnQueue()
            }
        case .poweredOff, .unauthorized, .unsupported:
            reconnectWork?.cancel()
            reconnectWork = nil
            scanConnectTimeoutWork?.cancel()
            scanConnectTimeoutWork = nil
            connectedPeripheral = nil
            pendingPeripheral = nil
            writeChar = nil
            notifyChar = nil
            resetStreamingStateOnQueue()
            let errText: String
            switch central.state {
            case .poweredOff: errText = "手机蓝牙未开启"
            case .unauthorized: errText = "未授予蓝牙权限，请在「系统设置 › ZYNPG_JH」开启"
            default: errText = "当前设备不支持低功耗蓝牙"
            }
            lock.withLock {
                _isScanning = false
                _connectionState = _boundUUID == nil ? .unbound : .disconnected
                _lastError = errText
            }
            log("OBD 蓝牙状态：\(errText)")
            emitSnapshotNowOnQueue()
        default:
            emitSnapshotNowOnQueue()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let resolvedName = (peripheral.name?.isEmpty == false ? peripheral.name : advName) ?? ""
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        let isMatch = Self.isLikelyI6328(name: resolvedName, serviceUUIDs: serviceUUIDs)

        if shouldAutoConnect, !manualScanRequested,
           let targetID = lock.withLock({ _boundUUID }),
           peripheral.identifier == targetID {
            let finalName = resolvedName.isEmpty ? (lock.withLock { _boundName } ?? "极核 OBD") : resolvedName
            if resolvedName.isEmpty == false {
                UserDefaults.standard.set(finalName, forKey: Self.boundNameKey)
                lock.withLock { _boundName = finalName }
            }
            connectPeripheralOnQueue(peripheral)
            return
        }

        let showAll = lock.withLock { _showAllDevices }
        guard isMatch || showAll else { return }

        let displayName = resolvedName.isEmpty
            ? "BLE-\(peripheral.identifier.uuidString.prefix(6))"
            : resolvedName
        let rssiValue = RSSI.intValue == 127 ? -99 : RSSI.intValue

        lock.withLock {
            if let idx = _discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
                _discovered[idx].rssi = rssiValue
            } else {
                _discovered.append(DiscoveredDevice(
                    id: peripheral.identifier,
                    name: displayName,
                    rssi: rssiValue,
                    isLikelyMatch: isMatch
                ))
            }
            _discovered.sort {
                if $0.isLikelyMatch != $1.isLikelyMatch { return $0.isLikelyMatch }
                return $0.rssi > $1.rssi
            }
        }
        scheduleThrottledSnapshotEmitOnQueue()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        reconnectWork?.cancel()
        reconnectWork = nil
        scanConnectTimeoutWork?.cancel()
        scanConnectTimeoutWork = nil
        reconnectAttempt = 0
        connectedPeripheral = peripheral
        pendingPeripheral = nil
        writeChar = nil
        notifyChar = nil
        resetStreamingStateOnQueue()

        let resolvedName = (peripheral.name?.isEmpty == false ? peripheral.name : nil)
            ?? lock.withLock { _boundName }
            ?? "极核 OBD"
        UserDefaults.standard.set(resolvedName, forKey: Self.boundNameKey)

        lock.withLock {
            _boundName = resolvedName
            _connectionState = .connected
            _lastError = nil
        }
        log("OBD 蓝牙已连接：\(resolvedName)，正在发现 FFE0 透传通道…")
        emitSnapshotNowOnQueue()
        peripheral.discoverServices([Self.serviceUUID])
        let connectCallback = onBoundDeviceConnected
        let peripheralID = peripheral.identifier
        DispatchQueue.main.async {
            connectCallback?(peripheralID, resolvedName)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if pendingPeripheral?.identifier == peripheral.identifier {
            pendingPeripheral = nil
        }
        let reason = error?.localizedDescription ?? "连接失败"
        scheduleReconnectOnQueue(reason: reason)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if connectedPeripheral?.identifier == peripheral.identifier {
            connectedPeripheral = nil
        }
        if pendingPeripheral?.identifier == peripheral.identifier {
            pendingPeripheral = nil
        }
        writeChar = nil
        notifyChar = nil
        resetStreamingStateOnQueue()

        if userDisconnecting {
            userDisconnecting = false
            lock.withLock {
                _connectionState = _boundUUID == nil ? .unbound : .disconnected
            }
            emitSnapshotNowOnQueue()
            return
        }

        let reason = error?.localizedDescription ?? "连接断开"
        scheduleReconnectOnQueue(reason: reason)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            if let error {
                log("OBD 发现服务失败：\(error.localizedDescription)")
            }
            return
        }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.writeCharUUID, Self.notifyCharUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            if let error {
                log("OBD 发现特征失败：\(error.localizedDescription)")
            }
            return
        }
        for char in chars {
            if char.uuid == Self.writeCharUUID {
                writeChar = char
            } else if char.uuid == Self.notifyCharUUID, char.properties.contains(.notify) {
                notifyChar = char
                peripheral.setNotifyValue(true, for: char)
                log("OBD 已订阅 FFE2 实时车况流")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        if !loggedFirstRawPacket {
            loggedFirstRawPacket = true
            log("OBD 已收到首包透传数据（\(data.count) 字节）")
        }
        let frames = parser.offer(data)
        guard !frames.isEmpty else { return }

        if !loggedFirstDecodedFrame, let first = frames.first {
            loggedFirstDecodedFrame = true
            log(String(format: "OBD 首帧解码成功（addr=0x%02X, len=%d, sumOk=%@）", first.addr, first.payload.count, first.sumOk ? "是" : "否"))
        }

        let now = Date().timeIntervalSince1970
        for frame in frames {
            decoder.decode(frame, now: now)
        }
        let telemetry = decoder.currentState.toTelemetry(at: now)
        let framesCount = parser.totalFrames
        let failuresCount = parser.sumFailures
        let lastAddr = parser.lastAddr

        lock.withLock {
            _telemetry = telemetry
            _totalFrames = framesCount
            _sumFailures = failuresCount
            _lastAddr = lastAddr
        }
        scheduleThrottledSnapshotEmitOnQueue()
    }

    // MARK: - Snapshot & Log Delivery

    private func scheduleThrottledSnapshotEmitOnQueue() {
        let now = Date().timeIntervalSince1970
        let elapsed = now - lastSnapshotEmitAt
        if elapsed >= Self.snapshotThrottleInterval {
            emitSnapshotNowOnQueue(now: now)
        } else if throttledEmitWork == nil {
            let delay = max(0.02, Self.snapshotThrottleInterval - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.throttledEmitWork = nil
                self.emitSnapshotNowOnQueue()
            }
            throttledEmitWork = work
            bleQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func emitSnapshotNowOnQueue(now: TimeInterval = Date().timeIntervalSince1970) {
        throttledEmitWork?.cancel()
        throttledEmitWork = nil
        lastSnapshotEmitAt = now
        let snapshot = currentSnapshot()
        DispatchQueue.main.async { [weak self] in
            self?.onSnapshotChanged?(snapshot)
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
        }
    }
}
