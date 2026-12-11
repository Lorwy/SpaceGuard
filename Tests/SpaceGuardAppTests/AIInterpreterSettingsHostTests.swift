import AppKit
import Foundation
import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页端内 AI 解释器离线模拟宿主页与合成安全上下文单元测试。
final class AIInterpreterSettingsHostTests: XCTestCase {
    @MainActor
    func testOfflineHostViewModelDefaultsToOffUsesSyntheticHomeAndNeverEnablesTransport() async {
        let vm = AIInterpreterSettingsHostView.makeOfflineViewModel(locale: .zhHans)
        XCTAssertEqual(vm.mode, .off)
        XCTAssertFalse(vm.isAuthorizedTransportEnabled)
        XCTAssertFalse(vm.hasPendingOneShotConsent)

        for target in AISyntheticPreviewTarget.allCases {
            let context = target.safetyContext
            XCTAssertTrue(context.rawPath.hasPrefix(AISyntheticPreviewTarget.syntheticHomeDirectory))
            await vm.prepareEnvelopePreview(for: context)

            guard let preview = vm.preparedPreview else {
                return XCTFail("离线宿主应能为合成目标 \(target.rawValue) 构建脱敏预览信封")
            }
            XCTAssertFalse(preview.envelope.fileContentsRead)
            XCTAssertFalse(preview.jsonPreview.contains("/Users/"))
            XCTAssertFalse(preview.jsonPreview.contains("id_ed25519"))
            XCTAssertEqual(preview.envelope.locale, .zhHans)
        }
    }

    @MainActor
    func testLocalizationChangeSyncsAILocaleAndUpdatesEnvelopePreview() async {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        XCTAssertEqual(AIInterpreterSettingsHostView.resolvedAILocale(for: localization), .zhHans)

        let vm = AIInterpreterSettingsHostView.makeOfflineViewModel(
            locale: AIInterpreterSettingsHostView.resolvedAILocale(for: localization)
        )
        await vm.prepareEnvelopePreview(for: AISyntheticPreviewTarget.appCache.safetyContext)
        XCTAssertEqual(vm.preparedPreview?.envelope.locale, .zhHans)

        localization.setPreference(.en)
        let newLocale = AIInterpreterSettingsHostView.resolvedAILocale(for: localization)
        XCTAssertEqual(newLocale, .en)
        vm.locale = newLocale
        await vm.prepareEnvelopePreview(for: AISyntheticPreviewTarget.appCache.safetyContext)
        XCTAssertEqual(vm.preparedPreview?.envelope.locale, .en)
    }

    @MainActor
    func testSyntheticTargetsEnforceClientRiskElevationAndReadOnlyRuleDraftInOfflineSimulation() async {
        // 直接使用 SettingsView 默认构造路径对应的 makeOfflineViewModel()（不另行注入测试 stub）
        let vm = AIInterpreterSettingsHostView.makeOfflineViewModel(locale: .zhHans)
        XCTAssertEqual(vm.mode, .off)

        // 1. 默认关闭状态下不可运行解释
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.dirtyGitWorktree.safetyContext)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.evaluation)

        // 2. 用户显式启用 .local 并填写样例配置后：连通性检查与离线样例模拟均通过默认构造路径跑通
        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "offline-sample-v1"

        await vm.testConnectivityOfflineSimulation()
        guard case .connected = vm.connectivityDiagnostic else {
            return XCTFail("显式启用后默认构造路径的离线连通性检查应通过，实际为：\(String(describing: vm.connectivityDiagnostic))")
        }

        // 3. 脏 Git Worktree 在离线样例刻意返回 R0 时仍被客户端强升至 >= R3，且带明确离线样例标注
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.dirtyGitWorktree.safetyContext)
        XCTAssertNil(vm.errorMessage)
        guard let worktreeEval = vm.evaluation else {
            return XCTFail("离线模拟应对脏 Git Worktree 产出评估结果")
        }
        XCTAssertGreaterThanOrEqual(worktreeEval.effectiveRisk, .r3)
        XCTAssertTrue(worktreeEval.response.purpose.contains("[离线样例·非真实模型]"))

        // 4. 受保护 SSH 密钥应被 Denylist 强升至 R4，且安全护栏拒绝为其沉淀规则草稿
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.protectedSSHKey.safetyContext)
        XCTAssertNil(vm.errorMessage)
        guard let sshEval = vm.evaluation else {
            return XCTFail("离线模拟应对受保护 SSH 密钥产出评估结果")
        }
        XCTAssertEqual(sshEval.effectiveRisk, .r4)
        vm.previewDistilledLocalRule()
        XCTAssertNil(vm.distilledDraft)
        XCTAssertNotNil(vm.errorMessage)

        // 5. 合成应用缓存（R1）可生成只读规则草稿预览
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.appCache.safetyContext)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.evaluation?.effectiveRisk, .r1)
        vm.previewDistilledLocalRule()
        XCTAssertNotNil(vm.distilledDraft)
        XCTAssertNotNil(vm.distilledRuleJSONPreview)

        // 切回 .off 应清空旧评估与草稿
        vm.mode = .off
        XCTAssertNil(vm.evaluation)
        XCTAssertNil(vm.distilledDraft)
        XCTAssertNil(vm.distilledRuleJSONPreview)
    }

    @MainActor
    func testSettingsViewGeneralAndAIInterpreterTabsMountOffscreenInBothLanguages() {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let shellState = AppShellState(
            localization: localization,
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        )

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            for tab in [SettingsTab.general, .aiInterpreter] {
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                defer { window.close() }

                let view = NSHostingView(
                    rootView: SettingsView(shellState: shellState, initialTab: tab)
                        .environment(\.locale, localization.locale)
                )
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                XCTAssertTrue(view.window === window)
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
            }
        }
    }
}
