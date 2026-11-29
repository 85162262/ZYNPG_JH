import CoreGraphics
import CoreVideo
import Foundation
import UIKit

/// 纯 CPU (`CoreGraphics` + `UIKit` + `CVPixelBufferPool`) 的 CarPlay Ultra 双模式渲染器：
/// - 不使用 Metal/GPU，手机锁屏或 App 退入后台时仍可 60FPS 稳定运行；
/// - `.overlayBar` 模式将底部/顶部胶囊 `CGImage` 缓存至 ≤10Hz 重绘，每帧仅一次内存拷贝 + 单次 `CGContext.draw`，单帧耗时 <0.5ms；
/// - `.fullCluster` 模式直接在 `1024×600` 画布绘制 CarPlay Ultra 风格全屏数字仪表，并对车速与功率做 60FPS 指数阻尼插值。
final class ZeehoUltraRenderer {
    static let width = ZeehoOutput.width
    static let height = ZeehoOutput.height

    private static let pillOriginX: CGFloat = 112
    private static let pillBottomMargin: CGFloat = 10
    private static let pillWidth: CGFloat = 896
    private static let pillHeight: CGFloat = 46

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let pixelBufferPool: CVPixelBufferPool?

    // Cached pill, fusion foreground/vignette, and full cluster CGImages
    private var cachedPillImage: CGImage?
    private var lastPillRenderUptime: TimeInterval = -.infinity
    private var lastPillKey: PillCacheKey?
    private lazy var cachedFusionVignette: CGImage? = Self.buildFusionVignetteImage(colorSpace: colorSpace)
    private var cachedFusionImage: CGImage?
    private var lastFusionRenderUptime: TimeInterval = -.infinity
    private var lastFusionKey: DashboardCacheKey?
    private var cachedClusterImage: CGImage?
    private var lastClusterRenderUptime: TimeInterval = -.infinity
    private var lastClusterKey: DashboardCacheKey?

    // 60FPS damping state for full-screen cluster
    private var smoothSpeed: Double = 0
    private var smoothPowerKw: Double = 0
    private var lastStepUptime: TimeInterval?

    // Static font & formatter caches (renderer runs on Zeeho worker thread)
    private static let fontLock = NSLock()
    private static var fontCache: [String: UIFont] = [:]
    private static let clockLock = NSLock()
    private static let clockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "HH:mm"
        return df
    }()

    // Palette
    private static let obsidian = hex("#05080F")
    private static let glassFill = hex("#0E1522", alpha: 0.90)
    private static let cardFill = hex("#101826", alpha: 0.92)
    private static let bone = hex("#F5F7FA")
    private static let ash = hex("#8C9BB0")
    private static let iceCyan = hex("#38D4FF")
    private static let kelp = hex("#00E58B")
    private static let amber = hex("#FF9F1C")
    private static let ember = hex("#FF453A")

    private struct PillCacheKey: Equatable {
        let connected: Bool
        let boundName: String?
        let blinkOn: Bool
        let fresh: Bool
        let speedRounded: Int?
        let socRounded: Int?
        let powerDeciKw: Int?
        let voltageDeci: Int?
        let rangeRounded: Int?
        let rangeSourceRaw: Int?
        let gear: String?
        let modeRaw: Int
        let isCruise: Bool
        let isCharging: Bool
        let sideStandDown: Bool
        let hasFault: Bool
        let leftTurn: Bool
        let rightTurn: Bool
        let highBeam: Bool
        let lowBeam: Bool
        let positionLamp: Bool
    }

    private struct DashboardCacheKey: Equatable {
        let hasMapBackground: Bool
        let connected: Bool
        let boundName: String?
        let clockMinute: Int
        let blinkOn: Bool
        let speedReady: Bool
        let speedRounded: Int
        let speedHalfStep: Int
        let powerReady: Bool
        let powerCentiKw: Int
        let socRounded: Int?
        let availableSocRounded: Int?
        let rangeDeci: Int?
        let rangeSourceRaw: Int?
        let voltageDeci: Int?
        let currentDeci: Int?
        let throttle: Int?
        let controllerTempRounded: Int?
        let motorTempRounded: Int?
        let batTempRounded: Int?
        let rpm: Int?
        let torqueRounded: Int?
        let soeRounded: Int?
        let sohPercent: Int?
        let batterySpecText: String?
        let odoDeci: Int?
        let tripDeci: Int?
        let gear: String?
        let modeRaw: Int
        let isCruise: Bool
        let isCharging: Bool
        let isDischarge: Bool
        let runStateText: String?
        let assistGear: UInt8?
        let sideStandDown: Bool
        let speedLimitUnlocked: Bool
        let etcsActive: Bool
        let hasFault: Bool
        let motorDtcHex: String?
        let leftTurn: Bool
        let rightTurn: Bool
        let highBeam: Bool
        let lowBeam: Bool
        let positionLamp: Bool
        let overlayState: FusionOverlayState
    }

    init() {
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Self.width,
            kCVPixelBufferHeightKey: Self.height,
            kCVPixelBufferBytesPerRowAlignmentKey: Self.width * 4,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                             pixelAttributes as CFDictionary, &pool)
        self.pixelBufferPool = status == kCVReturnSuccess ? pool : nil
    }

    /// 模式 1：CarPlay 主画面 + 底部 Ultra 悬浮数据条（未绑定且无数据则零拷贝直通）。
    func compositeOverlay(onto source: CVPixelBuffer,
                          telemetry: ZeehoVehicleTelemetry,
                          connected: Bool,
                          boundName: String?,
                          now: TimeInterval) -> CVPixelBuffer? {
        let fresh = telemetry.isAnyFresh(at: now)
        guard connected || boundName != nil || fresh else {
            return source
        }
        guard CVPixelBufferGetWidth(source) == Self.width,
              CVPixelBufferGetHeight(source) == Self.height,
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              let dest = dequeueBuffer() else {
            return source
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        let blinkOn = (Int(now * 1000.0) / 350) % 2 == 0
        guard let pillImage = obtainPillImage(telemetry: telemetry, connected: connected, boundName: boundName,
                                              fresh: fresh, blinkOn: blinkOn, now: now, uptime: uptime) else {
            return source
        }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(dest, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dest, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        guard let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(dest) else {
            return source
        }

        let srcBPR = CVPixelBufferGetBytesPerRow(source)
        let dstBPR = CVPixelBufferGetBytesPerRow(dest)
        if srcBPR == dstBPR {
            memcpy(dstBase, srcBase, dstBPR * Self.height)
        } else {
            let copyBytes = min(srcBPR, dstBPR, Self.width * 4)
            for row in 0..<Self.height {
                memcpy(dstBase.advanced(by: row * dstBPR), srcBase.advanced(by: row * srcBPR), copyBytes)
            }
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: dstBase, width: Self.width, height: Self.height,
                                  bitsPerComponent: 8, bytesPerRow: dstBPR,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else {
            return source
        }

        // Unflipped CGContext: bottom-left origin; y = pillBottomMargin places the pill 10 px above the bottom edge.
        let drawRect = CGRect(
            x: Self.pillOriginX,
            y: Self.pillBottomMargin,
            width: Self.pillWidth,
            height: Self.pillHeight
        )
        ctx.draw(pillImage, in: drawRect)
        return dest
    }

    /// 模式 2：全屏 `1024×600` CarPlay Ultra 数字仪表盘（带状态键与 ≤15Hz CGImage 缓存）。
    func renderFullCluster(telemetry: ZeehoVehicleTelemetry,
                           connected: Bool,
                           boundName: String?,
                           now: TimeInterval,
                           overlayState: FusionOverlayState = .empty) -> CVPixelBuffer? {
        let (speedVal, powerVal) = stepMotionDamping(telemetry: telemetry, now: now)
        let uptime = ProcessInfo.processInfo.systemUptime
        guard let clusterImage = obtainClusterImage(
            telemetry: telemetry,
            connected: connected,
            boundName: boundName,
            now: now,
            uptime: uptime,
            displaySpeed: speedVal,
            displayPowerKw: powerVal,
            overlayState: overlayState
        ) else {
            return nil
        }

        guard let dest = dequeueBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(dest, [])
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }

        guard let base = CVPixelBufferGetBaseAddress(dest) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(dest)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: base, width: Self.width, height: Self.height,
                                  bitsPerComponent: 8, bytesPerRow: bpr,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.draw(clusterImage, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
        return dest
    }

    /// 模式 3：DiPlay 风格「融合地图仪表」——底层全幅铺设苹果原生 `altScreen (111)` 实时导航地图，
    /// 前景叠加已缓存的 1024×600 极核实车前景图层（静态 0 重绘，动态 ≤15Hz 更新）。
    func renderFusionDashboard(mapSource: CVPixelBuffer?,
                               telemetry: ZeehoVehicleTelemetry,
                               connected: Bool,
                               boundName: String?,
                               now: TimeInterval,
                               overlayState: FusionOverlayState = .empty) -> CVPixelBuffer? {
        guard let dest = dequeueBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(dest, [])
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }

        guard let dstBase = CVPixelBufferGetBaseAddress(dest) else { return nil }
        let dstBPR = CVPixelBufferGetBytesPerRow(dest)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: dstBase, width: Self.width, height: Self.height,
                                  bitsPerComponent: 8, bytesPerRow: dstBPR,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }

        let (speedVal, powerVal) = stepMotionDamping(telemetry: telemetry, now: now)

        var hasMapBackground = false
        if let mapSource,
           CVPixelBufferGetWidth(mapSource) == Self.width,
           CVPixelBufferGetHeight(mapSource) == Self.height,
           CVPixelBufferGetPixelFormatType(mapSource) == kCVPixelFormatType_32BGRA {
            CVPixelBufferLockBaseAddress(mapSource, .readOnly)
            if let srcBase = CVPixelBufferGetBaseAddress(mapSource) {
                let srcBPR = CVPixelBufferGetBytesPerRow(mapSource)
                if srcBPR == dstBPR {
                    memcpy(dstBase, srcBase, dstBPR * Self.height)
                } else {
                    let copyBytes = min(srcBPR, dstBPR, Self.width * 4)
                    for row in 0..<Self.height {
                        memcpy(dstBase.advanced(by: row * dstBPR), srcBase.advanced(by: row * srcBPR), copyBytes)
                    }
                }
                hasMapBackground = true
            }
            CVPixelBufferUnlockBaseAddress(mapSource, .readOnly)
        }

        if !hasMapBackground {
            ctx.setFillColor(red: 0.03, green: 0.05, blue: 0.09, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        if let overlay = obtainFusionOverlayImage(
            hasMapBackground: hasMapBackground,
            telemetry: telemetry,
            connected: connected,
            boundName: boundName,
            now: now,
            uptime: uptime,
            displaySpeed: speedVal,
            displayPowerKw: powerVal,
            overlayState: overlayState
        ) {
            ctx.draw(overlay, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
        }
        return dest
    }

    private func stepMotionDamping(telemetry: ZeehoVehicleTelemetry, now: TimeInterval) -> (speed: Double, powerKw: Double) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let dt = lastStepUptime.map { min(0.12, max(0.001, uptime - $0)) } ?? (1.0 / 60.0)
        lastStepUptime = uptime

        let speedFresh = telemetry.isMotorFresh(at: now) || telemetry.isDashFresh(at: now)
        let targetSpeed = (speedFresh ? telemetry.speedKmh : nil).flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        let powerFresh = telemetry.isMotorFresh(at: now) || telemetry.isBatteryFresh(at: now)
        let targetPowerKw = (powerFresh ? telemetry.powerW : nil).flatMap { $0.isFinite ? ($0 / 1000.0) : nil } ?? 0

        // 对齐 DiPlay-Android 阻尼：速度 45ms、功率圆弧 60ms
        let kSpeed = 1.0 - exp(-dt / 0.045)
        let kPower = 1.0 - exp(-dt / 0.060)
        smoothSpeed += (targetSpeed - smoothSpeed) * kSpeed
        smoothPowerKw += (targetPowerKw - smoothPowerKw) * kPower
        return (smoothSpeed, smoothPowerKw)
    }

    private static func buildFusionVignetteImage(colorSpace: CGColorSpace) -> CGImage? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))

        let dark = UIColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 0.86).cgColor
        let mid = UIColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 0.36).cgColor
        let clear = UIColor.clear.cgColor
        if let leftGrad = CGGradient(colorsSpace: colorSpace, colors: [dark, mid, clear] as CFArray, locations: [0, 0.72, 1]) {
            ctx.drawLinearGradient(leftGrad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 280, y: 0), options: [])
        }
        if let rightGrad = CGGradient(colorsSpace: colorSpace, colors: [dark, mid, clear] as CFArray, locations: [0, 0.72, 1]) {
            ctx.drawLinearGradient(rightGrad, start: CGPoint(x: CGFloat(width), y: 0), end: CGPoint(x: CGFloat(width - 280), y: 0), options: [])
        }
        // Top & bottom thin contrast bands (CG bottom-left origin: bottom is y=0, top is y=height)
        if let bottomGrad = CGGradient(colorsSpace: colorSpace, colors: [dark, clear] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(bottomGrad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 68), options: [])
        }
        if let topGrad = CGGradient(colorsSpace: colorSpace, colors: [dark, clear] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(topGrad, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: CGFloat(height - 64)), options: [])
        }
        return ctx.makeImage()
    }

    private func dequeueBuffer() -> CVPixelBuffer? {
        guard let pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }

    // MARK: - Full Cluster & Fusion Foreground Cache (0 redraw when steady, <= 15 Hz when updating)

    private func makeDashboardCacheKey(hasMapBackground: Bool,
                                       telemetry: ZeehoVehicleTelemetry,
                                       connected: Bool,
                                       boundName: String?,
                                       now: TimeInterval,
                                       displaySpeed: Double,
                                       displayPowerKw: Double,
                                       overlayState: FusionOverlayState) -> DashboardCacheKey {
        let motorFresh = telemetry.isMotorFresh(at: now)
        let batteryFresh = telemetry.isBatteryFresh(at: now)
        let dashFresh = telemetry.isDashFresh(at: now)
        let effectiveRange = telemetry.effectiveRange(at: now)
        let blinkOn = (Int(now * 1000.0) / 350) % 2 == 0
        return DashboardCacheKey(
            hasMapBackground: hasMapBackground,
            connected: connected,
            boundName: boundName,
            clockMinute: Int(now / 60.0),
            blinkOn: (dashFresh && (telemetry.leftTurn || telemetry.rightTurn)) ? blinkOn : false,
            speedReady: motorFresh || dashFresh,
            speedRounded: Int(max(0, displaySpeed).rounded()),
            speedHalfStep: Int((max(0, displaySpeed) * 2.0).rounded()),
            powerReady: motorFresh || batteryFresh,
            powerCentiKw: Int((displayPowerKw * 100.0).rounded()),
            socRounded: batteryFresh ? telemetry.soc.map { Int($0.rounded()) } : nil,
            availableSocRounded: batteryFresh ? telemetry.availableSoc.map { Int($0.rounded()) } : nil,
            rangeDeci: effectiveRange.map { Int(($0.km * 10.0).rounded()) },
            rangeSourceRaw: effectiveRange?.source.rawValue,
            voltageDeci: (batteryFresh || motorFresh) ? telemetry.voltageV.map { Int(($0 * 10.0).rounded()) } : nil,
            currentDeci: (batteryFresh || motorFresh) ? telemetry.currentA.map { Int(($0 * 10.0).rounded()) } : nil,
            throttle: motorFresh ? telemetry.throttlePercent : nil,
            controllerTempRounded: motorFresh ? telemetry.controllerTempC.map { Int($0.rounded()) } : nil,
            motorTempRounded: motorFresh ? telemetry.motorTempC.map { Int($0.rounded()) } : nil,
            batTempRounded: batteryFresh ? telemetry.batteryTempC.map { Int($0.rounded()) } : nil,
            rpm: motorFresh ? telemetry.rpm : nil,
            torqueRounded: motorFresh ? telemetry.torqueNm.map { Int(($0 * 10.0).rounded()) } : nil,
            soeRounded: batteryFresh ? telemetry.soeWh.map { Int($0.rounded()) } : nil,
            sohPercent: batteryFresh ? telemetry.sohPercent : nil,
            batterySpecText: telemetry.batterySpecText,
            odoDeci: dashFresh ? telemetry.totalDistanceKm.map { Int(($0 * 10.0).rounded()) } : nil,
            tripDeci: dashFresh ? telemetry.tripKm.map { Int(($0 * 10.0).rounded()) } : nil,
            gear: motorFresh ? telemetry.driveGear : nil,
            modeRaw: telemetry.driveMode.rawValue,
            isCruise: motorFresh && telemetry.isCruise,
            isCharging: batteryFresh && telemetry.isCharging,
            isDischarge: telemetry.isDischarge(at: now),
            runStateText: motorFresh ? telemetry.runStateText : nil,
            assistGear: motorFresh ? telemetry.assistGear : nil,
            sideStandDown: motorFresh && telemetry.sideStandDown,
            speedLimitUnlocked: telemetry.speedLimitUnlocked,
            etcsActive: motorFresh && telemetry.etcsActive,
            hasFault: telemetry.hasFault,
            motorDtcHex: telemetry.motorDtcHex,
            leftTurn: dashFresh && telemetry.leftTurn,
            rightTurn: dashFresh && telemetry.rightTurn,
            highBeam: dashFresh && telemetry.highBeam,
            lowBeam: dashFresh && telemetry.lowBeam,
            positionLamp: dashFresh && telemetry.positionLamp,
            overlayState: overlayState
        )
    }

    private func renderOffscreenCGImage(_ draw: (CGContext) -> Void) -> CGImage? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: Self.width, height: Self.height,
                                  bitsPerComponent: 8, bytesPerRow: Self.width * 4,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        return autoreleasepool {
            ctx.clear(CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            draw(ctx)
            return ctx.makeImage()
        }
    }

    private func obtainClusterImage(telemetry: ZeehoVehicleTelemetry, connected: Bool, boundName: String?,
                                    now: TimeInterval, uptime: TimeInterval,
                                    displaySpeed: Double, displayPowerKw: Double,
                                    overlayState: FusionOverlayState) -> CGImage? {
        let key = makeDashboardCacheKey(hasMapBackground: false, telemetry: telemetry, connected: connected,
                                        boundName: boundName, now: now, displaySpeed: displaySpeed,
                                        displayPowerKw: displayPowerKw, overlayState: overlayState)
        if let cachedClusterImage, lastClusterKey == key || uptime - lastClusterRenderUptime < 0.066 {
            return cachedClusterImage
        }
        let image = renderOffscreenCGImage { ctx in
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(Self.height))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            drawFullCluster(
                rect: CGRect(x: 0, y: 0, width: Self.width, height: Self.height),
                telemetry: telemetry,
                connected: connected,
                boundName: boundName,
                now: now,
                displaySpeed: displaySpeed,
                displayPowerKw: displayPowerKw,
                overlayState: overlayState
            )
            UIGraphicsPopContext()
            ctx.restoreGState()
        }
        if let image {
            cachedClusterImage = image
            lastClusterKey = key
            lastClusterRenderUptime = uptime
        }
        return image ?? cachedClusterImage
    }

    private func obtainFusionOverlayImage(hasMapBackground: Bool, telemetry: ZeehoVehicleTelemetry,
                                          connected: Bool, boundName: String?,
                                          now: TimeInterval, uptime: TimeInterval,
                                          displaySpeed: Double, displayPowerKw: Double,
                                          overlayState: FusionOverlayState) -> CGImage? {
        let key = makeDashboardCacheKey(hasMapBackground: hasMapBackground, telemetry: telemetry, connected: connected,
                                        boundName: boundName, now: now, displaySpeed: displaySpeed,
                                        displayPowerKw: displayPowerKw, overlayState: overlayState)
        if let cachedFusionImage,
           lastFusionKey == key || (lastFusionKey?.hasMapBackground == hasMapBackground && uptime - lastFusionRenderUptime < 0.066) {
            return cachedFusionImage
        }
        let image = renderOffscreenCGImage { ctx in
            if hasMapBackground, let vignette = cachedFusionVignette {
                ctx.draw(vignette, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            }
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(Self.height))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            drawFusionForeground(
                rect: CGRect(x: 0, y: 0, width: Self.width, height: Self.height),
                hasMapBackground: hasMapBackground,
                telemetry: telemetry,
                connected: connected,
                boundName: boundName,
                now: now,
                displaySpeed: displaySpeed,
                displayPowerKw: displayPowerKw,
                overlayState: overlayState
            )
            UIGraphicsPopContext()
            ctx.restoreGState()
        }
        if let image {
            cachedFusionImage = image
            lastFusionKey = key
            lastFusionRenderUptime = uptime
        }
        return image ?? cachedFusionImage
    }

    // MARK: - Overlay Pill Cache (<= 10 Hz rebuild)

    private func obtainPillImage(telemetry: ZeehoVehicleTelemetry, connected: Bool, boundName: String?,
                                 fresh: Bool, blinkOn: Bool, now: TimeInterval, uptime: TimeInterval) -> CGImage? {
        let motorFresh = telemetry.isMotorFresh(at: now)
        let batteryFresh = telemetry.isBatteryFresh(at: now)
        let dashFresh = telemetry.isDashFresh(at: now)
        let effectiveRange = telemetry.effectiveRange(at: now)

        let key = PillCacheKey(
            connected: connected,
            boundName: boundName,
            blinkOn: (dashFresh && (telemetry.leftTurn || telemetry.rightTurn)) ? blinkOn : false,
            fresh: fresh,
            speedRounded: (motorFresh || dashFresh) ? telemetry.speedKmh.map { Int($0.rounded()) } : nil,
            socRounded: batteryFresh ? telemetry.soc.map { Int($0.rounded()) } : nil,
            powerDeciKw: (motorFresh || batteryFresh) ? telemetry.powerW.map { Int(($0 / 100.0).rounded()) } : nil,
            voltageDeci: (batteryFresh || motorFresh) ? telemetry.voltageV.map { Int(($0 * 10.0).rounded()) } : nil,
            rangeRounded: effectiveRange.map { Int($0.km.rounded()) },
            rangeSourceRaw: effectiveRange?.source.rawValue,
            gear: motorFresh ? telemetry.driveGear : nil,
            modeRaw: telemetry.driveMode.rawValue,
            isCruise: motorFresh && telemetry.isCruise,
            isCharging: batteryFresh && telemetry.isCharging,
            sideStandDown: motorFresh && telemetry.sideStandDown,
            hasFault: telemetry.hasFault,
            leftTurn: dashFresh && telemetry.leftTurn,
            rightTurn: dashFresh && telemetry.rightTurn,
            highBeam: dashFresh && telemetry.highBeam,
            lowBeam: dashFresh && telemetry.lowBeam,
            positionLamp: dashFresh && telemetry.positionLamp
        )

        if let cachedPillImage, lastPillKey == key, uptime - lastPillRenderUptime < 0.10 {
            return cachedPillImage
        }

        let widthInt = Int(Self.pillWidth)
        let heightInt = Int(Self.pillHeight)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: widthInt, height: heightInt,
                                  bitsPerComponent: 8, bytesPerRow: widthInt * 4,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else {
            return cachedPillImage
        }

        let image: CGImage? = autoreleasepool {
            ctx.clear(CGRect(x: 0, y: 0, width: widthInt, height: heightInt))
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(heightInt))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            drawOverlayPill(
                rect: CGRect(x: 0, y: 0, width: Self.pillWidth, height: Self.pillHeight),
                telemetry: telemetry,
                connected: connected,
                boundName: boundName,
                now: now,
                blinkOn: blinkOn
            )
            UIGraphicsPopContext()
            ctx.restoreGState()
            return ctx.makeImage()
        }

        if let image {
            cachedPillImage = image
            lastPillKey = key
            lastPillRenderUptime = uptime
        }
        return image ?? cachedPillImage
    }

    private func drawOverlayPill(rect: CGRect, telemetry: ZeehoVehicleTelemetry, connected: Bool,
                                 boundName: String?, now: TimeInterval, blinkOn: Bool) {
        let path = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: rect.height * 0.5)
        Self.obsidian.withAlphaComponent(0.84).setFill()
        path.fill()

        let motorFresh = telemetry.isMotorFresh(at: now)
        let batteryFresh = telemetry.isBatteryFresh(at: now)
        let dashFresh = telemetry.isDashFresh(at: now)
        let rangeFresh = telemetry.isRangeFresh(at: now)
        let anyFresh = motorFresh || batteryFresh || dashFresh || rangeFresh
        let regen = telemetry.isRegen(at: now)

        let borderColor: UIColor
        if telemetry.hasFault {
            borderColor = Self.ember.withAlphaComponent(0.75)
        } else if motorFresh && telemetry.sideStandDown {
            borderColor = Self.amber.withAlphaComponent(0.70)
        } else if regen {
            borderColor = Self.kelp.withAlphaComponent(0.55)
        } else {
            borderColor = UIColor(white: 1, alpha: 0.18)
        }
        borderColor.setStroke()
        path.lineWidth = 1.0
        path.stroke()

        let cy = rect.midY

        // Turn signals
        let turnIdle = Self.amber.withAlphaComponent(0.18)
        let turnLit = Self.amber.withAlphaComponent(blinkOn ? 1.0 : 0.20)
        drawTurnArrow(cx: rect.minX + 20, cy: cy, r: 7, left: true,
                      color: (dashFresh && telemetry.leftTurn) ? turnLit : turnIdle)
        drawTurnArrow(cx: rect.maxX - 20, cy: cy, r: 7, left: false,
                      color: (dashFresh && telemetry.rightTurn) ? turnLit : turnIdle)

        if !anyFresh {
            let statusText: String
            let dotColor: UIColor
            if connected {
                statusText = "OBD 已连接 · 等待车辆总线帧…"
                dotColor = Self.kelp
            } else if let boundName {
                statusText = "OBD \(boundName) 连接中…"
                dotColor = Self.amber
            } else {
                statusText = "OBD 未绑定"
                dotColor = Self.ash
            }
            let dotRect = CGRect(x: rect.minX + 46, y: cy - 4, width: 8, height: 8)
            dotColor.setFill()
            UIBezierPath(ovalIn: dotRect).fill()
            drawText(statusText, x: rect.minX + 64, yCenter: cy,
                     font: Self.labelFont(14, weight: .semibold), color: Self.bone, anchor: .left)
            drawText("Ultra HUD", x: rect.maxX - 40, yCenter: cy,
                     font: Self.labelFont(12, weight: .medium), color: Self.ash, anchor: .right)
            return
        }

        // Gear badge
        let gear = motorFresh ? (telemetry.driveGear ?? "-") : "-"
        let gearBg: UIColor = gear == "P" ? Self.ash.withAlphaComponent(0.28)
            : (gear == "D" ? Self.iceCyan.withAlphaComponent(0.25) : UIColor(white: 1, alpha: 0.12))
        let gearTextColor: UIColor = gear == "P" ? Self.amber : (gear == "D" ? Self.iceCyan : Self.ash)
        let gearRect = CGRect(x: rect.minX + 38, y: cy - 13, width: 28, height: 26)
        gearBg.setFill()
        UIBezierPath(roundedRect: gearRect, cornerRadius: 8).fill()
        drawText(gear, x: gearRect.midX, yCenter: cy, font: Self.digitFont(16), color: gearTextColor, anchor: .center)

        // Speed
        let speedStr = (motorFresh || dashFresh) ? telemetry.speedKmh.map { String(format: "%.0f", max(0, $0)) } ?? "--" : "--"
        drawMetricPair(value: speedStr, unit: "km/h", x: rect.minX + 78, yCenter: cy,
                       valueFont: Self.digitFont(24), unitFont: Self.labelFont(11, weight: .semibold),
                       valueColor: Self.bone, unitColor: Self.ash, anchor: .left, spacing: 3)

        // Mode pill
        let modeTitle = motorFresh ? (telemetry.isCruise ? "巡航" : telemetry.driveMode.description) : "待机"
        let modeColor: UIColor
        if !motorFresh {
            modeColor = Self.ash
        } else if telemetry.isCruise {
            modeColor = Self.iceCyan
        } else {
            switch telemetry.driveMode {
            case .eco: modeColor = Self.kelp
            case .street: modeColor = Self.iceCyan
            case .sport: modeColor = Self.amber
            }
        }
        let modeRect = CGRect(x: rect.minX + 188, y: cy - 12, width: 54, height: 24)
        modeColor.withAlphaComponent(0.20).setFill()
        UIBezierPath(roundedRect: modeRect, cornerRadius: 12).fill()
        drawText(modeTitle, x: modeRect.midX, yCenter: cy,
                 font: Self.labelFont(12, weight: .bold), color: modeColor, anchor: .center)

        // Power
        let powerKw = (motorFresh || batteryFresh) ? telemetry.powerW.map { $0 / 1000.0 } : nil
        let powerStr = powerKw.map { String(format: $0 < 0 ? "%.1f" : "%.1f", $0) } ?? "--"
        let powerColor = regen ? Self.kelp : ((powerKw ?? 0) >= 6.0 ? Self.amber : Self.bone)
        drawMetricPair(value: powerStr, unit: regen ? "kW 回充" : "kW", x: rect.minX + 260, yCenter: cy,
                       valueFont: Self.digitFont(20), unitFont: Self.labelFont(11, weight: .semibold),
                       valueColor: powerColor, unitColor: regen ? Self.kelp : Self.ash, anchor: .left, spacing: 3)

        // Separator
        drawDivider(x: rect.minX + 388, cy: cy, height: 20)

        // SOC
        let socVal = batteryFresh ? telemetry.soc : nil
        let socStr = socVal.map { String(format: "%.0f", min(100, max(0, $0))) } ?? "--"
        let socColor: UIColor = {
            guard let socVal else { return Self.ash }
            if telemetry.isCharging || regen { return Self.kelp }
            if socVal <= 15 { return Self.ember }
            if socVal <= 30 { return Self.amber }
            return Self.kelp
        }()
        drawMetricPair(value: socStr, unit: "%", x: rect.minX + 404, yCenter: cy,
                       valueFont: Self.digitFont(21), unitFont: Self.digitFont(12),
                       valueColor: socColor, unitColor: socColor.withAlphaComponent(0.8), anchor: .left, spacing: 2)

        // Mini SOC bar
        let barRect = CGRect(x: rect.minX + 464, y: cy - 4, width: 52, height: 8)
        UIColor(white: 1, alpha: 0.14).setFill()
        UIBezierPath(roundedRect: barRect, cornerRadius: 4).fill()
        if let socVal {
            let frac = CGFloat(min(1.0, max(0.0, socVal / 100.0)))
            let fillW = max(4, barRect.width * frac)
            socColor.setFill()
            UIBezierPath(roundedRect: CGRect(x: barRect.minX, y: barRect.minY, width: fillW, height: barRect.height),
                         cornerRadius: 4).fill()
        }

        // Range
        let effRange = telemetry.effectiveRange(at: now)
        let rangeStr = effRange.map { String(format: "%.0f", max(0, $0.km)) } ?? "--"
        drawMetricPair(value: "续航 \(rangeStr)", unit: "km", x: rect.minX + 534, yCenter: cy,
                       valueFont: Self.labelFont(14, weight: .semibold), unitFont: Self.labelFont(11, weight: .medium),
                       valueColor: Self.bone, unitColor: Self.ash, anchor: .left, spacing: 3)

        drawDivider(x: rect.minX + 642, cy: cy, height: 20)

        // Voltage
        let voltVal = (batteryFresh || motorFresh) ? telemetry.voltageV : nil
        let voltStr = voltVal.map { String(format: "%.1f", $0) } ?? "--"
        drawMetricPair(value: voltStr, unit: "V", x: rect.minX + 658, yCenter: cy,
                       valueFont: Self.digitFont(18), unitFont: Self.labelFont(11, weight: .semibold),
                       valueColor: Self.iceCyan, unitColor: Self.ash, anchor: .left, spacing: 2)

        // Headlight indicator on right
        let headOn = dashFresh && (telemetry.highBeam || telemetry.lowBeam || telemetry.positionLamp)
        let headColor: UIColor = !dashFresh ? Self.ash
            : (telemetry.highBeam ? Self.iceCyan : (telemetry.lowBeam ? Self.bone : Self.ash))
        drawHeadlightIcon(cx: rect.maxX - 96, cy: cy, size: 15, on: headOn,
                          highBeam: telemetry.highBeam, color: headColor)
        drawText(dashFresh ? telemetry.headlightText : "--", x: rect.maxX - 78, yCenter: cy,
                 font: Self.labelFont(12, weight: .semibold), color: headColor, anchor: .left)
    }

    // MARK: - Full Screen Ultra Cluster (1024 x 600)

    private func drawFullCluster(rect: CGRect, telemetry: ZeehoVehicleTelemetry, connected: Bool,
                                 boundName: String?, now: TimeInterval,
                                 displaySpeed: Double, displayPowerKw: Double,
                                 overlayState: FusionOverlayState) {
        let W = rect.width, H = rect.height
        let motorFresh = telemetry.isMotorFresh(at: now)
        let batteryFresh = telemetry.isBatteryFresh(at: now)
        let dashFresh = telemetry.isDashFresh(at: now)
        let rangeFresh = telemetry.isRangeFresh(at: now)
        let regen = telemetry.isRegen(at: now)
        let speedReady = motorFresh || dashFresh
        let powerReady = motorFresh || batteryFresh
        let blinkOn = (Int(now * 1000.0) / 350) % 2 == 0

        let auraColor: UIColor
        if regen {
            auraColor = Self.kelp
        } else if displaySpeed >= 90 {
            auraColor = Self.ember
        } else if displaySpeed >= 18 || telemetry.isDischarge(at: now) {
            auraColor = Self.amber
        } else {
            auraColor = Self.iceCyan
        }

        // Backdrop
        Self.obsidian.setFill()
        UIRectFill(rect)
        if let ctx = UIGraphicsGetCurrentContext() {
            let center = CGPoint(x: W * 0.5, y: H * 0.48)
            let colors = [auraColor.withAlphaComponent(0.22).cgColor,
                          Self.obsidian.withAlphaComponent(0.0).cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
                ctx.drawRadialGradient(grad, startCenter: center, startRadius: 10,
                                       endCenter: center, endRadius: W * 0.45, options: [])
            }
        }

        let pad: CGFloat = 24
        let topH: CGFloat = 56
        let topRect = CGRect(x: pad, y: 16, width: W - pad * 2, height: topH)
        drawGlassCard(topRect, cornerRadius: 18, border: UIColor(white: 1, alpha: 0.14))

        // Top Bar Content
        let topCy = topRect.midY
        let turnIdle = Self.amber.withAlphaComponent(0.18)
        let turnLit = Self.amber.withAlphaComponent(blinkOn ? 1.0 : 0.22)
        drawTurnArrow(cx: topRect.minX + 26, cy: topCy, r: 9, left: true,
                      color: (dashFresh && telemetry.leftTurn) ? turnLit : turnIdle)
        drawTurnArrow(cx: topRect.maxX - 26, cy: topCy, r: 9, left: false,
                      color: (dashFresh && telemetry.rightTurn) ? turnLit : turnIdle)

        let headOn = dashFresh && (telemetry.highBeam || telemetry.lowBeam || telemetry.positionLamp)
        let headColor: UIColor = !dashFresh ? Self.ash
            : (telemetry.highBeam ? Self.iceCyan : (telemetry.lowBeam ? Self.bone : Self.ash))
        drawHeadlightIcon(cx: topRect.minX + 68, cy: topCy, size: 18, on: headOn,
                          highBeam: telemetry.highBeam, color: headColor)
        drawText(dashFresh ? telemetry.headlightText : "灯光 --", x: topRect.minX + 86, yCenter: topCy,
                 font: Self.labelFont(14, weight: .semibold), color: headColor, anchor: .left)

        // OBD pill left-center
        let obdText: String
        let obdDot: UIColor
        if connected && telemetry.isAnyFresh(at: now) {
            obdText = boundName ?? "OBD 在线"
            obdDot = Self.kelp
        } else if connected {
            obdText = "\(boundName ?? "OBD") 等待帧"
            obdDot = Self.iceCyan
        } else if let boundName {
            obdText = "\(boundName) 连接中"
            obdDot = Self.amber
        } else {
            obdText = "OBD 未绑定"
            obdDot = Self.ash
        }
        let dotRect = CGRect(x: topRect.minX + 178, y: topCy - 4, width: 8, height: 8)
        obdDot.setFill()
        UIBezierPath(ovalIn: dotRect).fill()
        drawText(obdText, x: topRect.minX + 194, yCenter: topCy,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .left)

        // Center Clock
        drawText(Self.formattedClock(), x: topRect.midX, yCenter: topCy,
                 font: Self.digitFont(22), color: Self.bone, anchor: .center)

        // Drive mode badge right-center
        let modeText = motorFresh ? (telemetry.isCruise ? "巡航模式" : "\(telemetry.driveMode.description)模式") : "CarPlay Ultra"
        let modeColor: UIColor = !motorFresh ? Self.iceCyan : (telemetry.isCruise ? Self.iceCyan : auraColor)
        let modePill = CGRect(x: topRect.maxX - 210, y: topCy - 14, width: 110, height: 28)
        modeColor.withAlphaComponent(0.18).setFill()
        UIBezierPath(roundedRect: modePill, cornerRadius: 14).fill()
        drawText(modeText, x: modePill.midX, yCenter: topCy,
                 font: Self.labelFont(13, weight: .bold), color: modeColor, anchor: .center)

        // Main 3-column stage
        let mainY: CGFloat = topRect.maxY + 18
        let mainH: CGFloat = 414
        let sideW: CGFloat = 248
        let sideGap: CGFloat = 16
        let halfCardH: CGFloat = (mainH - sideGap) * 0.5

        // Left Top: SOC & Range
        let socCard = CGRect(x: pad, y: mainY, width: sideW, height: halfCardH)
        let socVal = batteryFresh ? telemetry.soc : nil
        let socColor: UIColor = {
            guard let socVal else { return Self.ash }
            if telemetry.isCharging || regen { return Self.kelp }
            if socVal <= 15 { return Self.ember }
            if socVal <= 30 { return Self.amber }
            return Self.kelp
        }()
        drawGlassCard(socCard, cornerRadius: 20, border: socColor.withAlphaComponent(0.32))
        drawText("剩余电量 SOC", x: socCard.minX + 18, yCenter: socCard.minY + 26,
                 font: Self.labelFont(13, weight: .semibold), color: Self.ash, anchor: .left)
        if let specBadge = telemetry.batterySpecText ?? telemetry.sohPercent.map({ "SOH \($0)%" }) {
            drawText(specBadge, x: socCard.maxX - 18, yCenter: socCard.minY + 26,
                     font: Self.labelFont(12, weight: .semibold), color: Self.iceCyan, anchor: .right)
        }
        let socStr = socVal.map { String(format: "%.0f", min(100, max(0, $0))) } ?? "--"
        drawMetricPair(value: socStr, unit: "%", x: socCard.minX + 18, yCenter: socCard.minY + 84,
                       valueFont: Self.digitFont(54), unitFont: Self.digitFont(22),
                       valueColor: socColor, unitColor: socColor.withAlphaComponent(0.75), anchor: .left)
        let clusterRange = telemetry.effectiveRange(at: now)
        let rangeStr = clusterRange.map { String(format: "%@ %.1f km", $0.source.label, $0.km) } ?? "续航 --"
        drawText(rangeStr, x: socCard.minX + 18, yCenter: socCard.maxY - 52,
                 font: Self.labelFont(15, weight: .semibold), color: Self.bone, anchor: .left)
        drawSegmentedBar(rect: CGRect(x: socCard.minX + 18, y: socCard.maxY - 30, width: sideW - 36, height: 12),
                         fraction: CGFloat((socVal ?? 0) / 100.0), segments: 10, fillColor: socColor)

        // Left Bottom: Voltage / Current / Battery Temp & Available SOC
        let elecCard = CGRect(x: pad, y: mainY + halfCardH + sideGap, width: sideW, height: halfCardH)
        drawGlassCard(elecCard, cornerRadius: 20)
        drawText("电池电气", x: elecCard.minX + 18, yCenter: elecCard.minY + 26,
                 font: Self.labelFont(13, weight: .semibold), color: Self.ash, anchor: .left)
        if let avail = batteryFresh ? telemetry.availableSoc : nil {
            drawText(String(format: "可用 %.0f%%", avail), x: elecCard.maxX - 18, yCenter: elecCard.minY + 26,
                     font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .right)
        }
        let voltStr = (batteryFresh || motorFresh) ? telemetry.voltageV.map { String(format: "%.1f", $0) } ?? "--" : "--"
        let curStr = (batteryFresh || motorFresh) ? telemetry.currentA.map { String(format: "%.1f", $0) } ?? "--" : "--"
        let batTempStr = batteryFresh ? telemetry.batteryTempC.map { String(format: "%.0f ℃", $0) } ?? "--" : "--"
        drawMetricPair(value: voltStr, unit: "V", x: elecCard.minX + 18, yCenter: elecCard.minY + 76,
                       valueFont: Self.digitFont(34), unitFont: Self.labelFont(15, weight: .semibold),
                       valueColor: Self.iceCyan, unitColor: Self.ash, anchor: .left)
        drawMetricPair(value: curStr, unit: "A", x: elecCard.minX + 18, yCenter: elecCard.minY + 126,
                       valueFont: Self.digitFont(30), unitFont: Self.labelFont(14, weight: .semibold),
                       valueColor: regen ? Self.kelp : Self.bone, unitColor: Self.ash, anchor: .left)
        drawText("电温 \(batTempStr)", x: elecCard.minX + 18, yCenter: elecCard.maxY - 24,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .left)
        if let soh = batteryFresh ? telemetry.sohPercent : nil {
            drawText("SOH \(soh)%", x: elecCard.maxX - 18, yCenter: elecCard.maxY - 24,
                     font: Self.labelFont(12, weight: .semibold), color: Self.kelp, anchor: .right)
        }

        // Center Hero: 220-deg Speed Arc Gauge
        let gaugeCenter = CGPoint(x: W * 0.5, y: mainY + mainH * 0.54)
        let gaugeRadius: CGFloat = 178
        let gaugeRunState: String? = {
            if telemetry.hasFault { return "故障" }
            if motorFresh && telemetry.sideStandDown { return "边撑" }
            if batteryFresh && telemetry.isCharging { return "充电中" }
            return motorFresh ? telemetry.runStateText : nil
        }()
        drawSpeedGauge(center: gaugeCenter, radius: gaugeRadius, speed: displaySpeed,
                       speedReady: speedReady, accent: auraColor, gear: motorFresh ? (telemetry.driveGear ?? "-") : "-",
                       runState: gaugeRunState,
                       alertColor: telemetry.hasFault ? Self.ember : ((motorFresh && telemetry.sideStandDown) ? Self.amber : nil))

        // Right Top: Real-time Power & Throttle
        let rightX = W - pad - sideW
        let powCard = CGRect(x: rightX, y: mainY, width: sideW, height: halfCardH)
        drawGlassCard(powCard, cornerRadius: 20, border: regen ? Self.kelp.withAlphaComponent(0.4) : UIColor(white: 1, alpha: 0.14))
        drawText(regen ? "动能回收 POWER" : "实时功率 POWER", x: powCard.minX + 18, yCenter: powCard.minY + 26,
                 font: Self.labelFont(13, weight: .semibold), color: regen ? Self.kelp : Self.ash, anchor: .left)
        if motorFresh && telemetry.speedLimitUnlocked {
            drawText("已解限速", x: powCard.maxX - 18, yCenter: powCard.minY + 26,
                     font: Self.labelFont(12, weight: .semibold), color: Self.kelp, anchor: .right)
        }
        let powStr = powerReady ? String(format: "%.2f", displayPowerKw) : "--"
        let powColor = regen ? Self.kelp : (displayPowerKw >= 6.0 ? Self.amber : Self.bone)
        drawMetricPair(value: powStr, unit: "kW", x: powCard.minX + 18, yCenter: powCard.minY + 84,
                       valueFont: Self.digitFont(46), unitFont: Self.labelFont(18, weight: .semibold),
                       valueColor: powColor, unitColor: Self.ash, anchor: .left)
        let throttleStr = motorFresh ? telemetry.throttlePercent.map { "转把开度 \($0)%" } ?? "转把 --" : "转把 --"
        drawText(throttleStr, x: powCard.minX + 18, yCenter: powCard.maxY - 52,
                 font: Self.labelFont(14, weight: .semibold), color: Self.ash, anchor: .left)
        let powerFrac = powerReady ? CGFloat(min(1.0, abs(displayPowerKw) / 12.0)) : 0
        drawSegmentedBar(rect: CGRect(x: powCard.minX + 18, y: powCard.maxY - 30, width: sideW - 36, height: 12),
                         fraction: powerFrac, segments: 10, fillColor: regen ? Self.kelp : Self.iceCyan)

        // Right Bottom: Motor RPM / Torque / Controller Temp / SoE
        let motorCard = CGRect(x: rightX, y: mainY + halfCardH + sideGap, width: sideW, height: halfCardH)
        drawGlassCard(motorCard, cornerRadius: 20)
        drawText("驱动系统", x: motorCard.minX + 18, yCenter: motorCard.minY + 26,
                 font: Self.labelFont(13, weight: .semibold), color: Self.ash, anchor: .left)
        let torqueStr = motorFresh ? telemetry.torqueNm.map { String(format: "%.1f Nm", $0) } ?? "-- Nm" : "-- Nm"
        drawText("扭矩 \(torqueStr)", x: motorCard.maxX - 18, yCenter: motorCard.minY + 26,
                 font: Self.labelFont(12, weight: .semibold), color: Self.iceCyan, anchor: .right)
        let rpmStr = motorFresh ? telemetry.rpm.map { "\($0)" } ?? "--" : "--"
        drawMetricPair(value: rpmStr, unit: "RPM", x: motorCard.minX + 18, yCenter: motorCard.minY + 76,
                       valueFont: Self.digitFont(32), unitFont: Self.labelFont(14, weight: .semibold),
                       valueColor: Self.bone, unitColor: Self.ash, anchor: .left)
        let ctrlTempVal = motorFresh ? telemetry.controllerTempC : nil
        let ctrlTempStr = ctrlTempVal.map { String(format: "%.0f ℃", $0) } ?? "--"
        let tempLabel: String = {
            if let mt = motorFresh ? telemetry.motorTempC : nil {
                return String(format: "控温 %@ · 机温 %.0f℃", ctrlTempStr, mt)
            }
            return "控温 \(ctrlTempStr)"
        }()
        let ctrlTempColor: UIColor = (ctrlTempVal ?? 0) >= 85 ? Self.ember : ((ctrlTempVal ?? 0) >= 70 ? Self.amber : Self.bone)
        let soeStr = batteryFresh ? telemetry.soeWh.map { String(format: "%.0f Wh", $0) } ?? "--" : "--"
        drawText(tempLabel, x: motorCard.minX + 18, yCenter: motorCard.minY + 124,
                 font: Self.labelFont(14, weight: .medium), color: ctrlTempColor, anchor: .left)
        drawText("剩余能量  \(soeStr)", x: motorCard.minX + 18, yCenter: motorCard.maxY - 26,
                 font: Self.labelFont(14, weight: .medium), color: Self.ash, anchor: .left)

        // Bottom Dock
        let dockY = mainY + mainH + 14
        let dockRect = CGRect(x: pad, y: dockY, width: W - pad * 2, height: H - dockY - 14)
        drawGlassCard(dockRect, cornerRadius: 18)
        let dockCy = dockRect.midY
        let odoStr = dashFresh ? telemetry.totalDistanceKm.map { String(format: "%.1f km", $0) } ?? "--" : "--"
        let tripStr = dashFresh ? telemetry.tripKm.map { String(format: "%.1f km", $0) } ?? "--" : "--"
        drawText("总里程 \(odoStr)", x: dockRect.minX + 24, yCenter: dockCy,
                 font: Self.labelFont(15, weight: .semibold), color: Self.bone, anchor: .left)
        drawText("小计 \(tripStr)", x: dockRect.minX + 240, yCenter: dockCy,
                 font: Self.labelFont(15, weight: .semibold), color: Self.iceCyan, anchor: .left)
        drawAudioBadgePill(centerX: dockRect.midX + 34, cy: dockCy, overlayState: overlayState)
        let dockHint = overlayState.menuOpen ? "▲▼ 选择 · SET 确认 · BACK 关闭" : "SET 菜单 · BACK 返回"
        drawText(dockHint, x: dockRect.maxX - 24, yCenter: dockCy,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .right)
        drawFusionQuickOverlay(rect: rect, overlayState: overlayState)
    }

    private func drawFusionForeground(rect: CGRect, hasMapBackground: Bool,
                                      telemetry: ZeehoVehicleTelemetry, connected: Bool,
                                      boundName: String?, now: TimeInterval,
                                      displaySpeed: Double, displayPowerKw: Double,
                                      overlayState: FusionOverlayState) {
        let W = rect.width, H = rect.height
        let motorFresh = telemetry.isMotorFresh(at: now)
        let batteryFresh = telemetry.isBatteryFresh(at: now)
        let dashFresh = telemetry.isDashFresh(at: now)
        let rangeFresh = telemetry.isRangeFresh(at: now)
        let regen = telemetry.isRegen(at: now)
        let speedReady = motorFresh || dashFresh
        let powerReady = motorFresh || batteryFresh
        let blinkOn = (Int(now * 1000.0) / 350) % 2 == 0

        let auraColor: UIColor
        if regen {
            auraColor = Self.kelp
        } else if displaySpeed >= 90 {
            auraColor = Self.ember
        } else if displaySpeed >= 18 || telemetry.isDischarge(at: now) {
            auraColor = Self.amber
        } else {
            auraColor = Self.iceCyan
        }

        // Top Bar (y: 10..54)
        let topRect = CGRect(x: 16, y: 10, width: W - 32, height: 44)
        let topCy = topRect.midY
        drawGlassCard(topRect, cornerRadius: 16, fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.80),
                      border: UIColor(white: 1, alpha: 0.15))

        let turnIdle = Self.amber.withAlphaComponent(0.18)
        let turnLit = Self.amber.withAlphaComponent(blinkOn ? 1.0 : 0.22)
        drawTurnArrow(cx: topRect.minX + 24, cy: topCy, r: 8, left: true,
                      color: (dashFresh && telemetry.leftTurn) ? turnLit : turnIdle)
        drawTurnArrow(cx: topRect.maxX - 24, cy: topCy, r: 8, left: false,
                      color: (dashFresh && telemetry.rightTurn) ? turnLit : turnIdle)

        let headOn = dashFresh && (telemetry.highBeam || telemetry.lowBeam || telemetry.positionLamp)
        let headColor: UIColor = !dashFresh ? Self.ash
            : (telemetry.highBeam ? Self.iceCyan : (telemetry.lowBeam ? Self.bone : Self.ash))
        drawHeadlightIcon(cx: topRect.minX + 62, cy: topCy, size: 16, on: headOn,
                          highBeam: telemetry.highBeam, color: headColor)
        drawText(dashFresh ? telemetry.headlightText : "灯光 --", x: topRect.minX + 78, yCenter: topCy,
                 font: Self.labelFont(13, weight: .semibold), color: headColor, anchor: .left)

        // Top-bar compact vehicle status flags (max 2 badges left of center clock)
        var topBadges: [(String, UIColor)] = []
        if telemetry.hasFault {
            topBadges.append(("故障", Self.ember))
        }
        if motorFresh && telemetry.sideStandDown {
            topBadges.append(("边撑", Self.amber))
        }
        if motorFresh && telemetry.etcsActive {
            topBadges.append(("eTCS", Self.iceCyan))
        } else if telemetry.speedLimitUnlocked {
            topBadges.append(("已解限", Self.kelp))
        }
        var badgeX = topRect.minX + 136
        for (title, bColor) in topBadges.prefix(2) {
            let bFont = Self.labelFont(11, weight: .bold)
            let bW = max(40, (title as NSString).size(withAttributes: [.font: bFont]).width + 14)
            guard badgeX + bW < topRect.midX - 54 else { break }
            let bRect = CGRect(x: badgeX, y: topCy - 10, width: bW, height: 20)
            bColor.withAlphaComponent(0.22).setFill()
            let bPath = UIBezierPath(roundedRect: bRect, cornerRadius: 10)
            bPath.fill()
            bColor.withAlphaComponent(0.55).setStroke()
            bPath.lineWidth = 0.8
            bPath.stroke()
            drawText(title, x: bRect.midX, yCenter: topCy, font: bFont, color: bColor, anchor: .center)
            badgeX += bW + 6
        }

        drawText(Self.formattedClock(), x: topRect.midX, yCenter: topCy,
                 font: Self.digitFont(20), color: Self.bone, anchor: .center)

        let modeText = motorFresh ? (telemetry.isCruise ? "巡航模式" : "\(telemetry.driveMode.description)模式") : "融合仪表"
        let modeColor: UIColor = !motorFresh ? Self.iceCyan : (telemetry.isCruise ? Self.iceCyan : auraColor)
        let modePill = CGRect(x: topRect.maxX - 236, y: topCy - 12, width: 92, height: 24)
        modeColor.withAlphaComponent(0.20).setFill()
        UIBezierPath(roundedRect: modePill, cornerRadius: 12).fill()
        drawText(modeText, x: modePill.midX, yCenter: topCy,
                 font: Self.labelFont(12, weight: .bold), color: modeColor, anchor: .center)

        let obdDotColor: UIColor = (connected && telemetry.isAnyFresh(at: now)) ? Self.kelp
            : (connected ? Self.iceCyan : (boundName != nil ? Self.amber : Self.ash))
        obdDotColor.setFill()
        UIBezierPath(ovalIn: CGRect(x: topRect.maxX - 126, y: topCy - 4, width: 8, height: 8)).fill()
        drawText(connected ? "OBD" : (boundName != nil ? "OBD…" : "未绑"), x: topRect.maxX - 112, yCenter: topCy,
                 font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .left)

        // If altScreen 111 stream hasn't delivered first frame yet, show clean centered status in map window
        if !hasMapBackground && !overlayState.menuOpen {
            let hintRect = CGRect(x: W * 0.5 - 140, y: H * 0.5 - 24, width: 280, height: 48)
            drawGlassCard(hintRect, cornerRadius: 24, fill: UIColor(white: 1, alpha: 0.06), border: UIColor(white: 1, alpha: 0.14))
            drawText("正在等待苹果原生副屏地图流…", x: hintRect.midX, yCenter: hintRect.midY,
                     font: Self.labelFont(14, weight: .medium), color: Self.ash, anchor: .center)
        }

        // Left Wing Glass Card (x: 16..252, y: 66..526) — Circular Speed + Power Arc + Gear + Power/Temp/Torque
        let leftCard = CGRect(x: 16, y: 66, width: 236, height: 460)
        let leftBorder: UIColor = telemetry.hasFault
            ? Self.ember.withAlphaComponent(0.55)
            : (regen ? Self.kelp.withAlphaComponent(0.38) : UIColor(white: 1, alpha: 0.15))
        drawGlassCard(leftCard, cornerRadius: 22, fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.80),
                      border: leftBorder)

        let ringCenter = CGPoint(x: leftCard.midX, y: leftCard.minY + 126)
        let ringRadius: CGFloat = 88
        let startA = CGFloat.pi * 0.78
        let endA = CGFloat.pi * 2.22
        let sweepA = endA - startA

        let trackArc = UIBezierPath(arcCenter: ringCenter, radius: ringRadius, startAngle: startA, endAngle: endA, clockwise: true)
        trackArc.lineWidth = 12
        trackArc.lineCapStyle = .round
        UIColor(white: 1, alpha: 0.12).setStroke()
        trackArc.stroke()

        // Power-driven arc around speed numeral (matches DiPlay DashboardPowerRing)
        let powerFrac = powerReady ? CGFloat(min(1.0, max(0.0, abs(displayPowerKw) / 10.0))) : 0
        if powerFrac > 0.01 {
            let arcColor = regen ? Self.kelp : (displayPowerKw >= 6.0 ? Self.amber : Self.iceCyan)
            let activeArc = UIBezierPath(arcCenter: ringCenter, radius: ringRadius,
                                         startAngle: startA, endAngle: startA + sweepA * powerFrac, clockwise: true)
            activeArc.lineWidth = 12
            activeArc.lineCapStyle = .round
            arcColor.setStroke()
            activeArc.stroke()
        }

        let speedText = speedReady ? String(format: "%.0f", max(0, displaySpeed)) : "--"
        drawText(speedText, x: ringCenter.x, yCenter: ringCenter.y - 8,
                 font: Self.digitFont(70), color: speedReady ? Self.bone : Self.ash, anchor: .center)
        drawText("KM/H", x: ringCenter.x, yCenter: ringCenter.y + 32,
                 font: Self.labelFont(12, weight: .bold), color: Self.ash, anchor: .center)

        let gear = motorFresh ? (telemetry.driveGear ?? "-") : "-"
        let runState: String? = {
            if telemetry.hasFault { return "故障" }
            if motorFresh && telemetry.sideStandDown { return "边撑" }
            if gear == "R" { return "倒车" }
            if batteryFresh && telemetry.isCharging { return "充电" }
            return motorFresh ? telemetry.runStateText : nil
        }()
        let gearColor: UIColor = telemetry.hasFault ? Self.ember
            : ((motorFresh && telemetry.sideStandDown) || gear == "P" || gear == "R" ? Self.amber
               : (gear == "D" ? Self.kelp : Self.ash))
        let gearPill = CGRect(x: leftCard.midX - 54, y: leftCard.minY + 210, width: 108, height: 30)
        gearColor.withAlphaComponent(0.20).setFill()
        UIBezierPath(roundedRect: gearPill, cornerRadius: 15).fill()
        drawText(runState != nil ? "\(gear) · \(runState!)" : "\(gear) 档",
                 x: gearPill.midX, yCenter: gearPill.midY,
                 font: Self.labelFont(14, weight: .bold), color: gearColor, anchor: .center)

        // Left Card Power + Torque Row
        let powStr = powerReady ? String(format: "%.2f", displayPowerKw) : "--"
        drawText(regen ? "回充功率" : "输出功率", x: leftCard.minX + 18, yCenter: leftCard.minY + 268,
                 font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .left)
        drawText("估算扭矩", x: leftCard.maxX - 18, yCenter: leftCard.minY + 268,
                 font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .right)
        drawMetricPair(value: powStr, unit: "kW", x: leftCard.minX + 18, yCenter: leftCard.minY + 300,
                       valueFont: Self.digitFont(32), unitFont: Self.labelFont(13, weight: .semibold),
                       valueColor: regen ? Self.kelp : Self.bone, unitColor: Self.ash, anchor: .left)
        let torqueValStr = motorFresh ? telemetry.torqueNm.map { String(format: "%.1f", $0) } ?? "--" : "--"
        drawMetricPair(value: torqueValStr, unit: "Nm", x: leftCard.maxX - 18, yCenter: leftCard.minY + 302,
                       valueFont: Self.digitFont(22), unitFont: Self.labelFont(11, weight: .semibold),
                       valueColor: Self.iceCyan, unitColor: Self.ash, anchor: .right)

        // Left Card 3 Clean Telemetry Rows
        let throttleStr = motorFresh ? telemetry.throttlePercent.map { "\($0)%" } ?? "--" : "--"
        let ctrlTempVal = motorFresh ? telemetry.controllerTempC : nil
        let ctrlTempStr = ctrlTempVal.map { String(format: "%.0f℃", $0) } ?? "--"
        let ctrlTempColor: UIColor = (ctrlTempVal ?? 0) >= 85 ? Self.ember : ((ctrlTempVal ?? 0) >= 70 ? Self.amber : Self.bone)
        let rpmStr = motorFresh ? telemetry.rpm.map { "\($0)" } ?? "--" : "--"
        drawText("转把 \(throttleStr)", x: leftCard.minX + 18, yCenter: leftCard.maxY - 88,
                 font: Self.labelFont(13, weight: .medium), color: Self.bone, anchor: .left)
        drawText("控温 \(ctrlTempStr)", x: leftCard.maxX - 18, yCenter: leftCard.maxY - 88,
                 font: Self.labelFont(13, weight: .medium), color: ctrlTempColor, anchor: .right)
        drawText("转速 \(rpmStr) RPM", x: leftCard.minX + 18, yCenter: leftCard.maxY - 58,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .left)
        if let motorWinding = motorFresh ? telemetry.motorTempC : nil {
            drawText(String(format: "机温 %.0f℃", motorWinding), x: leftCard.maxX - 18, yCenter: leftCard.maxY - 58,
                     font: Self.labelFont(12, weight: .medium), color: Self.ash, anchor: .right)
        }
        if telemetry.hasFault {
            let faultLabel = "故障 F\(telemetry.sysFaultLevel) · \(telemetry.motorDtcHex ?? "")"
            drawText(faultLabel, x: leftCard.minX + 18, yCenter: leftCard.maxY - 28,
                     font: Self.labelFont(12, weight: .bold), color: Self.ember, anchor: .left)
        } else {
            drawText(telemetry.speedLimitUnlocked ? "已解限速" : "标准限速",
                     x: leftCard.minX + 18, yCenter: leftCard.maxY - 28,
                     font: Self.labelFont(12, weight: .semibold),
                     color: telemetry.speedLimitUnlocked ? Self.kelp : Self.ash, anchor: .left)
            let rightTag: String = {
                if motorFresh && telemetry.etcsActive { return "eTCS 介入" }
                if let a = motorFresh ? telemetry.assistGear : nil, a > 0 { return "助力 \(a) 档" }
                return motorFresh ? "驱动正常" : "等待驱动帧"
            }()
            drawText(rightTag, x: leftCard.maxX - 18, yCenter: leftCard.maxY - 28,
                     font: Self.labelFont(12, weight: .medium),
                     color: (motorFresh && telemetry.etcsActive) ? Self.iceCyan : Self.ash, anchor: .right)
        }

        // Right Wing Glass Card (x: W-252..W-16, y: 66..526) — SOC + Spec + Range + Voltage/Current/Temp
        let rightCard = CGRect(x: W - 16 - 236, y: 66, width: 236, height: 460)
        let socVal = batteryFresh ? telemetry.soc : nil
        let socColor: UIColor = {
            guard let socVal else { return Self.ash }
            if telemetry.isCharging || regen { return Self.kelp }
            if socVal <= 15 { return Self.ember }
            if socVal <= 30 { return Self.amber }
            return Self.kelp
        }()
        drawGlassCard(rightCard, cornerRadius: 22, fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.80),
                      border: socVal != nil ? socColor.withAlphaComponent(0.32) : UIColor(white: 1, alpha: 0.15))

        drawText("剩余电量", x: rightCard.minX + 18, yCenter: rightCard.minY + 26,
                 font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .left)
        if let spec = telemetry.batterySpecText ?? (batteryFresh ? telemetry.sohPercent.map { "SOH \($0)%" } : nil) {
            drawText(spec, x: rightCard.maxX - 18, yCenter: rightCard.minY + 26,
                     font: Self.labelFont(12, weight: .semibold), color: Self.iceCyan, anchor: .right)
        }
        let socStr = socVal.map { String(format: "%.0f", min(100, max(0, $0))) } ?? "--"
        drawMetricPair(value: socStr, unit: "%", x: rightCard.minX + 18, yCenter: rightCard.minY + 72,
                       valueFont: Self.digitFont(56), unitFont: Self.digitFont(22),
                       valueColor: socColor, unitColor: socColor.withAlphaComponent(0.75), anchor: .left)

        drawSegmentedBar(rect: CGRect(x: rightCard.minX + 18, y: rightCard.minY + 118, width: rightCard.width - 36, height: 10),
                         fraction: CGFloat((socVal ?? 0) / 100.0), segments: 10, fillColor: socColor)

        // Range priority: 0x41 表显 > GD32 EBA/EAC 查表 > SOC 估算
        let fusionRange = telemetry.effectiveRange(at: now)
        let rangeTitle = fusionRange?.source.label ?? "续航里程"
        let rangeValue = fusionRange.map {
            $0.source == .socFallback ? String(format: "%.0f km", $0.km) : String(format: "%.1f km", $0.km)
        } ?? "--"
        drawText(rangeTitle, x: rightCard.minX + 18, yCenter: rightCard.minY + 158,
                 font: Self.labelFont(12, weight: .semibold), color: Self.ash, anchor: .left)
        drawText(rangeValue, x: rightCard.minX + 18, yCenter: rightCard.minY + 190,
                 font: Self.digitFont(30), color: Self.bone, anchor: .left)

        let voltStr = (batteryFresh || motorFresh) ? telemetry.voltageV.map { String(format: "%.1f", $0) } ?? "--" : "--"
        let curStr = (batteryFresh || motorFresh) ? telemetry.currentA.map { String(format: "%.1f", $0) } ?? "--" : "--"
        drawMetricPair(value: voltStr, unit: "V", x: rightCard.minX + 18, yCenter: rightCard.minY + 256,
                       valueFont: Self.digitFont(32), unitFont: Self.labelFont(14, weight: .semibold),
                       valueColor: Self.iceCyan, unitColor: Self.ash, anchor: .left)
        drawMetricPair(value: curStr, unit: "A", x: rightCard.minX + 18, yCenter: rightCard.minY + 304,
                       valueFont: Self.digitFont(28), unitFont: Self.labelFont(14, weight: .semibold),
                       valueColor: regen ? Self.kelp : Self.bone, unitColor: Self.ash, anchor: .left)
        if batteryFresh && telemetry.isCharging {
            drawText("充电中", x: rightCard.maxX - 18, yCenter: rightCard.minY + 258,
                     font: Self.labelFont(12, weight: .bold), color: Self.kelp, anchor: .right)
        }

        let batTempStr = batteryFresh ? telemetry.batteryTempC.map { String(format: "%.0f℃", $0) } ?? "--" : "--"
        let availSocStr = batteryFresh ? telemetry.availableSoc.map { String(format: "%.0f%%", $0) } ?? "--" : "--"
        let soeStr = batteryFresh ? telemetry.soeWh.map { String(format: "%.0fWh", $0) } ?? "--" : "--"
        drawText("电温 \(batTempStr)", x: rightCard.minX + 18, yCenter: rightCard.maxY - 88,
                 font: Self.labelFont(13, weight: .medium), color: Self.bone, anchor: .left)
        drawText("可用 \(availSocStr)", x: rightCard.maxX - 18, yCenter: rightCard.maxY - 88,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .right)
        drawText("剩余能量 \(soeStr)", x: rightCard.minX + 18, yCenter: rightCard.maxY - 58,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .left)
        if let soh = batteryFresh ? telemetry.sohPercent : nil {
            drawText("健康度 \(soh)%", x: rightCard.maxX - 18, yCenter: rightCard.maxY - 58,
                     font: Self.labelFont(12, weight: .semibold), color: Self.kelp, anchor: .right)
        }
        let bmsFoot = batteryFresh
            ? (telemetry.batterySpecText.map { "\($0) · BMS 在线" } ?? "485 BMS 在线")
            : "等待 BMS 帧"
        drawText(bmsFoot, x: rightCard.minX + 18, yCenter: rightCard.maxY - 28,
                 font: Self.labelFont(12, weight: .medium), color: batteryFresh ? Self.kelp : Self.ash, anchor: .left)

        // Bottom Slim Dock (y: 540..586)
        let dockRect = CGRect(x: 16, y: 540, width: W - 32, height: 46)
        drawGlassCard(dockRect, cornerRadius: 16, fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.80),
                      border: UIColor(white: 1, alpha: 0.14))
        let dockCy = dockRect.midY
        let odoStr = dashFresh ? telemetry.totalDistanceKm.map { String(format: "%.1f km", $0) } ?? "--" : "--"
        let tripStr = dashFresh ? telemetry.tripKm.map { String(format: "%.1f km", $0) } ?? "--" : "--"
        drawText("总里程 \(odoStr)", x: dockRect.minX + 22, yCenter: dockCy,
                 font: Self.labelFont(14, weight: .semibold), color: Self.bone, anchor: .left)
        drawText("小计 \(tripStr)", x: dockRect.minX + 206, yCenter: dockCy,
                 font: Self.labelFont(14, weight: .semibold), color: Self.iceCyan, anchor: .left)
        drawAudioBadgePill(centerX: 540, cy: dockCy, overlayState: overlayState)
        let fusionHint = overlayState.menuOpen ? "▲▼ 选择 · SET 确认 · BACK 关闭" : "SET 菜单 · ▲▼ 切歌 · BACK 返回"
        drawText(fusionHint, x: dockRect.maxX - 22, yCenter: dockCy,
                 font: Self.labelFont(13, weight: .medium), color: Self.ash, anchor: .right)
        drawFusionQuickOverlay(rect: rect, overlayState: overlayState)
    }

    private func drawAudioBadgePill(centerX: CGFloat, cy: CGFloat, overlayState: FusionOverlayState) {
        let dotColor = overlayState.audioIsTopPriority ? Self.kelp : Self.amber
        let label = overlayState.audioSummary
        let font = Self.labelFont(12, weight: .semibold)
        let textW = (label as NSString).size(withAttributes: [.font: font]).width
        let maxPillW: CGFloat = 240
        let pillW = min(maxPillW, max(120, textW + 34))
        let pillRect = CGRect(x: centerX - pillW * 0.5, y: cy - 13, width: pillW, height: 26)
        UIColor(white: 1, alpha: 0.08).setFill()
        let bg = UIBezierPath(roundedRect: pillRect, cornerRadius: 13)
        bg.fill()
        dotColor.withAlphaComponent(0.45).setStroke()
        bg.lineWidth = 1.0
        bg.stroke()

        dotColor.setFill()
        UIBezierPath(ovalIn: CGRect(x: pillRect.minX + 10, y: cy - 3.5, width: 7, height: 7)).fill()

        let textRect = CGRect(x: pillRect.minX + 23, y: cy - 8.5, width: pillRect.width - 33, height: 17)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (label as NSString).draw(
            in: textRect,
            withAttributes: [.font: font, .foregroundColor: Self.bone, .paragraphStyle: style]
        )
    }

    private func drawFusionQuickOverlay(rect: CGRect, overlayState: FusionOverlayState) {
        if overlayState.menuOpen && !overlayState.menuItems.isEmpty {
            let cardRect = CGRect(x: 272, y: 74, width: 480, height: 444)
            drawGlassCard(
                cardRect,
                cornerRadius: 22,
                fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.94),
                border: Self.iceCyan.withAlphaComponent(0.36)
            )
            let headerCy = cardRect.minY + 24
            drawText("快捷控制 · 音频与仪表", x: cardRect.minX + 20, yCenter: headerCy,
                     font: Self.labelFont(15, weight: .bold), color: Self.bone, anchor: .left)
            let dotColor = overlayState.audioIsTopPriority ? Self.kelp : Self.amber
            dotColor.setFill()
            UIBezierPath(ovalIn: CGRect(x: cardRect.maxX - 188, y: headerCy - 3.5, width: 7, height: 7)).fill()
            let audioFont = Self.labelFont(12, weight: .semibold)
            let audioStyle = NSMutableParagraphStyle()
            audioStyle.lineBreakMode = .byTruncatingTail
            (overlayState.audioSummary as NSString).draw(
                in: CGRect(x: cardRect.maxX - 176, y: headerCy - 8.5, width: 156, height: 17),
                withAttributes: [.font: audioFont, .foregroundColor: Self.iceCyan, .paragraphStyle: audioStyle]
            )

            UIColor(white: 1, alpha: 0.12).setFill()
            UIRectFill(CGRect(x: cardRect.minX + 16, y: cardRect.minY + 46, width: cardRect.width - 32, height: 1))

            let rowX = cardRect.minX + 14
            let rowW = cardRect.width - 28
            let rowH: CGFloat = 58
            let rowGap: CGFloat = 6
            let startY = cardRect.minY + 56

            for (idx, item) in overlayState.menuItems.prefix(6).enumerated() {
                let rowRect = CGRect(x: rowX, y: startY + CGFloat(idx) * (rowH + rowGap), width: rowW, height: rowH)
                let selected = (idx == overlayState.selectedIndex)
                let rowPath = UIBezierPath(roundedRect: rowRect, cornerRadius: 14)
                if selected {
                    Self.iceCyan.withAlphaComponent(0.20).setFill()
                    rowPath.fill()
                    Self.iceCyan.withAlphaComponent(0.85).setStroke()
                    rowPath.lineWidth = 1.5
                    rowPath.stroke()

                    Self.iceCyan.setFill()
                    UIBezierPath(roundedRect: CGRect(x: rowRect.minX + 6, y: rowRect.minY + 12, width: 4, height: rowH - 24),
                                 cornerRadius: 2).fill()
                } else {
                    UIColor(white: 1, alpha: 0.04).setFill()
                    rowPath.fill()
                }

                let textLeft = rowRect.minX + 20
                let titleColor = selected ? Self.bone : UIColor(white: 0.92, alpha: 0.88)
                drawText(item.title, x: textLeft, yCenter: rowRect.minY + 20,
                         font: Self.labelFont(15, weight: .bold), color: titleColor, anchor: .left)

                let detailFont = Self.labelFont(11.5, weight: .medium)
                let detailStyle = NSMutableParagraphStyle()
                detailStyle.lineBreakMode = .byTruncatingTail
                (item.detail as NSString).draw(
                    in: CGRect(x: textLeft, y: rowRect.minY + 34, width: rowW - 104, height: 16),
                    withAttributes: [.font: detailFont, .foregroundColor: Self.ash, .paragraphStyle: detailStyle]
                )

                if let badge = item.badge, !badge.isEmpty {
                    let bFont = Self.labelFont(11, weight: .bold)
                    let bSize = (badge as NSString).size(withAttributes: [.font: bFont])
                    let bW = max(44, bSize.width + 16)
                    let bRect = CGRect(x: rowRect.maxX - bW - 12, y: rowRect.midY - 11, width: bW, height: 22)
                    (selected ? Self.iceCyan : UIColor(white: 1, alpha: 0.14)).withAlphaComponent(selected ? 0.28 : 0.14).setFill()
                    UIBezierPath(roundedRect: bRect, cornerRadius: 11).fill()
                    drawText(badge, x: bRect.midX, yCenter: bRect.midY, font: bFont,
                             color: selected ? Self.iceCyan : Self.ash, anchor: .center)
                }
            }
            return
        }

        if let toast = overlayState.toastText, !toast.isEmpty {
            let toastRect = CGRect(x: 312, y: 68, width: 400, height: 38)
            drawGlassCard(
                toastRect,
                cornerRadius: 19,
                fill: UIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 0.90),
                border: Self.iceCyan.withAlphaComponent(0.45)
            )
            drawText(toast, x: toastRect.midX, yCenter: toastRect.midY,
                     font: Self.labelFont(14, weight: .bold), color: Self.bone, anchor: .center)
        }
    }

    private func drawSpeedGauge(center: CGPoint, radius: CGFloat, speed: Double,
                                speedReady: Bool, accent: UIColor, gear: String, runState: String?,
                                alertColor: UIColor? = nil) {
        let startAngle = CGFloat.pi * 0.78
        let endAngle = CGFloat.pi * 2.22
        let sweep = endAngle - startAngle

        // Outer track ring
        let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        track.lineWidth = 18
        track.lineCapStyle = .round
        UIColor(white: 1, alpha: 0.10).setStroke()
        track.stroke()

        // Tick marks
        for i in 0...12 {
            let frac = CGFloat(i) / 12.0
            let angle = startAngle + sweep * frac
            let rOuter = radius - 16
            let rInner = radius - (i % 2 == 0 ? 28 : 22)
            let p1 = CGPoint(x: center.x + cos(angle) * rInner, y: center.y + sin(angle) * rInner)
            let p2 = CGPoint(x: center.x + cos(angle) * rOuter, y: center.y + sin(angle) * rOuter)
            let tick = UIBezierPath()
            tick.move(to: p1); tick.addLine(to: p2)
            tick.lineWidth = i % 2 == 0 ? 2.5 : 1.2
            UIColor(white: 1, alpha: i % 2 == 0 ? 0.35 : 0.18).setStroke()
            tick.stroke()
        }

        // Active arc
        let speedFrac = CGFloat(min(1.0, max(0.0, speed / 120.0)))
        if speedReady, speedFrac > 0.005 {
            let activeEnd = startAngle + sweep * speedFrac
            let glow = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: activeEnd, clockwise: true)
            glow.lineWidth = 24
            glow.lineCapStyle = .round
            accent.withAlphaComponent(0.24).setStroke()
            glow.stroke()

            let progress = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: activeEnd, clockwise: true)
            progress.lineWidth = 14
            progress.lineCapStyle = .round
            accent.setStroke()
            progress.stroke()
        }

        // Speed numeral
        let speedText = speedReady ? String(format: "%.0f", max(0, speed)) : "--"
        drawText(speedText, x: center.x, yCenter: center.y - 16,
                 font: Self.digitFont(112), color: speedReady ? Self.bone : Self.ash, anchor: .center)
        drawText("KM/H", x: center.x, yCenter: center.y + 46,
                 font: Self.labelFont(16, weight: .bold), color: Self.ash, anchor: .center)

        // Gear badge inside bottom opening
        let gearColor: UIColor = alertColor ?? (gear == "P" || gear == "R" ? Self.amber : (gear == "D" ? Self.kelp : Self.ash))
        let gearPill = CGRect(x: center.x - 52, y: center.y + 82, width: 104, height: 38)
        gearColor.withAlphaComponent(0.20).setFill()
        let gearPath = UIBezierPath(roundedRect: gearPill, cornerRadius: 19)
        gearPath.fill()
        gearColor.withAlphaComponent(0.55).setStroke()
        gearPath.lineWidth = 1.2
        gearPath.stroke()

        let gearLabel = runState != nil ? "\(gear) · \(runState!)" : "\(gear) 档"
        drawText(gearLabel, x: gearPill.midX, yCenter: gearPill.midY,
                 font: Self.labelFont(16, weight: .bold), color: gearColor, anchor: .center)
    }

    // MARK: - Primitive Drawing Helpers

    private func drawGlassCard(_ rect: CGRect, cornerRadius: CGFloat, fill: UIColor = cardFill, border: UIColor = UIColor(white: 1, alpha: 0.12)) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
        fill.setFill()
        path.fill()
        let borderPath = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: max(0, cornerRadius - 0.5))
        borderPath.lineWidth = 1.0
        border.setStroke()
        borderPath.stroke()
    }

    private func drawSegmentedBar(rect: CGRect, fraction: CGFloat, segments: Int, fillColor: UIColor) {
        let clamped = min(1, max(0, fraction))
        let gap: CGFloat = 4
        let segW = (rect.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
        let activeCount = Int((clamped * CGFloat(segments)).rounded(.up))
        for i in 0..<segments {
            let segRect = CGRect(x: rect.minX + CGFloat(i) * (segW + gap), y: rect.minY, width: segW, height: rect.height)
            let isActive = clamped > 0.01 && i < activeCount
            let color = isActive ? fillColor : UIColor(white: 1, alpha: 0.12)
            color.setFill()
            UIBezierPath(roundedRect: segRect, cornerRadius: 3).fill()
        }
    }

    private func drawDivider(x: CGFloat, cy: CGFloat, height: CGFloat) {
        UIColor(white: 1, alpha: 0.16).setFill()
        UIRectFill(CGRect(x: x, y: cy - height * 0.5, width: 1, height: height))
    }

    private func drawTurnArrow(cx: CGFloat, cy: CGFloat, r: CGFloat, left: Bool, color: UIColor) {
        let path = UIBezierPath()
        if left {
            path.move(to: CGPoint(x: cx - r, y: cy))
            path.addLine(to: CGPoint(x: cx + r * 0.65, y: cy - r * 0.85))
            path.addLine(to: CGPoint(x: cx + r * 0.65, y: cy + r * 0.85))
        } else {
            path.move(to: CGPoint(x: cx + r, y: cy))
            path.addLine(to: CGPoint(x: cx - r * 0.65, y: cy - r * 0.85))
            path.addLine(to: CGPoint(x: cx - r * 0.65, y: cy + r * 0.85))
        }
        path.close()
        color.setFill()
        path.fill()
    }

    private func drawHeadlightIcon(cx: CGFloat, cy: CGFloat, size: CGFloat, on: Bool, highBeam: Bool, color: UIColor) {
        let cup = CGRect(x: cx - size * 0.38, y: cy - size * 0.28, width: size * 0.42, height: size * 0.56)
        let cupPath = UIBezierPath(ovalIn: cup)
        color.withAlphaComponent(on ? 0.95 : 0.40).setStroke()
        cupPath.lineWidth = max(1.1, size * 0.09)
        cupPath.stroke()
        if on {
            color.withAlphaComponent(0.24).setFill()
            cupPath.fill()
        }
        let beamCount = highBeam ? 3 : 2
        color.withAlphaComponent(on ? 0.90 : 0.30).setStroke()
        for i in 0..<beamCount {
            let t = CGFloat(i) / CGFloat(max(beamCount - 1, 1))
            let y = cy - size * 0.22 + t * size * 0.44
            let line = UIBezierPath()
            line.move(to: CGPoint(x: cx + size * 0.08, y: y))
            line.addLine(to: CGPoint(x: cx + size * 0.48, y: y + (t - 0.5) * size * 0.12))
            line.lineWidth = max(1.1, size * 0.08)
            line.lineCapStyle = .round
            line.stroke()
        }
    }

    private enum Anchor { case left, center, right }

    private func drawText(_ text: String, x: CGFloat, yCenter: CGFloat, font: UIFont, color: UIColor, anchor: Anchor) {
        guard !text.isEmpty, x.isFinite, yCenter.isFinite else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        let dx: CGFloat = anchor == .center ? -sz.width / 2 : (anchor == .right ? -sz.width : 0)
        (text as NSString).draw(at: CGPoint(x: x + dx, y: yCenter - sz.height / 2), withAttributes: attrs)
    }

    private func drawMetricPair(value: String, unit: String, x: CGFloat, yCenter: CGFloat,
                                valueFont: UIFont, unitFont: UIFont, valueColor: UIColor, unitColor: UIColor,
                                anchor: Anchor, spacing: CGFloat = 4) {
        guard !value.isEmpty else { return }
        if unit.isEmpty {
            drawText(value, x: x, yCenter: yCenter, font: valueFont, color: valueColor, anchor: anchor)
            return
        }
        let vSz = (value as NSString).size(withAttributes: [.font: valueFont])
        let uSz = (unit as NSString).size(withAttributes: [.font: unitFont])
        let totalW = vSz.width + spacing + uSz.width
        let startX: CGFloat
        switch anchor {
        case .left: startX = x
        case .center: startX = x - totalW * 0.5
        case .right: startX = x - totalW
        }
        drawText(value, x: startX, yCenter: yCenter, font: valueFont, color: valueColor, anchor: .left)
        let unitY = yCenter + (vSz.height - uSz.height) * 0.24
        drawText(unit, x: startX + vSz.width + spacing, yCenter: unitY, font: unitFont, color: unitColor, anchor: .left)
    }

    // MARK: - Helpers

    private static func hex(_ value: String, alpha: CGFloat = 1) -> UIColor {
        let cleaned = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let rgb = Int(cleaned, radix: 16) else { return UIColor(white: 0, alpha: alpha) }
        return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                       green: CGFloat((rgb >> 8) & 0xFF) / 255,
                       blue: CGFloat(rgb & 0xFF) / 255,
                       alpha: alpha)
    }

    private static func digitFont(_ size: CGFloat) -> UIFont {
        let quantized = (max(size, 1) * 2).rounded() / 2
        let key = "dig|\(quantized)"
        fontLock.lock()
        if let cached = fontCache[key] { fontLock.unlock(); return cached }
        fontLock.unlock()

        let base = UIFont(name: "DINAlternate-Bold", size: quantized)
            ?? UIFont.monospacedDigitSystemFont(ofSize: quantized, weight: .bold)
        let desc = base.fontDescriptor.addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: 6,
                UIFontDescriptor.FeatureKey.selector: 0
            ]]
        ])
        let created = UIFont(descriptor: desc, size: quantized)
        fontLock.lock()
        fontCache[key] = created
        fontLock.unlock()
        return created
    }

    private static func labelFont(_ size: CGFloat, weight: UIFont.Weight = .semibold) -> UIFont {
        let quantized = (max(size, 1) * 2).rounded() / 2
        let key = "lbl|\(quantized)|\(weight.rawValue)"
        fontLock.lock()
        if let cached = fontCache[key] { fontLock.unlock(); return cached }
        fontLock.unlock()

        let created = UIFont.systemFont(ofSize: quantized, weight: weight)
        fontLock.lock()
        fontCache[key] = created
        fontLock.unlock()
        return created
    }

    private static func formattedClock() -> String {
        clockLock.lock()
        defer { clockLock.unlock() }
        return clockFormatter.string(from: Date())
    }
}
