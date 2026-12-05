// SPDX-License-Identifier: GPL-3.0-or-later
// Capability profile adapted from PlayPort AirPlayInfoPlist/AirPlayHid.
import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum CarPlayInfo {
    static let displayID = "b7e6c5a0-1111-4000-8000-000000000001"
    static let clusterDisplayID = "b7e6c5a0-1111-4000-8000-000000000002"
    static let defaultClusterURL = "maps:/car/instrumentcluster/map"
    static let altScreenSuggestUIURLs = [
        "maps:/car/instrumentcluster",
        "maps:/car/instrumentcluster/map",
        "maps:/car/instrumentcluster/instructioncard"
    ]
    /// HID device uuids; reports name them in hidSendReport.
    enum HID {
        static let knob = "2a2a2a2b"
        static let media = "2a2a2a2c"
        static let telephony = "2a2a2a2d"
    }
    private static let displayFeatureKnobs = 0x02
    static let defaultWidthPhysicalMM = 200

    static func features(audio: Bool) -> UInt64 { audio ? 0x615653aee2 : 0x615653aee2 & ~UInt64(0x10004540a00) }

    /// 30–60 in steps of 5 (round half up), as the iPhone expects for maxFPS.
    static func sanitizedFPS(_ fps: Int) -> Int {
        let clamped = min(60, max(30, fps))
        return ((clamped - 30) + 2) / 5 * 5 + 30
    }

    static func build(_ config: ReceiverConfiguration, altScreenInitialURL: String? = nil) -> [String: Any] {
        let area: [String: Any] = ["widthPixels": config.width, "heightPixels": config.height, "originXPixels": 0, "originYPixels": 0]
        var view = area; var safe = area; safe["drawUIOutsideSafeArea"] = true; view["safeArea"] = safe
        let widthPhysical = config.widthPhysicalMM
        let heightPhysical = max(1, Int((Double(widthPhysical) * Double(config.height) / Double(config.width)).rounded()))
        // Pure rotary/knob primary input (3) keeps the CarPlay focus ring always visible
        // and adapts Maps / Apps to handlebar-only navigation.
        let mainInitialStream: [String: Any] = ["originXPixels": 0, "originYPixels": 0, "zIndex": 0, "uuid": displayID]
        let display: [String: Any] = ["uuid": displayID, "uid": displayID, "type": 110, "maxFPS": sanitizedFPS(config.maxFPS),
            "widthPixels": config.width, "heightPixels": config.height,
            "widthPhysical": widthPhysical, "heightPhysical": heightPhysical,
            "features": displayFeatureKnobs, "primaryInputDevice": 3,
            // 0 = automatic; the live day/night state follows with setNightMode.
            "uiAppearanceMode": 0, "uiAppearanceSetting": 0, "mapAppearanceMode": 0, "mapAppearanceSetting": 0,
            "initialVideoStreams": [mainInitialStream],
            "viewAreas": [view], "initialViewArea": 0]
        let resource: [String: Any] = ["resourceID": 1, "transferType": 1, "transferPriority": 100,
            "takeConstraint": 100, "borrowConstraint": 100, "unborrowConstraint": 100]
        var resources = [resource]
        // 音频 resource 必须常量保留：极核模式即便不播放声音，能力表里没有它，
        // iOS 16 会停在控制会话，永不发起视频流 SETUP（与阿龙工程同因）。
        var audioResource = resource; audioResource["resourceID"] = 2; resources.append(audioResource)
        let modes: [String: Any] = ["resources": resources, "appStates": [
            ["appStateID": 2, "state": false], ["appStateID": 1, "speechMode": -1], ["appStateID": 3, "state": false]]]
        let hidDevices = [
            hidDevice(HID.knob, name: "ZYNPG_JH 旋钮", descriptor: knobDescriptor),
            hidDevice(HID.media, name: "ZYNPG_JH 多媒体键", descriptor: mediaDescriptor),
            hidDevice(HID.telephony, name: "ZYNPG_JH 电话键", descriptor: telephonyDescriptor)
        ]
        var displays: [[String: Any]] = [display]
        var extendedFeatures = ["vocoderInfo", "enhancedRequestCarUI"]
        if config.altScreenEnabled {
            var altSafe = area
            if config.width == 1024 && config.height == 600 {
                altSafe["originXPixels"] = 256
                altSafe["originYPixels"] = 60
                altSafe["widthPixels"] = 512
                altSafe["heightPixels"] = 476
            }
            var altView = area
            altView["safeArea"] = altSafe
            altView["drawUIOutsideSafeArea"] = false
            altView["viewAreaTransitionControl"] = false
            let altInitialStream: [String: Any] = ["originXPixels": 0, "originYPixels": 0, "zIndex": 0, "uuid": clusterDisplayID]
            let altDisplay: [String: Any] = [
                "uuid": clusterDisplayID,
                "uid": clusterDisplayID,
                "name": "Instrument Cluster",
                "properties": ["Instrument Cluster"],
                "type": 111,
                "maxFPS": 30,
                "widthPixels": config.width,
                "heightPixels": config.height,
                "widthPhysical": widthPhysical,
                "heightPhysical": heightPhysical,
                "features": 0,
                "uiAppearanceMode": 0,
                "uiAppearanceSetting": 0,
                "mapAppearanceMode": 0,
                "mapAppearanceSetting": 0,
                "initialVideoStreams": [altInitialStream],
                "initialURL": altScreenInitialURL ?? defaultClusterURL,
                "viewAreas": [altView],
                "initialViewArea": 0
            ]
            displays.append(altDisplay)
            extendedFeatures.append("altScreen")
        }
        var info: [String: Any] = ["sourceVersion": "509.11", "features": NSNumber(value: features(audio: true)), "statusFlags": 4,
            "model": "ZYNPG_JH1,1", "manufacturer": "ZYNPG_JH", "deviceID": config.deviceID,
            "bluetoothIDs": [config.deviceID], "name": config.name, "rightHandDrive": config.rightHandDrive,
            "keepAliveLowPower": false, "keepAliveSendStatsAsBody": false, "modes": modes,
            "extendedFeatures": extendedFeatures,
            "displays": displays, "hidDevices": hidDevices]
        if config.altScreenEnabled { info["altScreenSuggestUIURLs"] = altScreenSuggestUIURLs }
        if config.videoCodec == .h265 { info["hevcInfo"] = [String: Any]() }
        if let icon = config.oemIconPNG, let size = vehicleButtonSize(in: config) {
            // The car button on the CarPlay home screen; tapping it sends requestUI.
            info["oemIconVisible"] = true
            info["oemIconLabel"] = config.oemIconLabel
            info["oemIcons"] = [["imageData": icon, "widthPixels": size, "heightPixels": size, "prerendered": true] as [String: Any]]
        }
        // 极核能力表：不声明 media 时也要保留 compatibility/default/alert/telephony/
        // speechRecognition，否则 iOS 16 只建立控制会话，永远不发起视频流 SETUP。
        let audioTypes: [(Int, String)]
        let audioProfiles: [(Int, String, Int, Int)]
        if config.audioEnabled {
            audioTypes = [(100,"compatibility"),(101,"compatibility"),(100,"default"),
                (100,"media"),(100,"alert"),(100,"telephony"),(100,"speechRecognition"),(101,"default")]
            audioProfiles = [
                (100, "compatibility", 0x8854, 0x54),
                (101, "compatibility", 0x8800, 0),
                (100, "default", 0x30000050, 0x30000050),
                (100, "media", 0x8800, 0),
                (100, "alert", 0x40008800, 0),
                (100, "telephony", 0x70000150, 0x70000150),
                (100, "speechRecognition", 0x20000040, 0x20000040),
                (101, "default", 0x40008800, 0),
                (102, "media", 0xc00000, 0)]
        } else {
            audioTypes = [(100,"compatibility"),(101,"compatibility"),(100,"default"),
                (100,"alert"),(100,"telephony"),(100,"speechRecognition"),(101,"default")]
            audioProfiles = [
                (100, "compatibility", 0x8854, 0x54),
                (101, "compatibility", 0x8800, 0),
                (100, "default", 0x30000050, 0x30000050),
                (100, "alert", 0x40008800, 0),
                (100, "telephony", 0x70000150, 0x70000150),
                (100, "speechRecognition", 0x20000040, 0x20000040),
                (101, "default", 0x40008800, 0)]
        }
        info["audioFormats"] = audioProfiles.map { type, audioType, output, input -> [String: Any] in
            var entry: [String: Any] = ["type": type, "audioType": audioType, "audioOutputFormats": output]
            if input != 0 { entry["audioInputFormats"] = input }
            return entry
        }
        info["audioLatencies"] = (audioTypes + [(102,"media"),(102,"default")]).map { ["type": $0.0, "audioType": $0.1, "inputLatencyMicros": 0, "outputLatencyMicros": $0.0 == 102 ? 200000 : 50000] as [String: Any] }
            + [100, 101, 102].map { ["type": $0, "inputLatencyMicros": 0, "outputLatencyMicros": $0 == 102 ? 200000 : 50000] as [String: Any] }
        return info
    }

    /// Width of a square PNG from its IHDR chunk; nil unless it is square and at most 192 px.
    static func vehicleButtonSize(in config: ReceiverConfiguration) -> Int? {
        guard let png = config.oemIconPNG else { return nil }
        let bytes = [UInt8](png.prefix(24))
        guard bytes.count == 24, bytes[0] == 0x89, bytes[1] == 0x50 else { return nil }
        let width = bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }, height = bytes[20..<24].reduce(0) { $0 << 8 | Int($1) }
        return width == height && (1...192).contains(width) ? width : nil
    }

    #if canImport(UIKit)
    private static let cachedDashboardIconData: Data? = {
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 1).setFill()
            ctx.fill(rect)

            let cardRect = rect.insetBy(dx: 8, dy: 8)
            UIColor(red: 0.09, green: 0.14, blue: 0.22, alpha: 1).setFill()
            UIBezierPath(roundedRect: cardRect, cornerRadius: 24).fill()

            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.56)
            let radius: CGFloat = 34
            let start = CGFloat.pi * 0.78
            let end = CGFloat.pi * 2.22

            let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
            track.lineWidth = 8
            track.lineCapStyle = .round
            UIColor(white: 1, alpha: 0.16).setStroke()
            track.stroke()

            let activeEnd = start + (end - start) * 0.68
            let arc = UIBezierPath(arcCenter: center, radius: radius, startAngle: start, endAngle: activeEnd, clockwise: true)
            arc.lineWidth = 8
            arc.lineCapStyle = .round
            UIColor(red: 0.22, green: 0.83, blue: 1.0, alpha: 1).setStroke()
            arc.stroke()

            let needle = UIBezierPath()
            needle.move(to: center)
            needle.addLine(to: CGPoint(x: center.x + cos(activeEnd) * (radius - 8), y: center.y + sin(activeEnd) * (radius - 8)))
            needle.lineWidth = 4
            needle.lineCapStyle = .round
            UIColor(red: 0.0, green: 0.90, blue: 0.55, alpha: 1).setStroke()
            needle.stroke()

            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)).fill()
        }
        return image.pngData()
    }()

    static func defaultDashboardIconPNG() -> Data? { cachedDashboardIconData }
    #else
    static func defaultDashboardIconPNG() -> Data? { nil }
    #endif

    private static func hidDevice(_ uuid: String, name: String, descriptor: Data) -> [String: Any] {
        ["hidProductID": 1, "hidVendorID": 2, "hidCountryCode": 0, "uuid": uuid, "name": name,
         "displayUUID": displayID, "hidDescriptor": descriptor]
    }

    // MARK: HID reports

    /// [select | home<<1 | back<<2, x, y, wheel].
    static func knobReport(select: Bool = false, home: Bool = false, back: Bool = false, wheel: Int8 = 0) -> Data {
        Data([(select ? 1 : 0) | (home ? 2 : 0) | (back ? 4 : 0), 0, 0, UInt8(bitPattern: wheel)])
    }
    /// Indices into the media descriptor's usage array.
    enum MediaKey: UInt8 { case play = 1, pause = 2, playPause = 3, next = 4, previous = 5 }
    /// Indices into the telephony descriptor's usage array.
    enum TelephonyKey: UInt8 { case hookSwitch = 1, flash = 2, drop = 3, mute = 4 }

    // MARK: HID descriptors

    /// Multi-axis controller: button 1 = select, consumer AC Home / AC Back, 5 pad bits,
    /// absolute X/Y (unused, kept 0) and a relative wheel for focus movement.
    private static let knobDescriptor = Data([
        0x05,0x01,0x09,0x08,0xa1,0x01,
        0x05,0x09,0x09,0x01,0x15,0x00,0x25,0x01,0x75,0x01,0x95,0x01,0x81,0x02,
        0x05,0x0c,0x0a,0x23,0x02,0x0a,0x24,0x02,0x95,0x02,0x81,0x02,
        0x95,0x05,0x81,0x01,
        0x05,0x01,0x09,0x01,0xa1,0x00,
        0x09,0x30,0x09,0x31,0x15,0x81,0x25,0x7f,0x75,0x08,0x95,0x02,0x81,0x02,0xc0,
        0x09,0x38,0x15,0x81,0x25,0x7f,0x75,0x08,0x95,0x01,0x81,0x06,0xc0])
    /// Consumer control, 1-byte array: none, Play, Pause, Play/Pause, Next, Previous, AC Search.
    private static let mediaDescriptor = Data([
        0x05,0x0c,0x09,0x01,0xa1,0x01,0x15,0x00,0x25,0x06,0x05,0x0c,
        0x0a,0x00,0x00,0x0a,0xb0,0x00,0x0a,0xb1,0x00,0x0a,0xcd,0x00,
        0x0a,0xb5,0x00,0x0a,0xb6,0x00,0x0a,0x9e,0x02,
        0x75,0x08,0x95,0x01,0x81,0x00,0xc0])
    /// Telephony, 1-byte array: none, Hook Switch, Flash, Drop, Mute, keypad 0–9 * #, keyboard delete.
    private static let telephonyDescriptor = Data([
        0x05,0x0b,0x09,0x07,0xa1,0x01,0x15,0x00,0x25,0x11,0x05,0x0b,
        0x09,0x00,0x09,0x20,0x09,0x21,0x09,0x26,0x09,0x2f,
        0x09,0xb0,0x09,0xb1,0x09,0xb2,0x09,0xb3,0x09,0xb4,0x09,0xb5,
        0x09,0xb6,0x09,0xb7,0x09,0xb8,0x09,0xb9,0x09,0xba,0x09,0xbb,
        0x05,0x07,0x09,0x2a,
        0x75,0x08,0x95,0x01,0x81,0x00,0xc0])
}
