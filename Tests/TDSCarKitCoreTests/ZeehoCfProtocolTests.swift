import XCTest
@testable import TDSCarKitCore

final class ZeehoCfProtocolTests: XCTestCase {
    private func makeFrame(addr: UInt8, payload: [UInt8], corruptChecksum: Bool = false) -> Data {
        let len = UInt8(payload.count)
        var sum = Int(addr) &+ Int(len)
        for byte in payload {
            sum = (sum &+ Int(byte)) & 0xFF
        }
        let checksum = corruptChecksum ? UInt8((sum ^ 0xFF) & 0xFF) : UInt8(sum & 0xFF)
        var bytes: [UInt8] = [0x43, 0x46, addr, len]
        bytes.append(contentsOf: payload)
        bytes.append(checksum)
        bytes.append(contentsOf: [0x45, 0x44])
        return Data(bytes)
    }

    func testStreamParserBinaryAndSplitChunks() {
        let parser = ZeehoCfStreamParser()
        let payload = [UInt8](repeating: 0x11, count: 8)
        let frameData = makeFrame(addr: 0x59, payload: payload)
        let noisy = Data([0x00, 0x43, 0x99]) + frameData

        // Split into 3 arbitrary fragments across header/body/tail
        let part1 = noisy.subdata(in: 0..<5)
        let part2 = noisy.subdata(in: 5..<11)
        let part3 = noisy.subdata(in: 11..<noisy.count)

        XCTAssertTrue(parser.offer(part1).isEmpty)
        XCTAssertTrue(parser.offer(part2).isEmpty)
        let parsed = parser.offer(part3)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].addr, 0x59)
        XCTAssertEqual(parsed[0].payload, Data(payload))
        XCTAssertTrue(parsed[0].sumOk)
        XCTAssertEqual(parser.totalFrames, 1)
        XCTAssertEqual(parser.sumFailures, 0)
    }

    func testStreamParserChecksumFailureAndAsciiHex() {
        let parser = ZeehoCfStreamParser()
        let bad = makeFrame(addr: 0x49, payload: [1, 2, 3, 4], corruptChecksum: true)
        let parsedBad = parser.offer(bad)
        XCTAssertEqual(parsedBad.count, 1)
        XCTAssertFalse(parsedBad[0].sumOk)
        XCTAssertEqual(parser.sumFailures, 1)

        parser.reset()
        let good = makeFrame(addr: 0x41, payload: [0x05, 0xE3])
        let hexString = good.map { String(format: "%02X", $0) }.joined(separator: " ")
        let hexBytes = Data(hexString.utf8)
        let splitIdx = 7 // odd nibble boundary
        XCTAssertTrue(parser.offer(hexBytes.subdata(in: 0..<splitIdx)).isEmpty)
        let parsedHex = parser.offer(hexBytes.subdata(in: splitIdx..<hexBytes.count))
        XCTAssertEqual(parsedHex.count, 1)
        XCTAssertEqual(parsedHex[0].addr, 0x41)
        XCTAssertEqual(parsedHex[0].payload, Data([0x05, 0xE3]))
        XCTAssertTrue(parsedHex[0].sumOk)
    }

    func testStreamParserOverflowTrim() {
        let parser = ZeehoCfStreamParser()
        let garbage = Data(repeating: 0xAA, count: 5000)
        XCTAssertTrue(parser.offer(garbage).isEmpty)
        let valid = makeFrame(addr: 0x41, payload: [0x01, 0x2C])
        let out = parser.offer(valid)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].addr, 0x41)
    }

    func testDecoderMotorBmsRangeDashAndIgnoredFrames() {
        let decoder = ZeehoCfDecoder()
        let t0: TimeInterval = 1000

        // 0x59 Motor: speed 42.5 km/h (0x01A9), motorTemp 50C ((50+50)/0.75 = 133 -> 49.75C),
        // busU = 72.0V (raw 1720 = 0x6B8), busI = 25.0A (raw 1250 = 0x4E2), mode sport (bit5),
        // gear D ([30]=0x04), rpm 1500 (11500 + valid bit -> 0xAC 0xEC), throttle 60%
        var motor = [UInt8](repeating: 0, count: 64)
        motor[0] = 0x01; motor[1] = 0xA9 // 425 / 10 = 42.5
        motor[2] = 133
        motor[3] = 5 // ready
        motor[5] = 0x06; motor[6] = 0xB8 // busU 72.0V
        motor[7] = 0x04; motor[8] = 0xE2 // busI 25.0A
        motor[26] = 0x20 // sport
        motor[30] = 0x04 // D
        let rpmVal = UInt16(1500 + 10000)
        motor[32] = UInt8((rpmVal >> 8) & 0x7F) | 0x80
        motor[33] = UInt8(rpmVal & 0xFF)
        motor[35] = 60
        decoder.decode(ZeehoCfFrame(addr: 0x59, payload: Data(motor), sumOk: true), now: t0)

        // Cruise pack (bit5+bit6) must preserve previous .sport mode
        var motorCruise = motor
        motorCruise[26] = 0x60
        decoder.decode(ZeehoCfFrame(addr: 0x59, payload: Data(motorCruise), sumOk: true), now: t0 + 0.1)
        XCTAssertEqual(decoder.currentState.motor?.driveMode, .sport)
        XCTAssertEqual(decoder.currentState.motor?.isCruise, true)
        XCTAssertEqual(decoder.currentState.motor?.driveGear, "D")
        XCTAssertEqual(decoder.currentState.motor?.rpm, 1500)
        XCTAssertEqual(decoder.currentState.motor?.throttlePercent, 60)

        // 0x49 Lead-acid BMS: SOC 85% (raw 170), 72.4V (724 = 0x02D4), current 10.0A (5100 = 0x13EC),
        // temp 28C (68), charging false
        var bms = [UInt8](repeating: 0, count: 16)
        bms[0] = 170
        bms[1] = 0x02; bms[2] = 0xD4
        bms[3] = 0x13; bms[4] = 0xEC
        bms[5] = 68
        bms[6] = 85
        bms[7] = 0x00
        bms[9] = 0x09; bms[10] = 0x60 // 2400 -> 240.0 Wh
        decoder.decode(ZeehoCfFrame(addr: 0x49, payload: Data(bms), sumOk: true), now: t0 + 0.1)

        // 0x51 must NOT overwrite 0x49 SOC
        let fake51 = [UInt8](repeating: 0x80, count: 32)
        decoder.decode(ZeehoCfFrame(addr: 0x51, payload: Data(fake51), sumOk: true), now: t0 + 0.2)
        XCTAssertEqual(decoder.currentState.bms?.soc, 85.0)

        // 0x41 Range: 150.7 km (0x05E3)
        decoder.decode(ZeehoCfFrame(addr: 0x41, payload: Data([0x05, 0xE3]), sumOk: true), now: t0 + 0.2)
        XCTAssertEqual(decoder.currentState.range?.rangeKm, 150.7)

        // 0x81 Dash: odo 1234.5 km -> 12345 = 0x003039 -> b1=0x03, b2=0x03, b3=0x90
        // trip 12.3 km -> 123 = 0x07B -> (b8=1, b9=0xEC)
        // light: leftTurn (0x01) + highBeam (0x04)
        var dash = [UInt8](repeating: 0, count: 16)
        dash[1] = 0x03; dash[2] = 0x03; dash[3] = 0x90
        dash[4] = 0x01; dash[5] = 0xA9
        dash[8] = 0x01; dash[9] = 0xEC
        dash[10] = 0x05
        decoder.decode(ZeehoCfFrame(addr: 0x81, payload: Data(dash), sumOk: true), now: t0 + 0.2)

        let freshTelemetry = decoder.currentState.toTelemetry(at: t0 + 0.3)
        XCTAssertEqual(freshTelemetry.speedKmh ?? -1, 42.5, accuracy: 0.01)
        XCTAssertEqual(freshTelemetry.soc ?? -1, 85.0, accuracy: 0.01)
        XCTAssertEqual(freshTelemetry.availableSoc ?? -1, 42.5, accuracy: 0.01)
        XCTAssertEqual(freshTelemetry.voltageV ?? -1, 72.4, accuracy: 0.01)
        XCTAssertEqual(freshTelemetry.controllerTempC ?? -999, 49.75, accuracy: 0.01)
        // Prefers motor bus power (72.0 * 25.0 = 1800W) over BMS current while motor is fresh
        XCTAssertEqual(freshTelemetry.currentA ?? -1, 25.0, accuracy: 0.1)
        XCTAssertEqual(freshTelemetry.powerW ?? -1, 1800.0, accuracy: 1.0)
        XCTAssertTrue(freshTelemetry.leftTurn)
        XCTAssertFalse(freshTelemetry.rightTurn)
        XCTAssertTrue(freshTelemetry.highBeam)
        XCTAssertEqual(freshTelemetry.totalDistanceKm ?? -1, 1234.5, accuracy: 0.1)
        XCTAssertEqual(freshTelemetry.tripKm ?? -1, 12.3, accuracy: 0.1)
    }

    func testMotorDtcBlockMaskingSideStandUnlockAndTorque() {
        let decoder = ZeehoCfDecoder()
        let t0: TimeInterval = 2000

        var motor = [UInt8](repeating: 0, count: 64)
        motor[0] = 0x01; motor[1] = 0x90 // 40.0 km/h
        motor[2] = 120 // controllerTemp = 40.0 C
        motor[3] = 0x80 | 0x40 | (2 << 3) | 5 // unlockSpdLim + easyGo + assist=2 + ready
        motor[5] = 0x06; motor[6] = 0xB8 // busU = 72.0 V
        motor[7] = 0x04; motor[8] = 0xE2 // busI = 25.0 A => 1800 W
        motor[21] = 0x05 // battCp = 5 -> 32Ah
        motor[22] = 16 // NEW_VERSION matrix
        motor[23] = 0x03 // 72V platform
        motor[24] = 0x04 // etcsActive
        motor[25] = 0x20 // sideStandDown
        motor[27] = 0x0A // real-bus motor temp outlier (-42.5C) -> must filter to nil
        motor[30] = 0x4F // gearPos=3 (D)
        let rpmVal = UInt16(1800 + 10000)
        motor[32] = UInt8((rpmVal >> 8) & 0x7F) | 0x80
        motor[33] = UInt8(rpmVal & 0xFF)
        motor[35] = 45
        motor[63] = 0xC0 // block marker only, low nibble 0 -> NOT a fault

        decoder.decode(ZeehoCfFrame(addr: 0x59, payload: Data(motor), sumOk: true), now: t0)
        let t = decoder.currentState.toTelemetry(at: t0 + 0.1)
        XCTAssertEqual(t.controllerTempC ?? -999, 40.0, accuracy: 0.01)
        XCTAssertNil(t.motorTempC)
        XCTAssertTrue(t.speedLimitUnlocked)
        XCTAssertTrue(t.sideStandDown)
        XCTAssertTrue(t.etcsActive)
        XCTAssertFalse(t.hasFault)
        XCTAssertEqual(t.assistGear, 2)
        XCTAssertEqual(t.matrixVersion, 16)
        XCTAssertEqual(t.batterySpecText, "72V 32Ah")
        XCTAssertEqual(t.torqueNm ?? -1, 9.549, accuracy: 0.05)

        // Low nibble fault + runState 2 ("驻车")
        var faultMotor = motor
        faultMotor[3] = 0x02
        faultMotor[63] = 0xC3
        decoder.decode(ZeehoCfFrame(addr: 0x59, payload: Data(faultMotor), sumOk: true), now: t0 + 0.2)
        let ft = decoder.currentState.toTelemetry(at: t0 + 0.25)
        XCTAssertTrue(ft.hasFault)
        XCTAssertEqual(ft.runStateText, "驻车")
        XCTAssertEqual(ft.motorDtcHex, "00000003")
    }

    func testBms51FallbackAndDashFeedbackWithoutRefreshingDashOnline() {
        let decoder = ZeehoCfDecoder()
        let t0: TimeInterval = 3000

        // 0x51 (63B) with matrixVersion=16 (16 << 3 = 0x80), SOC=80% (160), 72.0V, 12.0A, SOH=96%
        var p51 = [UInt8](repeating: 0, count: 63)
        p51[0] = 16 << 3
        p51[9] = 0x02
        p51[18] = 160 // 80.0%
        p51[19] = 0x02; p51[20] = 0xD0 // 72.0V
        p51[21] = 0x14; p51[22] = 0x00 // 5120 -> 12.0A
        p51[28] = 96
        p51[40] = 0x00; p51[41] = 42
        p51[42] = 65 // 25C
        p51[43] = 62 // 22C

        decoder.decode(ZeehoCfFrame(addr: 0x51, payload: Data(p51), sumOk: true), now: t0)
        // Must NOT refresh 0x81 dash online timestamp
        XCTAssertFalse(decoder.currentState.isDashOnline(at: t0 + 0.1))
        XCTAssertEqual(decoder.currentState.dashFeedback?.matrixVersion, 16)
        // Since 0x49 wasn't received, 0x51 acts as BMS fallback
        let liTelemetry = decoder.currentState.toTelemetry(at: t0 + 0.1)
        XCTAssertEqual(liTelemetry.soc ?? -1, 80.0, accuracy: 0.01)
        XCTAssertEqual(liTelemetry.sohPercent, 96)

        // Fresh 0x49 must override and resist 0x51 overwrites
        var p49 = [UInt8](repeating: 0, count: 14)
        p49[0] = 134 // 67.0%
        p49[1] = 0x02; p49[2] = 0xA8 // 68.0V
        p49[3] = 0x13; p49[4] = 0xEC // 10.0A
        p49[5] = 65 // 25C
        p49[6] = 134 // 67.0%
        p49[7] = 0x03 // EBA=3 (72V)
        p49[9] = (5 << 4) // EAC=5 (32Ah)
        decoder.decode(ZeehoCfFrame(addr: 0x49, payload: Data(p49), sumOk: true), now: t0 + 0.2)
        decoder.decode(ZeehoCfFrame(addr: 0x51, payload: Data(p51), sumOk: true), now: t0 + 0.3)

        let qsTelemetry = decoder.currentState.toTelemetry(at: t0 + 0.4)
        XCTAssertEqual(qsTelemetry.soc ?? -1, 67.0, accuracy: 0.01)
        XCTAssertEqual(qsTelemetry.availableSoc ?? -1, 67.0, accuracy: 0.01)
        XCTAssertEqual(qsTelemetry.batterySpecText, "72V 32Ah")
        // GD32 full range for 72V 32Ah is 95km -> 67% * 95 = 63.65km
        let eff = qsTelemetry.effectiveRange(at: t0 + 0.4)
        XCTAssertEqual(eff?.source, .gd32Table)
        XCTAssertEqual(eff?.km ?? -1, 63.65, accuracy: 0.1)
    }

    func testDashSpeedHoldTboxConfigAndTpmsAllFF() {
        let decoder = ZeehoCfDecoder()
        let t0: TimeInterval = 4000

        var dash = [UInt8](repeating: 0, count: 64)
        dash[1] = 0x01; dash[2] = 0x23; dash[3] = 0x45 // odo + 5 charge bars
        dash[4] = 0x01; dash[5] = 0x90 // 40.0 km/h
        dash[10] = 0x28 // lowBeam + horn
        dash[40] = 0x62 // warnLevel=2, wifiMode=1
        decoder.decode(ZeehoCfFrame(addr: 0x81, payload: Data(dash), sumOk: true), now: t0)
        XCTAssertEqual(decoder.currentState.dash?.dashSpeedKmh ?? -1, 40.0, accuracy: 0.01)

        // 0xFFFF speedHold preserves previous dash speed
        var dashHold = dash
        dashHold[4] = 0xFF; dashHold[5] = 0xFF
        decoder.decode(ZeehoCfFrame(addr: 0x81, payload: Data(dashHold), sumOk: true), now: t0 + 0.2)
        XCTAssertTrue(decoder.currentState.dash?.speedHold ?? false)
        XCTAssertEqual(decoder.currentState.dash?.dashSpeedKmh ?? -1, 40.0, accuracy: 0.01)

        var tbox = [UInt8](repeating: 0, count: 64)
        tbox[6] = 0x0C // otaRunning + bleLinked
        tbox[9] = 0x40 // speedLimitUnlocked
        tbox[33] = 95
        decoder.decode(ZeehoCfFrame(addr: 0x89, payload: Data(tbox), sumOk: true), now: t0 + 0.3)
        XCTAssertTrue(decoder.currentState.tboxConfig?.otaRunning ?? false)
        XCTAssertEqual(decoder.currentState.tboxConfig?.maxSpeedKmh, 95)

        let tpmsFF = [UInt8](repeating: 0xFF, count: 12)
        decoder.decode(ZeehoCfFrame(addr: 0x8D, payload: Data(tpmsFF), sumOk: true), now: t0 + 0.3)
        XCTAssertFalse(decoder.currentState.tpms?.present ?? true)
    }
}
