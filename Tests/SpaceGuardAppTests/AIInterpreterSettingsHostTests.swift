import AppKit
import Foundation
import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 纯内存离线模拟替身（零真实网络、零 Keychain、零磁盘扫描）。
private struct StubOfflineAISimulator: AIOfflineSimulationProviding {
    func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        _ = requestData
        _ = configuration
        let payload: [String: Any] = [
            "schemaVersion": "1.0",
            "ownerApp": "SyntheticPreviewApp",
            "category": "cache",
            "purpose": "Synthetic offline simulation response",
            "deleteConsequence": "No real files are targeted",
            "suggestedRisk": "R0",
            "confidence": 0.9,
            "recommendedAction": "inspect_manually",
            "evidenceBasis": ["synthetic_simulation"]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
        _ = configuration
    }
}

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
        // 默认未注入模拟器时，即使切到 .local 也保持保守拒绝（DisabledAIOfflineSimulator）
        let defaultVM = AIInterpreterSettingsHostView.makeOfflineViewModel(locale: .zhHans)
        defaultVM.mode = .local
        defaultVM.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        defaultVM.modelName = "offline-sim"
        await defaultVM.explainTargetOfflineSimulation(AISyntheticPreviewTarget.dirtyGitWorktree.safetyContext)
        XCTAssertNotNil(defaultVM.errorMessage)
        XCTAssertNil(defaultVM.evaluation)

        // 注入返回 R0 的离线模拟替身：验证客户端风险只升不降（Worktree >= R3，SSH 密钥 == R4）
        let vm = AIInterpreterSettingsHostView.makeOfflineViewModel(
            locale: .zhHans,
            simulator: StubOfflineAISimulator()
        )
        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "offline-sim"

        // 1. 脏 Git Worktree 在离线模拟下也应至少被客户端强升至 R3
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.dirtyGitWorktree.safetyContext)
        XCTAssertNil(vm.errorMessage)
        guard let worktreeEval = vm.evaluation else {
            return XCTFail("离线模拟应对脏 Git Worktree 产出评估结果")
        }
        XCTAssertGreaterThanOrEqual(worktreeEval.effectiveRisk, .r3)

        // 2. 受保护 SSH 密钥应被 Denylist 强升至 R4，且安全护栏拒绝为其沉淀规则草稿
        await vm.explainTargetOfflineSimulation(AISyntheticPreviewTarget.protectedSSHKey.safetyContext)
        XCTAssertNil(vm.errorMessage)
        guard let sshEval = vm.evaluation else {
            return XCTFail("离线模拟应对受保护 SSH 密钥产出评估结果")
        }
        XCTAssertEqual(sshEval.effectiveRisk, .r4)
        vm.previewDistilledLocalRule()
        XCTAssertNil(vm.distilledDraft)
        XCTAssertNotNil(vm.errorMessage)

        // 3. 合成应用缓存（R1）可生成只读规则草稿预览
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
