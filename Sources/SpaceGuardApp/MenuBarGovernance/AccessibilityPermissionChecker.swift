import AppKit
import ApplicationServices
import Foundation
import Observation

/// 辅助功能权限探针协议（生产查询 TCC，单测注入静态状态，绝不在测试时弹出系统提示）。
protocol AccessibilityProbe: Sendable {
    func isTrusted() -> Bool
    func requestPrompt() -> Bool
}

/// 真实系统辅助功能权限探针。
struct LiveAccessibilityProbe: AccessibilityProbe {
    func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func requestPrompt() -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}

/// 静态探针替身（供单元测试使用）。
struct StaticAccessibilityProbe: AccessibilityProbe {
    let granted: Bool

    func isTrusted() -> Bool { granted }
    func requestPrompt() -> Bool { granted }
}

/// 辅助功能权限状态控制器：仅用于方案 B 的一键自动移动与归位（不授权时方案 A 依然完整可用）。
@MainActor
@Observable
final class AccessibilityPermissionChecker {
    static let systemSettingsAccessibilityURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )

    private(set) var isGranted: Bool
    private let probe: any AccessibilityProbe
    private let openURLHandler: @MainActor (URL) -> Void

    init(
        probe: any AccessibilityProbe = LiveAccessibilityProbe(),
        openURLHandler: (@MainActor (URL) -> Void)? = nil
    ) {
        self.probe = probe
        self.openURLHandler = openURLHandler ?? { url in
            NSWorkspace.shared.open(url)
        }
        self.isGranted = probe.isTrusted()
    }

    /// 静默刷新辅助功能授权状态（绝不主动弹出系统授权对话框）。
    func refresh() {
        isGranted = probe.isTrusted()
    }

    /// 返回线程安全的实时权限检查闭包（供拖拽驱动在实际按下左键前再次核验授权）。
    func makeThreadSafeTrustCheck() -> @Sendable () -> Bool {
        let currentProbe = probe
        return { currentProbe.isTrusted() }
    }

    /// 仅在用户显式点击「请求辅助功能权限」时调用，触发系统授权引导并更新状态。
    func requestAccessPrompt() {
        isGranted = probe.requestPrompt()
    }

    /// 打开系统设置 → 隐私与安全性 → 辅助功能面板。
    func openSystemSettings() {
        guard let url = Self.systemSettingsAccessibilityURL else { return }
        openURLHandler(url)
    }
}
