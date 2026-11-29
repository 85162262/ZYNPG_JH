import Foundation

/// Buttons ZYNPG_JH can send on the iPhone's behalf.
enum CarPlayControl: String, CaseIterable {
    case home, back, select, knobPrevious, knobNext
    case previous, playPause, next
    case siri, hookSwitch
    case toggleUltraCluster

    var title: String {
        switch self {
        case .home: "主页"
        case .back: "返回"
        case .select: "选择"
        case .knobPrevious: "上一项"
        case .knobNext: "下一项"
        case .previous: "上一曲"
        case .playPause: "播放/暂停"
        case .next: "下一曲"
        case .siri: "Siri"
        case .hookSwitch: "接听/挂断"
        case .toggleUltraCluster: "切换 Ultra 仪表"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .back: "chevron.backward"
        case .select: "smallcircle.filled.circle"
        case .knobPrevious: "chevron.up"
        case .knobNext: "chevron.down"
        case .previous: "backward.fill"
        case .playPause: "playpause.fill"
        case .next: "forward.fill"
        case .siri: "mic.fill"
        case .hookSwitch: "phone.fill"
        case .toggleUltraCluster: "gauge.with.dots.needle.67percent"
        }
    }
}
