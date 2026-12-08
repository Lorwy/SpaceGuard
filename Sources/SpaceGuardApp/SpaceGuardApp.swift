import SwiftUI
import SpaceGuardCore

/// SpaceGuard macOS 原生应用入口（主窗口 + 顶部菜单栏快捷面板）。
@main
struct SpaceGuardApp: App {
    var body: some Scene {
        WindowGroup("SpaceGuard") {
            VStack(spacing: 12) {
                Text("SpaceGuard")
                    .font(.title2.bold())
                Text("Core v\(SpaceGuardCoreModule.version)")
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 640, minHeight: 420)
        }
    }
}
