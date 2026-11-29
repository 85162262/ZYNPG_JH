import Foundation

/// Zeeho 整车 CF...ED 矩阵流透传协议解析器与解码器。
///
/// 运行在 TDSCarKitCore 共享层，纯 Foundation 实现，不依赖 UIKit 与 CoreBluetooth，
/// 便于离线单元测试与主 App 复用。

// MARK: - 帧结构与粘包解析器

public struct ZeehoCfFrame: Equatable, Sendable {
    public let addr: UInt8
    public let payload: Data
    public let sumOk: Bool

    public init(addr: UInt8, payload: Data, sumOk: Bool) {
        self.addr = addr
        self.payload = payload
        self.sumOk = sumOk
    }
}

/// CF 流式粘包与校验解析器。
/// 帧格式：`43 46 | ADDR | LEN | DATA[LEN] | SUM8 | 45 44`
/// 整帧长度 = `7 + LEN`。
public final class ZeehoCfStreamParser {
    public private(set) var totalFrames: Int = 0
    public private(set) var sumFailures: Int = 0
    public private(set) var lastAddr: UInt8?

    private var rxBuffer: [UInt8] = []
    private var isAsciiHexMode: Bool = false
    private var hexNibbleCarry: UInt8?

    public var onFrame: ((ZeehoCfFrame) -> Void)?

    public init() {}

    public func reset() {
        rxBuffer.removeAll(keepingCapacity: true)
        hexNibbleCarry = nil
        isAsciiHexMode = false
        totalFrames = 0
        sumFailures = 0
        lastAddr = nil
    }

    @discardableResult
    public func offer(_ chunk: Data) -> [ZeehoCfFrame] {
        guard !chunk.isEmpty else { return [] }

        if shouldConvertAsciiHex(chunk) {
            convertAndAppendHex(chunk)
        } else {
            hexNibbleCarry = nil
            rxBuffer.append(contentsOf: chunk)
        }

        var frames: [ZeehoCfFrame] = []

        while true {
            guard rxBuffer.count >= 2 else { break }

            guard let headIndex = indexOfHeader(rxBuffer) else {
                if rxBuffer.last == 0x43 {
                    rxBuffer = [0x43]
                } else {
                    rxBuffer.removeAll(keepingCapacity: true)
                }
                break
            }

            if headIndex > 0 {
                rxBuffer.removeFirst(headIndex)
            }

            guard rxBuffer.count >= 4 else { break }

            let addr = rxBuffer[2]
            let len = Int(rxBuffer[3])
            let total = 7 + len

            guard rxBuffer.count >= total else { break }

            if rxBuffer[total - 2] != 0x45 || rxBuffer[total - 1] != 0x44 {
                rxBuffer.removeFirst()
                continue
            }

            let payload: Data = len > 0 ? Data(rxBuffer[4..<(4 + len)]) : Data()

            var sum = Int(addr) &+ len
            for byte in rxBuffer[4..<(4 + len)] {
                sum = (sum &+ Int(byte)) & 0xFF
            }
            let expectedSum = UInt8(sum & 0xFF)
            let gotSum = rxBuffer[4 + len]
            let sumOk = (expectedSum == gotSum)

            totalFrames += 1
            lastAddr = addr
            if !sumOk {
                sumFailures += 1
            }

            let frame = ZeehoCfFrame(addr: addr, payload: payload, sumOk: sumOk)
            frames.append(frame)
            onFrame?(frame)

            rxBuffer.removeFirst(total)
        }

        if rxBuffer.count > 4096 {
            rxBuffer.removeFirst(rxBuffer.count - 4096)
        }

        return frames
    }

    private func indexOfHeader(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 2 else { return nil }
        let count = bytes.count
        for index in 0..<(count - 1) where bytes[index] == 0x43 && bytes[index + 1] == 0x46 {
            return index
        }
        return nil
    }

    private func shouldConvertAsciiHex(_ chunk: Data) -> Bool {
        var hasHex = false
        for byte in chunk {
            if isHexChar(byte) {
                hasHex = true
            } else if !isWhitespace(byte) {
                hexNibbleCarry = nil
                isAsciiHexMode = false
                return false
            }
        }
        guard hasHex else {
            hexNibbleCarry = nil
            isAsciiHexMode = false
            return false
        }

        if chunk.count >= 2 && chunk[chunk.startIndex] == 0x43 && chunk[chunk.index(after: chunk.startIndex)] == 0x46 {
            hexNibbleCarry = nil
            isAsciiHexMode = false
            return false
        }

        if hexNibbleCarry != nil { return true }

        if !isAsciiHexMode && chunk.count == 1 && chunk[chunk.startIndex] == 0x43 {
            return false
        }

        if !isAsciiHexMode && !rxBuffer.isEmpty {
            return false
        }

        if isAsciiHexMode {
            return true
        }

        if let firstNonSpace = chunk.first(where: { !isWhitespace($0) }), firstNonSpace != 0x43 {
            isAsciiHexMode = true
            return true
        }

        return false
    }

    private func convertAndAppendHex(_ chunk: Data) {
        for byte in chunk {
            if isWhitespace(byte) { continue }
            guard let val = hexValue(byte) else { continue }
            if let high = hexNibbleCarry {
                rxBuffer.append((high << 4) | val)
                hexNibbleCarry = nil
            } else {
                hexNibbleCarry = val
            }
        }
    }

    private func isHexChar(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    private func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}

// MARK: - 矩阵字段解码模型

public enum ZeehoDriveMode: Int, Codable, Equatable, Sendable, CustomStringConvertible {
    case eco = 0
    case street = 1
    case sport = 2

    public var description: String {
        switch self {
        case .eco: "经济"
        case .street: "街道"
        case .sport: "运动"
        }
    }
}

public struct ZeehoMotorState: Equatable, Sendable {
    public var speedRealKmh: Double?
    /// `0x59[2]` 控制器温度（℃），此前误标为电机温度。
    public var controllerTempC: Double?
    /// `0x59[27]` 电机绕组温度（℃），`0x0A` 等越界原始值按 `[-35, 180]` 过滤为 `nil`。
    public var motorTempC: Double?
    public var runState: UInt8
    public var assistGear: UInt8
    public var easyGo: Bool
    public var unlockSpdLim: Bool
    public var busVoltage: Double?
    public var busCurrent: Double?
    public var busPowerW: Double?
    public var driveMode: ZeehoDriveMode
    public var isCruise: Bool
    public var cruiseTargetSpeedKmh: Double?
    public var speedLimitFeedbackKmh: Int?
    public var driveGear: String
    public var rawGearByte: UInt8
    public var gearPos: UInt8
    public var reverseCar: Bool
    public var dacActive: UInt8
    public var pGearBtn: Bool
    public var cruiseBtn: Bool
    public var sideStandDown: Bool
    public var etcsActive: Bool
    public var sysFaultLevel: UInt8
    public var matrixVers: UInt8
    public var battCpSetFb: UInt8
    public var battUPltfrmSetFb: UInt8
    public var drivingMode3: UInt8
    public var rpm: Int?
    public var throttlePercent: Int
    public var torqueNm: Double?
    public var hasFault: Bool
    /// `0x59[60..63]`（`[63]` 已掩码 `& 0x0F` 过滤块索引 `0xC0`）
    public var dtcHex: String
    public var timestamp: TimeInterval

    /// 兼容旧调用的只读别名。
    public var motorTemp: Double? { controllerTempC }
    public var subTemp: Double? { motorTempC }

    public init(
        speedRealKmh: Double?,
        controllerTempC: Double? = nil,
        motorTempC: Double? = nil,
        runState: UInt8,
        assistGear: UInt8,
        easyGo: Bool = false,
        unlockSpdLim: Bool = false,
        busVoltage: Double?,
        busCurrent: Double?,
        busPowerW: Double?,
        driveMode: ZeehoDriveMode,
        isCruise: Bool,
        cruiseTargetSpeedKmh: Double? = nil,
        speedLimitFeedbackKmh: Int? = nil,
        driveGear: String,
        rawGearByte: UInt8,
        gearPos: UInt8 = 0,
        reverseCar: Bool = false,
        dacActive: UInt8 = 0,
        pGearBtn: Bool = false,
        cruiseBtn: Bool = false,
        sideStandDown: Bool = false,
        etcsActive: Bool = false,
        sysFaultLevel: UInt8 = 0,
        matrixVers: UInt8 = 0,
        battCpSetFb: UInt8 = 0,
        battUPltfrmSetFb: UInt8 = 0,
        drivingMode3: UInt8 = 0,
        rpm: Int?,
        throttlePercent: Int,
        torqueNm: Double? = nil,
        hasFault: Bool = false,
        dtcHex: String,
        timestamp: TimeInterval
    ) {
        self.speedRealKmh = speedRealKmh
        self.controllerTempC = controllerTempC
        self.motorTempC = motorTempC
        self.runState = runState
        self.assistGear = assistGear
        self.easyGo = easyGo
        self.unlockSpdLim = unlockSpdLim
        self.busVoltage = busVoltage
        self.busCurrent = busCurrent
        self.busPowerW = busPowerW
        self.driveMode = driveMode
        self.isCruise = isCruise
        self.cruiseTargetSpeedKmh = cruiseTargetSpeedKmh
        self.speedLimitFeedbackKmh = speedLimitFeedbackKmh
        self.driveGear = driveGear
        self.rawGearByte = rawGearByte
        self.gearPos = gearPos
        self.reverseCar = reverseCar
        self.dacActive = dacActive
        self.pGearBtn = pGearBtn
        self.cruiseBtn = cruiseBtn
        self.sideStandDown = sideStandDown
        self.etcsActive = etcsActive
        self.sysFaultLevel = sysFaultLevel
        self.matrixVers = matrixVers
        self.battCpSetFb = battCpSetFb
        self.battUPltfrmSetFb = battUPltfrmSetFb
        self.drivingMode3 = drivingMode3
        self.rpm = rpm
        self.throttlePercent = throttlePercent
        self.torqueNm = torqueNm
        self.hasFault = hasFault
        self.dtcHex = dtcHex
        self.timestamp = timestamp
    }
}

public struct ZeehoBmsState: Equatable, Sendable {
    public var sourceAddr: UInt8
    public var soc: Double?
    public var totalVoltage: Double?
    public var current: Double?
    public var batteryTemp: Double?
    public var availableSoc: Double?
    public var isCharging: Bool
    public var eba: UInt8
    public var eae: UInt8
    public var platformFb: UInt8
    public var mfrCode: UInt8
    public var capacityFb: UInt8
    public var skSts: UInt8
    public var soeWh: Double?
    public var powerWh: Double?
    public var timestamp: TimeInterval

    public init(
        sourceAddr: UInt8 = 0x49,
        soc: Double?,
        totalVoltage: Double?,
        current: Double?,
        batteryTemp: Double?,
        availableSoc: Double?,
        isCharging: Bool,
        eba: UInt8,
        eae: UInt8,
        platformFb: UInt8 = 0,
        mfrCode: UInt8 = 0,
        capacityFb: UInt8 = 0,
        skSts: UInt8 = 0,
        soeWh: Double?,
        powerWh: Double?,
        timestamp: TimeInterval
    ) {
        self.sourceAddr = sourceAddr
        self.soc = soc
        self.totalVoltage = totalVoltage
        self.current = current
        self.batteryTemp = batteryTemp
        self.availableSoc = availableSoc
        self.isCharging = isCharging
        self.eba = eba
        self.eae = eae
        self.platformFb = platformFb
        self.mfrCode = mfrCode
        self.capacityFb = capacityFb
        self.skSts = skSts
        self.soeWh = soeWh
        self.powerWh = powerWh
        self.timestamp = timestamp
    }
}

public struct ZeehoLithiumBmsState: Equatable, Sendable {
    public var soc: Double?
    public var totalVoltage: Double?
    public var current: Double?
    public var cellTempMaxC: Double?
    public var cellTempMinC: Double?
    public var chargeState: UInt8
    public var allowCharge: Bool
    public var batteryInhibit: Bool
    public var sohPercent: Int?
    public var cycles: Int?
    public var dtcHex: String
    public var timestamp: TimeInterval

    public init(
        soc: Double? = nil,
        totalVoltage: Double? = nil,
        current: Double? = nil,
        cellTempMaxC: Double? = nil,
        cellTempMinC: Double? = nil,
        chargeState: UInt8 = 0,
        allowCharge: Bool = false,
        batteryInhibit: Bool = false,
        sohPercent: Int? = nil,
        cycles: Int? = nil,
        dtcHex: String = "00000000",
        timestamp: TimeInterval = 0
    ) {
        self.soc = soc
        self.totalVoltage = totalVoltage
        self.current = current
        self.cellTempMaxC = cellTempMaxC
        self.cellTempMinC = cellTempMinC
        self.chargeState = chargeState
        self.allowCharge = allowCharge
        self.batteryInhibit = batteryInhibit
        self.sohPercent = sohPercent
        self.cycles = cycles
        self.dtcHex = dtcHex
        self.timestamp = timestamp
    }
}

public struct ZeehoDashFeedback: Equatable, Sendable {
    public var matrixVersion: UInt8
    public var recoverFactory: Bool
    public var powerState: UInt8

    public var isNewMatrix: Bool { matrixVersion == 16 }

    public init(matrixVersion: UInt8 = 0, recoverFactory: Bool = false, powerState: UInt8 = 0) {
        self.matrixVersion = matrixVersion
        self.recoverFactory = recoverFactory
        self.powerState = powerState
    }
}

public struct ZeehoRangeState: Equatable, Sendable {
    public var rangeKm: Double?
    public var gameState: UInt8?
    public var gameId: String?
    public var maintainRaw: UInt8?
    public var timestamp: TimeInterval

    public init(rangeKm: Double?, gameState: UInt8? = nil, gameId: String? = nil, maintainRaw: UInt8? = nil, timestamp: TimeInterval) {
        self.rangeKm = rangeKm
        self.gameState = gameState
        self.gameId = gameId
        self.maintainRaw = maintainRaw
        self.timestamp = timestamp
    }
}

public struct ZeehoDashState: Equatable, Sendable {
    public var totalDistanceKm: Double?
    public var dashSpeedKmh: Double?
    public var speedHold: Bool
    public var tripRaw: Int
    public var chargeBars: UInt8
    public var faultByte: UInt8
    public var warnLevel: UInt8
    public var wifiMode: UInt8
    public var lightDriveByte: UInt8
    public var hornActive: Bool
    public var fogLeft: Bool
    public var fogRight: Bool
    public var steeringLock: Bool
    public var vehicleLock: Bool
    public var seatLock: Bool
    public var storageBoxOn: Bool
    public var dtcBcm: UInt8
    public var dtcDash: UInt8
    public var matrixVersion: UInt8?
    public var powerState: UInt8?
    public var timestamp: TimeInterval

    public init(
        totalDistanceKm: Double?,
        dashSpeedKmh: Double?,
        speedHold: Bool = false,
        tripRaw: Int,
        chargeBars: UInt8 = 0,
        faultByte: UInt8,
        warnLevel: UInt8 = 0,
        wifiMode: UInt8 = 0,
        lightDriveByte: UInt8,
        hornActive: Bool = false,
        fogLeft: Bool = false,
        fogRight: Bool = false,
        steeringLock: Bool,
        vehicleLock: Bool,
        seatLock: Bool,
        storageBoxOn: Bool = false,
        dtcBcm: UInt8 = 0,
        dtcDash: UInt8 = 0,
        matrixVersion: UInt8? = nil,
        powerState: UInt8? = nil,
        timestamp: TimeInterval
    ) {
        self.totalDistanceKm = totalDistanceKm
        self.dashSpeedKmh = dashSpeedKmh
        self.speedHold = speedHold
        self.tripRaw = tripRaw
        self.chargeBars = chargeBars
        self.faultByte = faultByte
        self.warnLevel = warnLevel
        self.wifiMode = wifiMode
        self.lightDriveByte = lightDriveByte
        self.hornActive = hornActive
        self.fogLeft = fogLeft
        self.fogRight = fogRight
        self.steeringLock = steeringLock
        self.vehicleLock = vehicleLock
        self.seatLock = seatLock
        self.storageBoxOn = storageBoxOn
        self.dtcBcm = dtcBcm
        self.dtcDash = dtcDash
        self.matrixVersion = matrixVersion
        self.powerState = powerState
        self.timestamp = timestamp
    }
}

public struct ZeehoTboxConfigState: Equatable, Sendable {
    public var otaRunning: Bool
    public var bleLinked: Bool
    public var speedLimitUnlocked: Bool
    public var bsdSet: UInt8
    public var rcwSet: UInt8
    public var maxSpeedKmh: Int
    public var accurateRangeMode: UInt8
    public var maintenanceDays: Int?
    public var timestamp: TimeInterval

    public init(
        otaRunning: Bool = false,
        bleLinked: Bool = false,
        speedLimitUnlocked: Bool = false,
        bsdSet: UInt8 = 0,
        rcwSet: UInt8 = 0,
        maxSpeedKmh: Int = 0,
        accurateRangeMode: UInt8 = 0,
        maintenanceDays: Int? = nil,
        timestamp: TimeInterval = 0
    ) {
        self.otaRunning = otaRunning
        self.bleLinked = bleLinked
        self.speedLimitUnlocked = speedLimitUnlocked
        self.bsdSet = bsdSet
        self.rcwSet = rcwSet
        self.maxSpeedKmh = maxSpeedKmh
        self.accurateRangeMode = accurateRangeMode
        self.maintenanceDays = maintenanceDays
        self.timestamp = timestamp
    }
}

public struct ZeehoTpmsState: Equatable, Sendable {
    public var present: Bool
    public var rawHex: String
    public var timestamp: TimeInterval

    public init(present: Bool = false, rawHex: String = "", timestamp: TimeInterval = 0) {
        self.present = present
        self.rawHex = rawHex
        self.timestamp = timestamp
    }
}

/// GD32 固件 `sub_8040C54` 铅酸查表满电里程换算（`02-满电里程表.md`）。
public enum ZeehoRangeEstimator {
    private static let capacityGradesAh: [UInt8: Int] = [
        1: 6, 2: 12, 3: 20, 4: 23, 5: 32, 6: 38, 7: 45
    ]

    public static func platformVolts(fromCode code: UInt8) -> Int? {
        switch code {
        case 1: 48
        case 2: 60
        case 3: 72
        default: nil
        }
    }

    public static func capacityAh(fromCode code: UInt8) -> Int? {
        capacityGradesAh[code]
    }

    public static func batterySpecText(platformCode: UInt8, capacityCode: UInt8) -> String? {
        let v = platformVolts(fromCode: platformCode)
        let ah = capacityAh(fromCode: capacityCode)
        switch (v, ah) {
        case let (.some(vv), .some(aa)): return "\(vv)V \(aa)Ah"
        case let (.some(vv), .none): return "\(vv)V"
        case let (.none, .some(aa)): return "\(aa)Ah"
        case (.none, .none): return nil
        }
    }

    /// 精确复刻 GD32_APP `factor(v, c)` 满电里程表（km）。
    public static func fullChargeFactorKm(voltageV v: Int, capacityAh c: Int) -> Int {
        if v <= 71 {
            if v <= 59 {
                if v <= 47 { return 55 }
                if c > 44 { return 80 }
                if c > 31 { return 55 }
                if c <= 22 { return 30 }
                return 40
            } else {
                if c > 37 { return 94 }
                if c > 31 { return 70 }
                if c <= 22 { return 45 }
                return 50
            }
        } else {
            if c > 37 { return 110 }
            if c > 31 { return 95 }
            if c <= 22 { return 55 }
            return 70
        }
    }

    public static func estimateRangeKm(platformCode: UInt8, capacityCode: UInt8, socPercent: Double?) -> Double? {
        guard let socPercent, socPercent.isFinite else { return nil }
        let clampedSoc = min(100.0, max(0.0, socPercent))
        let hasSpec = platformVolts(fromCode: platformCode) != nil || capacityAh(fromCode: capacityCode) != nil
        guard hasSpec else { return nil }
        let v = platformVolts(fromCode: platformCode) ?? 72
        let c = capacityAh(fromCode: capacityCode) ?? 38
        let fullKm = Double(fullChargeFactorKm(voltageV: v, capacityAh: c))
        return min(254.0, (clampedSoc / 100.0) * fullKm)
    }
}

public struct ZeehoVehicleState: Equatable, Sendable {
    public static let staleInterval: TimeInterval = 4.0

    public var motor: ZeehoMotorState?
    public var bms: ZeehoBmsState?
    public var lithiumBms: ZeehoLithiumBmsState?
    public var range: ZeehoRangeState?
    public var dash: ZeehoDashState?
    public var dashFeedback: ZeehoDashFeedback?
    public var tboxConfig: ZeehoTboxConfigState?
    public var tpms: ZeehoTpmsState?

    public var lastMotorAt: TimeInterval = 0
    public var lastBmsAt: TimeInterval = 0
    public var lastBms49At: TimeInterval = 0
    public var lastBms51At: TimeInterval = 0
    public var lastRangeAt: TimeInterval = 0
    public var lastDashAt: TimeInterval = 0
    public var lastTboxAt: TimeInterval = 0
    public var lastBrsAt: TimeInterval = 0
    public var lastTpmsAt: TimeInterval = 0

    public init() {}

    public func isMotorOnline(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lastMotorAt > 0 && abs(now - lastMotorAt) <= Self.staleInterval
    }

    public func isBatteryOnline(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lastBmsAt > 0 && abs(now - lastBmsAt) <= Self.staleInterval
    }

    public func isDashOnline(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lastDashAt > 0 && abs(now - lastDashAt) <= Self.staleInterval
    }

    public func isRangeOnline(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lastRangeAt > 0 && abs(now - lastRangeAt) <= Self.staleInterval
    }

    public func isTboxOnline(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lastTboxAt > 0 && abs(now - lastTboxAt) <= Self.staleInterval
    }

    public func toTelemetry(at now: TimeInterval = Date().timeIntervalSince1970) -> ZeehoVehicleTelemetry {
        let motorFresh = isMotorOnline(at: now)
        let dashFresh = isDashOnline(at: now)
        let bmsFresh = isBatteryOnline(at: now)
        let tboxFresh = isTboxOnline(at: now)
        let bms51Fresh = lastBms51At > 0 && abs(now - lastBms51At) <= Self.staleInterval

        // 车速优先级（对齐 Ae5CfMapper）：DASH 表显 > 0x59[0:1] 实速 > [28] 巡航量
        let speed: Double?
        if dashFresh, let ds = dash?.dashSpeedKmh, ds > 0 {
            speed = ds
        } else if motorFresh, let rs = motor?.speedRealKmh {
            speed = rs > 0 ? rs : (motor?.cruiseTargetSpeedKmh ?? rs)
        } else {
            speed = motor?.speedRealKmh ?? dash?.dashSpeedKmh
        }

        let voltage = bms?.totalVoltage ?? motor?.busVoltage

        let current: Double?
        let power: Double?
        if motorFresh, let busI = motor?.busCurrent, let busP = motor?.busPowerW {
            current = busI
            power = busP
        } else if let bms, let bmsI = bms.current {
            current = bmsI
            if let v = voltage {
                power = v * bmsI
            } else {
                power = motor?.busPowerW
            }
        } else {
            current = motor?.busCurrent
            power = motor?.busPowerW
        }

        let tripKm: Double? = dash.flatMap { $0.tripRaw == 0xFFFF ? nil : Double($0.tripRaw) / 10.0 }
        let light = dash?.lightDriveByte ?? 0

        let platformCode: UInt8 = {
            if let p = bms?.platformFb, p != 0 { return p }
            if let eba = bms?.eba, eba != 0 { return eba }
            return motor?.battUPltfrmSetFb ?? 0
        }()
        let capacityCode: UInt8 = {
            if let c = bms?.capacityFb, c != 0 { return c }
            return motor?.battCpSetFb ?? 0
        }()
        let batterySpecText = ZeehoRangeEstimator.batterySpecText(platformCode: platformCode, capacityCode: capacityCode)
        let estimatedRangeKm = bmsFresh
            ? ZeehoRangeEstimator.estimateRangeKm(platformCode: platformCode, capacityCode: capacityCode, socPercent: bms?.soc)
            : nil

        let faultActive = (motorFresh && ((motor?.hasFault ?? false) || (motor?.sysFaultLevel ?? 0) > 0))
            || (dashFresh && ((dash?.faultByte ?? 0) > 0 || (dash?.dtcBcm ?? 0) > 0 || (dash?.dtcDash ?? 0) > 0))

        let matrixVer: UInt8? = {
            if let mv = motor?.matrixVers, mv > 0 { return mv }
            if let fv = dashFeedback?.matrixVersion, fv > 0 { return fv }
            return dash?.matrixVersion
        }()

        let unlockSpeed = (motorFresh && (motor?.unlockSpdLim ?? false))
            || (tboxFresh && (tboxConfig?.speedLimitUnlocked ?? false))

        return ZeehoVehicleTelemetry(
            speedKmh: speed,
            driveGear: motor?.driveGear,
            driveMode: motor?.driveMode ?? .eco,
            isCruise: motor?.isCruise ?? false,
            runState: motor?.runState,
            soc: bms?.soc,
            availableSoc: bms?.availableSoc,
            voltageV: voltage,
            currentA: current,
            powerW: power,
            isCharging: bms?.isCharging ?? false,
            rangeKm: range?.rangeKm,
            estimatedRangeKm: estimatedRangeKm,
            batterySpecText: batterySpecText,
            sohPercent: bms51Fresh ? lithiumBms?.sohPercent : nil,
            totalDistanceKm: dash?.totalDistanceKm,
            tripKm: tripKm,
            controllerTempC: motor?.controllerTempC,
            motorTempC: motor?.motorTempC,
            batteryTempC: bms?.batteryTemp,
            rpm: motor?.rpm,
            throttlePercent: motor?.throttlePercent,
            torqueNm: motor?.torqueNm,
            soeWh: bms?.soeWh,
            assistGear: motor?.assistGear,
            sideStandDown: motorFresh && (motor?.sideStandDown ?? false),
            speedLimitUnlocked: unlockSpeed,
            etcsActive: motorFresh && (motor?.etcsActive ?? false),
            hasFault: faultActive,
            sysFaultLevel: max(motor?.sysFaultLevel ?? 0, dash?.faultByte ?? 0),
            warnLevel: dashFresh ? (dash?.warnLevel ?? 0) : 0,
            motorDtcHex: (motor?.hasFault ?? false) ? motor?.dtcHex : nil,
            matrixVersion: matrixVer,
            leftTurn: (light & 0x01) != 0,
            rightTurn: (light & 0x02) != 0,
            highBeam: (light & 0x04) != 0,
            lowBeam: (light & 0x08) != 0,
            positionLamp: (light & 0x10) != 0,
            hornActive: dash?.hornActive ?? false,
            tboxOtaRunning: tboxFresh && (tboxConfig?.otaRunning ?? false),
            motorTimestamp: lastMotorAt,
            batteryTimestamp: lastBmsAt,
            dashTimestamp: lastDashAt,
            rangeTimestamp: lastRangeAt,
            tboxTimestamp: lastTboxAt
        )
    }
}

public enum ZeehoRangeSource: Int, Equatable, Sendable {
    case bus41 = 0
    case gd32Table = 1
    case socFallback = 2

    public var label: String {
        switch self {
        case .bus41: "表显续航"
        case .gd32Table: "查表续航"
        case .socFallback: "估算续航"
        }
    }
}

public struct ZeehoVehicleTelemetry: Equatable, Sendable {
    public var speedKmh: Double?
    public var driveGear: String?
    public var driveMode: ZeehoDriveMode
    public var isCruise: Bool
    public var runState: UInt8?
    public var soc: Double?
    public var availableSoc: Double?
    public var voltageV: Double?
    public var currentA: Double?
    public var powerW: Double?
    public var isCharging: Bool
    public var rangeKm: Double?
    public var estimatedRangeKm: Double?
    public var batterySpecText: String?
    public var sohPercent: Int?
    public var totalDistanceKm: Double?
    public var tripKm: Double?
    /// `0x59[2]` 控制器温度（℃）
    public var controllerTempC: Double?
    /// `0x59[27]` 电机绕组温度（℃）
    public var motorTempC: Double?
    public var batteryTempC: Double?
    public var rpm: Int?
    public var throttlePercent: Int?
    public var torqueNm: Double?
    public var soeWh: Double?
    public var assistGear: UInt8?
    public var sideStandDown: Bool
    public var speedLimitUnlocked: Bool
    public var etcsActive: Bool
    public var hasFault: Bool
    public var sysFaultLevel: UInt8
    public var warnLevel: UInt8
    public var motorDtcHex: String?
    public var matrixVersion: UInt8?
    public var leftTurn: Bool
    public var rightTurn: Bool
    public var highBeam: Bool
    public var lowBeam: Bool
    public var positionLamp: Bool
    public var hornActive: Bool
    public var tboxOtaRunning: Bool
    public var motorTimestamp: TimeInterval
    public var batteryTimestamp: TimeInterval
    public var dashTimestamp: TimeInterval
    public var rangeTimestamp: TimeInterval
    public var tboxTimestamp: TimeInterval

    public static let empty = ZeehoVehicleTelemetry()

    public init(
        speedKmh: Double? = nil,
        driveGear: String? = nil,
        driveMode: ZeehoDriveMode = .eco,
        isCruise: Bool = false,
        runState: UInt8? = nil,
        soc: Double? = nil,
        availableSoc: Double? = nil,
        voltageV: Double? = nil,
        currentA: Double? = nil,
        powerW: Double? = nil,
        isCharging: Bool = false,
        rangeKm: Double? = nil,
        estimatedRangeKm: Double? = nil,
        batterySpecText: String? = nil,
        sohPercent: Int? = nil,
        totalDistanceKm: Double? = nil,
        tripKm: Double? = nil,
        controllerTempC: Double? = nil,
        motorTempC: Double? = nil,
        batteryTempC: Double? = nil,
        rpm: Int? = nil,
        throttlePercent: Int? = nil,
        torqueNm: Double? = nil,
        soeWh: Double? = nil,
        assistGear: UInt8? = nil,
        sideStandDown: Bool = false,
        speedLimitUnlocked: Bool = false,
        etcsActive: Bool = false,
        hasFault: Bool = false,
        sysFaultLevel: UInt8 = 0,
        warnLevel: UInt8 = 0,
        motorDtcHex: String? = nil,
        matrixVersion: UInt8? = nil,
        leftTurn: Bool = false,
        rightTurn: Bool = false,
        highBeam: Bool = false,
        lowBeam: Bool = false,
        positionLamp: Bool = false,
        hornActive: Bool = false,
        tboxOtaRunning: Bool = false,
        motorTimestamp: TimeInterval = 0,
        batteryTimestamp: TimeInterval = 0,
        dashTimestamp: TimeInterval = 0,
        rangeTimestamp: TimeInterval = 0,
        tboxTimestamp: TimeInterval = 0
    ) {
        self.speedKmh = speedKmh
        self.driveGear = driveGear
        self.driveMode = driveMode
        self.isCruise = isCruise
        self.runState = runState
        self.soc = soc
        self.availableSoc = availableSoc
        self.voltageV = voltageV
        self.currentA = currentA
        self.powerW = powerW
        self.isCharging = isCharging
        self.rangeKm = rangeKm
        self.estimatedRangeKm = estimatedRangeKm
        self.batterySpecText = batterySpecText
        self.sohPercent = sohPercent
        self.totalDistanceKm = totalDistanceKm
        self.tripKm = tripKm
        self.controllerTempC = controllerTempC
        self.motorTempC = motorTempC
        self.batteryTempC = batteryTempC
        self.rpm = rpm
        self.throttlePercent = throttlePercent
        self.torqueNm = torqueNm
        self.soeWh = soeWh
        self.assistGear = assistGear
        self.sideStandDown = sideStandDown
        self.speedLimitUnlocked = speedLimitUnlocked
        self.etcsActive = etcsActive
        self.hasFault = hasFault
        self.sysFaultLevel = sysFaultLevel
        self.warnLevel = warnLevel
        self.motorDtcHex = motorDtcHex
        self.matrixVersion = matrixVersion
        self.leftTurn = leftTurn
        self.rightTurn = rightTurn
        self.highBeam = highBeam
        self.lowBeam = lowBeam
        self.positionLamp = positionLamp
        self.hornActive = hornActive
        self.tboxOtaRunning = tboxOtaRunning
        self.motorTimestamp = motorTimestamp
        self.batteryTimestamp = batteryTimestamp
        self.dashTimestamp = dashTimestamp
        self.rangeTimestamp = rangeTimestamp
        self.tboxTimestamp = tboxTimestamp
    }

    public func isMotorFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard motorTimestamp > 0 else { return false }
        let age = now - motorTimestamp
        let window = ZeehoVehicleState.staleInterval
        return age >= -window && age <= window
            && (speedKmh?.isFinite ?? true)
            && (controllerTempC?.isFinite ?? true)
            && (motorTempC?.isFinite ?? true)
            && (powerW?.isFinite ?? true)
            && (torqueNm?.isFinite ?? true)
    }

    public func isBatteryFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard batteryTimestamp > 0 else { return false }
        let age = now - batteryTimestamp
        let window = ZeehoVehicleState.staleInterval
        return age >= -window && age <= window
            && (soc?.isFinite ?? true)
            && (voltageV?.isFinite ?? true)
            && (currentA?.isFinite ?? true)
            && (batteryTempC?.isFinite ?? true)
    }

    public func isDashFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard dashTimestamp > 0 else { return false }
        let age = now - dashTimestamp
        let window = ZeehoVehicleState.staleInterval
        return age >= -window && age <= window
            && (totalDistanceKm?.isFinite ?? true)
            && (tripKm?.isFinite ?? true)
    }

    public func isRangeFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard rangeTimestamp > 0, let rangeKm else { return false }
        let age = now - rangeTimestamp
        let window = ZeehoVehicleState.staleInterval
        return age >= -window && age <= window && rangeKm.isFinite
    }

    public func isTboxFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard tboxTimestamp > 0 else { return false }
        let age = now - tboxTimestamp
        let window = ZeehoVehicleState.staleInterval
        return age >= -window && age <= window
    }

    public func isAnyFresh(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        isMotorFresh(at: now) || isBatteryFresh(at: now) || isDashFresh(at: now) || isRangeFresh(at: now) || isTboxFresh(at: now)
    }

    public func isRegen(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard isMotorFresh(at: now) || isBatteryFresh(at: now) else { return false }
        if let powerW, powerW.isFinite, powerW < -1.0 { return true }
        if let currentA, currentA.isFinite, currentA < -0.2 { return true }
        return false
    }

    public func isDischarge(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard isMotorFresh(at: now) || isBatteryFresh(at: now) else { return false }
        if let powerW, powerW.isFinite, powerW > 1.0 { return true }
        if let currentA, currentA.isFinite, currentA > 0.2 { return true }
        return false
    }

    /// 续航双/三路径优先选择：`0x41` 表显 > GD32 满电查表 > SOC 兜底估算。
    public func effectiveRange(at now: TimeInterval = Date().timeIntervalSince1970) -> (km: Double, source: ZeehoRangeSource)? {
        if isRangeFresh(at: now), let r = rangeKm, r.isFinite {
            return (max(0, r), .bus41)
        }
        if isBatteryFresh(at: now) {
            if let est = estimatedRangeKm, est.isFinite {
                return (max(0, est), .gd32Table)
            }
            if let s = soc, s.isFinite {
                return (max(0, s * 0.85), .socFallback)
            }
        }
        return nil
    }

    /// `0x59[3] bit2:0`（`01EF`）：2=N档停止（驻车），3=D档可行，5=就绪（READY）。
    public var runStateText: String? {
        switch runState {
        case 2: "驻车"
        case 3: "可行"
        case 5: "就绪"
        default: nil
        }
    }

    public var headlightText: String {
        if highBeam { return "远光" }
        if lowBeam { return "近光" }
        if positionLamp { return "示廓" }
        return "关"
    }
}

/// Zeeho 矩阵帧解码器（有状态，负责维护模式档上一拍与在线时间戳）。
public final class ZeehoCfDecoder {
    public static let invertBmsCurrentSign: Bool = false

    public private(set) var currentState = ZeehoVehicleState()
    private var driveModeState: ZeehoDriveMode = .eco

    public init() {}

    public func reset() {
        currentState = ZeehoVehicleState()
        driveModeState = .eco
    }

    @discardableResult
    public func decode(_ frame: ZeehoCfFrame, now: TimeInterval = Date().timeIntervalSince1970) -> ZeehoVehicleState {
        guard frame.sumOk else { return currentState }
        let p = [UInt8](frame.payload)

        switch frame.addr {
        case 0x59:
            decodeMotor(p, now: now)
        case 0x49:
            decodeBms49(p, now: now)
        case 0x51:
            decodeBms51AndDashFeedback(p, now: now)
        case 0x41:
            decodeRange(p, now: now)
        case 0x81:
            decodeDash(p, now: now)
        case 0x89:
            decodeTboxConfig(p, now: now)
        case 0x8B:
            currentState.lastBrsAt = now
        case 0x8D:
            decodeTpms(p, now: now)
        default:
            break
        }

        return currentState
    }

    private static func decodeTemp(_ raw: UInt8) -> Double? {
        guard raw != 0xFF && raw != 0 else { return nil }
        let t = Double(raw) * 0.75 - 50.0
        return (-35.0...180.0).contains(t) ? t : nil
    }

    private func decodeMotor(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 36 else { return }

        let rawSpeed = (UInt16(p[0]) << 8) | UInt16(p[1])
        let speedReal: Double? = {
            guard rawSpeed != 0xFFFF else { return nil }
            let v = Double(rawSpeed) / 10.0
            return (0.0...250.0).contains(v) ? v : nil
        }()

        // [2] 控制器温度（℃），[27] 电机绕组温度（℃）
        let controllerTemp = Self.decodeTemp(p[2])
        let motorTemp = Self.decodeTemp(p[27])

        let b3 = p[3]
        let runState = b3 & 0x07
        let assistGear = (b3 >> 3) & 0x03
        // b5 恒为 1（Speek 门），不得作为限速判断；解限看 b7
        let easyGo = (b3 & 0x40) != 0
        let unlockSpdLim = (b3 & 0x80) != 0

        let rawU = ((UInt16(p[5]) & 0x0F) << 8) | UInt16(p[6])
        let busU: Double? = {
            guard rawU != 0xFFF else { return nil }
            let u = Double(rawU) * 0.1 - 100.0
            return (-50.0...200.0).contains(u) ? u : nil
        }()

        let rawI = ((UInt16(p[7]) & 0x0F) << 8) | UInt16(p[8])
        let busI: Double? = {
            guard rawI != 0xFFF else { return nil }
            let i = Double(rawI) * 0.1 - 100.0
            return (-300.0...300.0).contains(i) ? i : nil
        }()

        let busP: Double? = (busU != nil && busI != nil) ? (busU! * busI!) : nil

        let battCpSetFb = p[21] & 0x0F
        let matrixVers = p[22] & 0x1F
        let battUPltfrmSetFb = p[23] & 0x03
        let etcsActive = (p[24] & 0x04) != 0

        let b25 = p[25]
        let pGearBtn = (b25 & 0x02) != 0
        let cruiseBtn = (b25 & 0x08) != 0
        let sideStandDown = (b25 & 0x20) != 0

        let b26 = p[26]
        let sysFaultLevel = (b26 >> 2) & 0x03
        let drivingMode3 = (b26 >> 5) & 0x07
        let bit6 = (b26 & 0x40) != 0
        let bit5 = (b26 & 0x20) != 0
        if bit5 && bit6 {
            // 巡航打包，保持上一拍模式不覆盖
        } else if bit6 && !bit5 {
            driveModeState = .street
        } else if !bit6 && bit5 {
            driveModeState = .sport
        } else {
            driveModeState = .eco
        }

        let cruise = cruiseBtn || (bit5 && bit6)
        let cruiseTarget: Double? = p[28] == 0xFF ? nil : Double(p[28])
        let speedLimitFeedbackKmh: Int? = (p[29] == 0xFF || p[29] == 0) ? nil : Int(p[29])

        let rawGear = p[30]
        let gearPos = (rawGear >> 2) & 0x03
        let reverseCar = (rawGear & 0x02) != 0 && gearPos == 1
        let dacActive = (rawGear >> 6) & 0x03
        let gearStr: String
        if pGearBtn {
            gearStr = "P"
        } else if reverseCar || gearPos == 2 {
            gearStr = "R"
        } else if gearPos == 0 {
            gearStr = "P"
        } else {
            gearStr = "D"
        }

        var rpm: Int?
        if (p[32] & 0x80) != 0 {
            let rawRpm = (UInt16(p[32] & 0x7F) << 8) | UInt16(p[33])
            let decodedRpm = Int(rawRpm) - 10000
            if (-20000...20000).contains(decodedRpm) {
                rpm = decodedRpm
            }
        }

        let throttle = min(100, Int(p[35]))

        let torqueNm: Double?
        if let busP, let rpm {
            if abs(rpm) >= 20 {
                let rawTorque = (busP / 1000.0) * 9549.0 / Double(abs(rpm))
                torqueNm = min(250.0, max(-250.0, rawTorque))
            } else if rpm == 0 && abs(busP) < 10.0 {
                torqueNm = 0.0
            } else {
                torqueNm = nil
            }
        } else {
            torqueNm = nil
        }

        // [63] 高 4 bit 是组包块索引（0x50..0xC0），只有低 4 bit 为 DTC。
        let f60: UInt8 = p.count >= 64 ? p[60] : 0
        let f61: UInt8 = p.count >= 64 ? p[61] : 0
        let f62: UInt8 = p.count >= 64 ? p[62] : 0
        let f63: UInt8 = p.count >= 64 ? (p[63] & 0x0F) : 0
        let dtc = String(format: "%02X%02X%02X%02X", f60, f61, f62, f63)
        // runState==2 是 N 档停止，不是故障
        let hasFault = sysFaultLevel > 0 || f60 != 0 || f61 != 0 || f62 != 0 || f63 != 0

        currentState.motor = ZeehoMotorState(
            speedRealKmh: speedReal,
            controllerTempC: controllerTemp,
            motorTempC: motorTemp,
            runState: runState,
            assistGear: assistGear,
            easyGo: easyGo,
            unlockSpdLim: unlockSpdLim,
            busVoltage: busU,
            busCurrent: busI,
            busPowerW: busP,
            driveMode: driveModeState,
            isCruise: cruise,
            cruiseTargetSpeedKmh: cruiseTarget,
            speedLimitFeedbackKmh: speedLimitFeedbackKmh,
            driveGear: gearStr,
            rawGearByte: rawGear,
            gearPos: gearPos,
            reverseCar: reverseCar,
            dacActive: dacActive,
            pGearBtn: pGearBtn,
            cruiseBtn: cruiseBtn,
            sideStandDown: sideStandDown,
            etcsActive: etcsActive,
            sysFaultLevel: sysFaultLevel,
            matrixVers: matrixVers,
            battCpSetFb: battCpSetFb,
            battUPltfrmSetFb: battUPltfrmSetFb,
            drivingMode3: drivingMode3,
            rpm: rpm,
            throttlePercent: throttle,
            torqueNm: torqueNm,
            hasFault: hasFault,
            dtcHex: dtc,
            timestamp: now
        )
        currentState.lastMotorAt = now
    }

    private func decodeBms49(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 8 else { return }

        let rawVolt = (UInt16(p[1]) << 8) | UInt16(p[2])
        let volt: Double? = {
            guard rawVolt != 0xFFFF && rawVolt != 0 else { return nil }
            let v = Double(rawVolt) / 10.0
            return (10.0...120.0).contains(v) ? v : nil
        }()

        let rawSoc = p[0]
        let soc: Double?
        if rawSoc == 0xFF || (rawSoc == 0 && (volt == nil || volt! < 10.0)) {
            soc = nil
        } else {
            soc = min(100.0, Double(rawSoc) * 0.5)
        }

        let rawCur = (UInt16(p[3]) << 8) | UInt16(p[4])
        let cur: Double? = {
            guard rawCur != 0xFFFF && rawCur != 0 else { return nil }
            var c = (Double(rawCur) - 5000.0) / 10.0
            if Self.invertBmsCurrentSign {
                c = -c
            }
            return (-300.0...300.0).contains(c) ? c : nil
        }()

        let rawTemp = p[5]
        let temp: Double? = {
            guard rawTemp != 0xFF && rawTemp != 0x00 else { return nil }
            let t = Double(rawTemp) - 40.0
            return (-40.0...150.0).contains(t) ? t : nil
        }()

        // [6] 可用 SOC 与 [0] 同属 0..200 量纲（0.5% / LSB）
        let availSoc: Double? = p[6] == 0xFF ? nil : min(100.0, Double(p[6]) * 0.5)

        let eba = p[7] & 0x03
        let eae = (p[7] >> 2) & 0x03
        let charging = (eae == 2)

        let platformFb = p.count >= 9 ? (p[8] & 0x0F) : 0
        let mfrCode = p.count >= 9 ? ((p[8] >> 4) & 0x0F) : 0
        let capacityFb = p.count >= 10 ? ((p[9] >> 4) & 0x0F) : 0
        let skSts = p.count >= 14 ? ((p[13] >> 6) & 0x03) : 0

        var soe: Double?
        if p.count >= 11 {
            let rawSoe = UInt16(p[10]) | ((UInt16(p[9]) & 0x0F) << 8)
            if (1...0xFFE).contains(rawSoe) {
                soe = Double(rawSoe) / 10.0
            }
        }

        var pwrCns: Double?
        if p.count >= 13 {
            let raw = (UInt16(p[11]) << 8) | UInt16(p[12])
            if raw != 0xFFFF && raw != 0 { pwrCns = Double(raw) }
        }

        currentState.bms = ZeehoBmsState(
            sourceAddr: 0x49,
            soc: soc,
            totalVoltage: volt,
            current: cur,
            batteryTemp: temp,
            availableSoc: availSoc,
            isCharging: charging,
            eba: eba,
            eae: eae,
            platformFb: platformFb,
            mfrCode: mfrCode,
            capacityFb: capacityFb,
            skSts: skSts,
            soeWh: soe,
            powerWh: pwrCns,
            timestamp: now
        )
        currentState.lastBms49At = now
        currentState.lastBmsAt = now
    }

    private func decodeBms51AndDashFeedback(_ p: [UInt8], now: TimeInterval) {
        // 1. 合并 DASH 反馈位，但不刷新 lastDashAt（避免掩盖 0x81 掉线）
        if p.count >= 10 {
            let matrixVersion = (p[0] >> 3) & 0x1F
            let recoverFactory = ((p[1] >> 4) & 0x01) != 0
            let powerState = p[9] & 0x03
            currentState.dashFeedback = ZeehoDashFeedback(
                matrixVersion: matrixVersion,
                recoverFactory: recoverFactory,
                powerState: powerState
            )
            if var existingDash = currentState.dash {
                existingDash.matrixVersion = matrixVersion
                existingDash.powerState = powerState
                currentState.dash = existingDash
            }
        }

        // 2. 锂电电芯扩展区（需完整 >=63B）
        guard p.count >= 63 else { return }

        let socRaw = p[18]
        let soc: Double? = (socRaw == 0xFF || socRaw == 0) ? nil : min(100.0, Double(socRaw) * 0.5)

        let vRaw = (UInt16(p[19]) << 8) | UInt16(p[20])
        let volt: Double? = {
            guard vRaw != 0xFFFF && vRaw != 0 else { return nil }
            let v = Double(vRaw) / 10.0
            return (10.0...120.0).contains(v) ? v : nil
        }()

        let iRaw = (UInt16(p[21]) << 8) | UInt16(p[22])
        let cur: Double? = {
            guard iRaw != 0xFFFF else { return nil }
            var c = (Double(iRaw) - 5000.0) / 10.0
            if Self.invertBmsCurrentSign {
                c = -c
            }
            return (-300.0...300.0).contains(c) ? c : nil
        }()

        let sohPct: Int? = p[28] == 0xFF ? nil : min(100, Int(p[28]))
        let cyclesRaw = (UInt16(p[40]) << 8) | UInt16(p[41])
        let cycles: Int? = cyclesRaw == 0xFFFF ? nil : Int(cyclesRaw)
        let tMax: Double? = {
            guard p[42] != 0xFF else { return nil }
            let t = Double(p[42]) - 40.0
            return (-40.0...150.0).contains(t) ? t : nil
        }()
        let tMin: Double? = {
            guard p[43] != 0xFF else { return nil }
            let t = Double(p[43]) - 40.0
            return (-40.0...150.0).contains(t) ? t : nil
        }()
        let chargeState = p[15] & 0x07
        let dtcHex = p[59..<63].map { String(format: "%02X", $0) }.joined()

        let li = ZeehoLithiumBmsState(
            soc: soc,
            totalVoltage: volt,
            current: cur,
            cellTempMaxC: tMax,
            cellTempMinC: tMin,
            chargeState: chargeState,
            allowCharge: (p[23] & 0x01) != 0,
            batteryInhibit: (p[23] & 0x02) != 0,
            sohPercent: sohPct,
            cycles: cycles,
            dtcHex: dtcHex,
            timestamp: now
        )
        currentState.lithiumBms = li
        currentState.lastBms51At = now

        // 已有新鲜 0x49 时不得用 0x51 覆盖主 SOC/电压/电流/温度
        let bms49Fresh = currentState.lastBms49At > 0
            && abs(now - currentState.lastBms49At) <= ZeehoVehicleState.staleInterval
        if !bms49Fresh && (soc != nil || volt != nil) {
            currentState.bms = ZeehoBmsState(
                sourceAddr: 0x51,
                soc: soc,
                totalVoltage: volt,
                current: cur,
                batteryTemp: tMax,
                availableSoc: soc,
                isCharging: chargeState == 2,
                eba: 0,
                eae: chargeState,
                soeWh: nil,
                powerWh: nil,
                timestamp: now
            )
            currentState.lastBmsAt = now
        }
    }

    private func decodeRange(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 2 else { return }
        let rawRange = (UInt16(p[0]) << 8) | UInt16(p[1])
        let rangeKm: Double? = {
            guard rawRange != 0xFFFF else { return nil }
            let r = Double(rawRange) / 10.0
            return (0.0...1000.0).contains(r) ? r : nil
        }()
        let gameState: UInt8? = p.count >= 31 ? p[30] : nil
        let maintainRaw: UInt8? = p.count >= 32 ? p[31] : nil
        let gameId: String? = {
            guard p.count >= 39 else { return nil }
            let bytes = p[33..<39].prefix { $0 >= 0x20 && $0 < 0x7F }
            guard !bytes.isEmpty else { return nil }
            return String(bytes: bytes, encoding: .ascii)
        }()
        currentState.range = ZeehoRangeState(
            rangeKm: rangeKm,
            gameState: gameState,
            gameId: gameId,
            maintainRaw: maintainRaw,
            timestamp: now
        )
        currentState.lastRangeAt = now
    }

    private func decodeDash(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 15 else { return }

        let odoRaw = (UInt32(p[1]) << 12) | (UInt32(p[2]) << 4) | (UInt32(p[3]) >> 4)
        let totalDistance: Double? = (odoRaw == 0xFFFFF) ? nil : Double(odoRaw) / 10.0
        let chargeBars = p[3] & 0x0F

        let rawDashSpeed = (UInt16(p[4]) << 8) | UInt16(p[5])
        let speedHold = (rawDashSpeed == 0xFFFF)
        let dashSpeed: Double? = speedHold ? currentState.dash?.dashSpeedKmh : min(255.0, Double(rawDashSpeed) / 10.0)

        let tripRaw = Int((UInt32(p[8]) << 6) | (UInt32(p[9]) >> 2))
        let fault = p[6] & 0x03
        let light = p[10]
        let hornActive = (light & 0x20) != 0
        let fogLeft = (light & 0x40) != 0
        let fogRight = (light & 0x80) != 0
        let steerLock = (p[11] & 0x04) != 0
        let vehLock = (p[13] & 0x80) != 0
        let seatLock = (p[14] & 0x01) != 0

        let storageBoxOn = p.count >= 24 ? ((p[23] & 0x08) != 0) : false
        let warnLevel = p.count >= 41 ? ((p[40] >> 4) & 0x03) : 0
        let wifiMode = p.count >= 41 ? ((p[40] >> 6) & 0x03) : 0
        let dtcBcm = p.count >= 64 ? p[62] : 0
        let dtcDash = p.count >= 64 ? ((p[63] & 0x0F) << 1) : 0

        currentState.dash = ZeehoDashState(
            totalDistanceKm: totalDistance,
            dashSpeedKmh: dashSpeed,
            speedHold: speedHold,
            tripRaw: tripRaw,
            chargeBars: chargeBars,
            faultByte: fault,
            warnLevel: warnLevel,
            wifiMode: wifiMode,
            lightDriveByte: light,
            hornActive: hornActive,
            fogLeft: fogLeft,
            fogRight: fogRight,
            steeringLock: steerLock,
            vehicleLock: vehLock,
            seatLock: seatLock,
            storageBoxOn: storageBoxOn,
            dtcBcm: dtcBcm,
            dtcDash: dtcDash,
            matrixVersion: currentState.dashFeedback?.matrixVersion ?? currentState.dash?.matrixVersion,
            powerState: currentState.dashFeedback?.powerState ?? currentState.dash?.powerState,
            timestamp: now
        )
        currentState.lastDashAt = now
    }

    private func decodeTboxConfig(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 64 else { return }
        let b6 = p[6]
        let b9 = p[9]
        let b18 = p[18]
        let maintRaw = (Int(p[20]) << 1) | Int((p[21] >> 7) & 0x01)
        let maintDays = (1...510).contains(maintRaw) ? maintRaw : nil
        currentState.tboxConfig = ZeehoTboxConfigState(
            otaRunning: (b6 & 0x04) != 0,
            bleLinked: (b6 & 0x08) != 0,
            speedLimitUnlocked: ((b9 >> 6) & 0x03) != 0,
            bsdSet: b18 & 0x03,
            rcwSet: (b18 >> 2) & 0x03,
            maxSpeedKmh: Int(p[33]),
            accurateRangeMode: (p[44] >> 2) & 0x03,
            maintenanceDays: maintDays,
            timestamp: now
        )
        currentState.lastTboxAt = now
    }

    private func decodeTpms(_ p: [UInt8], now: TimeInterval) {
        guard p.count >= 6 else { return }
        let allFF = p.prefix(6).allSatisfy { $0 == 0xFF }
        let hex = p.prefix(12).map { String(format: "%02X", $0) }.joined()
        currentState.tpms = ZeehoTpmsState(present: !allFF, rawHex: hex, timestamp: now)
        currentState.lastTpmsAt = now
    }
}
