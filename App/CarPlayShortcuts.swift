import AppIntents
import Foundation

@available(iOS 16.0, *)
struct StartCarPlayIntent: AppIntent {
    static var title: LocalizedStringResource = "启动极核 CarPlay"
    static var description = IntentDescription("自动连接已绑定的极核热点并启动 CarPlay 仪表投屏。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppAutoStartCoordinator.shared.requestStart(reason: "快捷指令自动化", bypassCooldown: true)
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static var title: LocalizedStringResource = "停止极核 CarPlay"
    static var description = IntentDescription("停止当前 CarPlay 投屏（如已开启选项将同步结束导航）。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        AppAutoStartCoordinator.shared.requestStop(reason: "快捷指令自动化")
        return .result()
    }
}

@available(iOS 16.0, *)
struct ZYNPGShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCarPlayIntent(),
            phrases: [
                "用 \(.applicationName) 启动 CarPlay",
                "打开 \(.applicationName) 投屏"
            ]
        )
        AppShortcut(
            intent: StopCarPlayIntent(),
            phrases: [
                "用 \(.applicationName) 停止 CarPlay",
                "关闭 \(.applicationName) 投屏"
            ]
        )
    }
}
