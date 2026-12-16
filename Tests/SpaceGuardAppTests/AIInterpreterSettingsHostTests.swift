import AppKit
import Darwin
import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页端内 AI 解释器真实宿主页测试（默认 `.off`、元数据采集器、逐次一次性授权）。
final class AIInterpreterSettingsHostTests: XCTestCase {
    @MainActor
    func testMakeAuthorizedViewModelStartsDisabledAndBindsRealHomeDirectory() {
        let vm = AIInterpreterSettingsHostView.makeAuthorizedViewModel(locale: .zhHans)
        XCTAssertTrue(vm.isAuthorizedTransportEnabled)
        XCTAssertEqual(vm.mode, .off)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        XCTAssertNil(vm.evaluation)
    }

    func testLocalAITargetInspectorBuildsContextFromRealTemporaryFileAndDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ai-inspect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("notes.log")
        try Data("hello-world".utf8).write(to: fileURL)

        let dirContext = LocalAITargetInspector.inspect(url: tempDir)
        XCTAssertEqual(dirContext?.rawPath, tempDir.path)
        XCTAssertEqual(dirContext?.isDirectory, true)
        XCTAssertEqual(dirContext?.fileCount, 1)
        XCTAssertEqual(dirContext?.sampleEntries, ["notes.log"])
        XCTAssertEqual(dirContext?.extensionHistogram["log"], 1)
        XCTAssertEqual(dirContext?.baselineClientRisk, .r2)
        XCTAssertEqual(dirContext?.hasVerifiedTargetBinding, false)
        XCTAssertEqual(dirContext?.hasTrustedEvidence, false)
        XCTAssertEqual(dirContext?.hasUnknownOwnershipOrResidency, true)

        let fileContext = LocalAITargetInspector.inspect(url: fileURL)
        XCTAssertEqual(fileContext?.rawPath, fileURL.path)
        XCTAssertEqual(fileContext?.isDirectory, false)
        XCTAssertEqual(fileContext?.fileCount, 1)
        XCTAssertEqual(fileContext?.logicalBytes, 11)
        XCTAssertEqual(fileContext?.baselineClientRisk, .r2)
        XCTAssertEqual(fileContext?.hasVerifiedTargetBinding, false)
        XCTAssertEqual(fileContext?.hasTrustedEvidence, false)
        XCTAssertEqual(fileContext?.hasUnknownOwnershipOrResidency, true)

        let missingURL = tempDir.appendingPathComponent("missing.txt")
        XCTAssertNil(LocalAITargetInspector.inspect(url: missingURL))
    }

    func testLocalAITargetInspectorContextTriggersConservativeRiskGateAndUnverifiedDraftState() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ai-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let context = try XCTUnwrap(LocalAITargetInspector.inspect(url: tempDir))
        XCTAssertFalse(context.hasVerifiedTargetBinding)
        XCTAssertFalse(context.hasTrustedEvidence)

        let modelResponse = try AIResponseSchemaV1(
            ownerApp: "SampleTool",
            category: .cache,
            purpose: "Temporary logs",
            deleteConsequence: "Logs will be recreated",
            suggestedRisk: .r1,
            confidence: 0.9,
            recommendedAction: .trashCandidate
        )
        let denylist = HardcodedDenylist(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        let evaluation = AIRiskPolicyGate.applyClientSafetyGate(
            response: modelResponse,
            targetContext: context,
            denylist: denylist
        )
        XCTAssertEqual(evaluation.effectiveRisk, .r2)
        XCTAssertTrue(evaluation.wasElevatedByClient)

        let (draft, _) = try LocalRuleDistiller.distillDraft(from: evaluation, denylist: denylist)
        XCTAssertEqual(draft.verificationState, .unverifiedTargetBinding)
        XCTAssertFalse(draft.isLoadableByRuleEngine)
        XCTAssertFalse(draft.defaultSelected)
    }

    func testUnreadableDirectoryMarksUnknownPermissionAndUntrustedEvidence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ai-noperm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            _ = Darwin.chmod(tempDir.path, 0o700)
            try? FileManager.default.removeItem(at: tempDir)
        }

        XCTAssertEqual(Darwin.chmod(tempDir.path, 0o000), 0)
        let context = try XCTUnwrap(LocalAITargetInspector.inspect(url: tempDir))
        XCTAssertFalse(context.hasVerifiedTargetBinding)
        XCTAssertFalse(context.hasTrustedEvidence)
        if Darwin.geteuid() != 0 {
            XCTAssertTrue(context.hasUnknownPermission)
            XCTAssertTrue(context.hasUntrustedEvidence)
        }
    }

    @MainActor
    func testSettingsViewAIInterpreterTabMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let shellState = AppShellState(localization: localization)

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = SettingsView(shellState: shellState, initialTab: .aiInterpreter)
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible)
        }
    }
}
