import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardDeletion
import SwiftUI
import XCTest

/// 主窗口清理页不可变事务预览、分层风险确认与干跑授权撤销单元测试。
final class TransactionPreviewDrillTests: XCTestCase {
    @MainActor
    func testInitialStateAllUnselectedDenylistLockedAndConfirmationsBlockedWithoutManifest() {
        let vm = TransactionPreviewDrillViewModel()
        XCTAssertEqual(vm.candidates.count, 4)
        XCTAssertEqual(vm.selectedCount, 0)
        XCTAssertTrue(vm.candidates.allSatisfy { !$0.isSelected })
        XCTAssertFalse(vm.candidates.first(where: { $0.riskLevel == .r4 })?.isSelectable ?? true)
        XCTAssertEqual(vm.candidates.filter(\.isSelectable).count, 3)

        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.hasPendingAuthorityWork)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertFalse(vm.isR2ExplicitlyConfirmed)
        XCTAssertFalse(vm.isR3ExtraConfirmed)
        XCTAssertEqual(vm.r3ConfirmationReason, "")

        // 没有清单时尝试设置确认状态必须被自动复位且拦截
        vm.isR1Confirmed = true
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertNotNil(vm.lastErrorMessage)
    }

    @MainActor
    func testToggleR4AndEmptyManifestBuildAreRejected() {
        let vm = TransactionPreviewDrillViewModel()
        guard let r4 = vm.candidates.first(where: { $0.riskLevel == .r4 }) else {
            XCTFail("缺少合成 R4 候选")
            return
        }

        vm.toggleSelection(id: r4.id)
        XCTAssertFalse(vm.candidates.first(where: { $0.id == r4.id })?.isSelected ?? true)
        XCTAssertNotNil(vm.lastErrorMessage)
        XCTAssertEqual(vm.selectedCount, 0)

        vm.buildManifestPreview()
        XCTAssertNil(vm.builtManifest)
        XCTAssertNotNil(vm.lastErrorMessage)
    }

    @MainActor
    func testR1FlowSerializesRebuildRevocationBeforeReissuance() async {
        let vm = TransactionPreviewDrillViewModel()
        guard let r1 = vm.candidates.first(where: { $0.riskLevel == .r1 }) else {
            XCTFail("缺少合成 R1 候选")
            return
        }

        vm.toggleSelection(id: r1.id)
        vm.buildManifestPreview()
        guard let manifest = vm.builtManifest else {
            XCTFail("R1 选中后应成功构建不可变清单")
            return
        }
        XCTAssertEqual(manifest.items.count, 1)
        XCTAssertEqual(manifest.estimatedReclaimableBytes, 134_217_728)
        XCTAssertFalse(vm.manifestRequiresR2Confirmation)
        XCTAssertFalse(vm.manifestRequiresR3Confirmation)

        // 未确认 R1 时绝不签发
        await vm.issueDryRunAuthorization()
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 显式确认后签发成功，且仅在有效期内通过权威校验
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        guard let firstToken = vm.issuedAuthorization else {
            XCTFail("显式确认 R1 后应签发干跑令牌")
            return
        }
        XCTAssertNil(vm.lastErrorMessage)

        let validNow = await vm.validateTokenAgainstAuthority(
            firstToken,
            manifest: manifest,
            at: TransactionPreviewDrillViewModel.fixedClockDate.addingTimeInterval(60)
        )
        XCTAssertTrue(validNow)

        let expiredNow = await vm.validateTokenAgainstAuthority(
            firstToken,
            manifest: manifest,
            at: TransactionPreviewDrillViewModel.fixedClockDate.addingTimeInterval(301)
        )
        XCTAssertFalse(expiredNow)

        // 已存在有效令牌时禁止重复签发，且绝不覆盖原令牌
        await vm.issueDryRunAuthorization()
        XCTAssertEqual(vm.issuedAuthorization?.id, firstToken.id)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 重建清单触发串行撤销：直接走正常重新确认与再签发流程（无需测试手动 flush）
        vm.buildManifestPreview()
        XCTAssertNotNil(vm.builtManifest)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertNil(vm.issuedAuthorization)

        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        guard let secondToken = vm.issuedAuthorization, let rebuiltManifest = vm.builtManifest else {
            XCTFail("重建清单并重新确认后应串行完成旧令牌撤销并签发新令牌")
            return
        }
        XCTAssertNotEqual(secondToken.id, firstToken.id)
        XCTAssertFalse(vm.isRevokingPendingToken)
        let firstRevoked = await vm.authorityIsRevoked(firstToken.id)
        XCTAssertTrue(firstRevoked)

        // 显式撤销第二个令牌
        await vm.revokeDryRunAuthorization()
        XCTAssertNil(vm.issuedAuthorization)
        let secondRevoked = await vm.authorityIsRevoked(secondToken.id)
        XCTAssertTrue(secondRevoked)

        let validAfterRevoke = await vm.validateTokenAgainstAuthority(
            secondToken,
            manifest: rebuiltManifest,
            at: TransactionPreviewDrillViewModel.fixedClockDate.addingTimeInterval(10)
        )
        XCTAssertFalse(validAfterRevoke)
    }

    @MainActor
    func testR1AndR2ManifestPreservesUnknownReclaimableBytesAndSerializesEditRevokeThenReissue() async {
        let vm = TransactionPreviewDrillViewModel()
        guard let r1 = vm.candidates.first(where: { $0.riskLevel == .r1 }),
              let r2 = vm.candidates.first(where: { $0.riskLevel == .r2 }) else {
            XCTFail("缺少合成 R1 / R2 候选")
            return
        }

        vm.toggleSelection(id: r1.id)
        vm.toggleSelection(id: r2.id)
        vm.buildManifestPreview()
        guard let manifest = vm.builtManifest else {
            XCTFail("R1+R2 选中后应成功构建不可变清单")
            return
        }
        // R2 可释放量为 nil 时，整单保守估算必须保持 nil（绝不伪造 0 或仅算 R1）
        XCTAssertNil(manifest.estimatedReclaimableBytes)
        XCTAssertTrue(vm.manifestRequiresR2Confirmation)
        XCTAssertFalse(vm.manifestRequiresR3Confirmation)

        // 仅确认 R1 而未确认 R2 必须被拒收
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 补齐 R2 确认后签发成功
        vm.isR2ExplicitlyConfirmed = true
        await vm.issueDryRunAuthorization()
        guard let firstToken = vm.issuedAuthorization else {
            XCTFail("补齐 R2 显式确认后应签发干跑令牌")
            return
        }

        // 编辑确认 -> 串行撤销旧授权 -> 再次确认并重新签发，必须确保旧令牌已撤销且只有新令牌有效
        vm.isR2ExplicitlyConfirmed = false
        XCTAssertNil(vm.issuedAuthorization)
        vm.isR2ExplicitlyConfirmed = true
        await vm.issueDryRunAuthorization()
        guard let secondToken = vm.issuedAuthorization else {
            XCTFail("重新确认后应串行完成撤销并签发新令牌")
            return
        }
        XCTAssertNotEqual(secondToken.id, firstToken.id)
        let firstRevoked = await vm.authorityIsRevoked(firstToken.id)
        XCTAssertTrue(firstRevoked)
        let secondRevoked = await vm.authorityIsRevoked(secondToken.id)
        XCTAssertFalse(secondRevoked)
    }

    @MainActor
    func testR3ExtraConfirmationResetDrillAndSelectionChangeSerializesRevocation() async {
        let vm = TransactionPreviewDrillViewModel()
        guard let r1 = vm.candidates.first(where: { $0.riskLevel == .r1 }),
              let r3 = vm.candidates.first(where: { $0.riskLevel == .r3 }) else {
            XCTFail("缺少合成 R1 / R3 候选")
            return
        }

        vm.toggleSelection(id: r3.id)
        vm.buildManifestPreview()
        guard vm.builtManifest != nil else {
            XCTFail("R3 选中后应成功构建不可变清单")
            return
        }
        XCTAssertTrue(vm.manifestRequiresR2Confirmation)
        XCTAssertTrue(vm.manifestRequiresR3Confirmation)
        XCTAssertEqual(vm.manifestR3ItemCount, 1)

        // 缺少 R3 原因必须被拒收
        vm.isR1Confirmed = true
        vm.isR2ExplicitlyConfirmed = true
        vm.isR3ExtraConfirmed = true
        vm.r3ConfirmationReason = "   "
        await vm.issueDryRunAuthorization()
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertNotNil(vm.lastErrorMessage)

        vm.r3ConfirmationReason = "用户已核对高影响工作区索引并同意干跑演练"
        await vm.issueDryRunAuthorization()
        guard let token = vm.issuedAuthorization else {
            XCTFail("完整填写 R3 二次确认后应签发干跑令牌")
            return
        }

        // 变更勾选触发全量重置，随后重新构建并签发时，旧令牌必须在权威容器内已被撤销
        vm.toggleSelection(id: r1.id)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertFalse(vm.isR2ExplicitlyConfirmed)
        XCTAssertFalse(vm.isR3ExtraConfirmed)
        XCTAssertEqual(vm.r3ConfirmationReason, "")

        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        vm.isR2ExplicitlyConfirmed = true
        vm.isR3ExtraConfirmed = true
        vm.r3ConfirmationReason = "混合清单二次确认"
        await vm.issueDryRunAuthorization()
        guard let nextToken = vm.issuedAuthorization else {
            XCTFail("重选后应串行完成撤销并签发新令牌")
            return
        }
        let firstRevoked = await vm.authorityIsRevoked(token.id)
        XCTAssertTrue(firstRevoked)

        // 显式撤销并重置至初始态
        await vm.revokeDryRunAuthorization()
        let nextRevoked = await vm.authorityIsRevoked(nextToken.id)
        XCTAssertTrue(nextRevoked)

        vm.resetDrill()
        XCTAssertEqual(vm.selectedCount, 0)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
    }

    @MainActor
    func testConcurrentIssueReentryAndInflightMutationGuard() async {
        let vm = TransactionPreviewDrillViewModel()
        guard let r1 = vm.candidates.first(where: { $0.riskLevel == .r1 }),
              let r2 = vm.candidates.first(where: { $0.riskLevel == .r2 }) else {
            XCTFail("缺少合成 R1 / R2 候选")
            return
        }

        vm.toggleSelection(id: r1.id)
        vm.buildManifestPreview()
        vm.isR1Confirmed = true

        // 并发发起两次签发，主 Actor 原子占位必须确保只产生一个有效令牌且无残留忙态
        async let firstIssue: Void = vm.issueDryRunAuthorization()
        async let secondIssue: Void = vm.issueDryRunAuthorization()
        _ = await (firstIssue, secondIssue)

        guard let issuedToken = vm.issuedAuthorization else {
            XCTFail("并发签发收敛后应存在且仅存在一个有效令牌")
            return
        }
        XCTAssertFalse(vm.isPerformingAuthorityCall)
        XCTAssertFalse(vm.hasPendingAuthorityWork)

        // 并发发起两次撤销，入口守卫收敛并完成撤销
        async let firstRevoke: Void = vm.revokeDryRunAuthorization()
        async let secondRevoke: Void = vm.revokeDryRunAuthorization()
        _ = await (firstRevoke, secondRevoke)

        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isPerformingAuthorityCall)
        let revokedFirst = await vm.authorityIsRevoked(issuedToken.id)
        XCTAssertTrue(revokedFirst)

        // 等待挂起撤销期间变更勾选：不得发布过时令牌且旧令牌必须已撤销
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        guard let activeBeforeRebuild = vm.issuedAuthorization else {
            XCTFail("重签发应成功")
            return
        }
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        let pendingIssueTask = Task { @MainActor in
            await vm.issueDryRunAuthorization()
        }
        vm.toggleSelection(id: r2.id)
        await pendingIssueTask.value

        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isPerformingAuthorityCall)
        let oldRevoked = await vm.authorityIsRevoked(activeBeforeRebuild.id)
        XCTAssertTrue(oldRevoked)
    }

    @MainActor
    func testCleanReadOnlyHostPageMountsTransactionPreviewDrillOffscreenInBothLanguages() {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let view = NSHostingView(
                rootView: CleanReadOnlyHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    initialSection: .transactionPreviewDrill
                )
                .environment(\.locale, localization.locale)
            )
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }

    @MainActor
    func testHostSectionSwitchRevokesDryRunAndAllowsFreshConfirmation() async throws {
        let vm = TransactionPreviewDrillViewModel()
        let window = mountDrill(vm)
        defer { window.close() }
        let r1 = try XCTUnwrap(vm.candidates.first { $0.riskLevel == .r1 })
        vm.toggleSelection(id: r1.id)
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        let old = try XCTUnwrap(vm.issuedAuthorization)

        try switchDrillSection(in: window, to: 1)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertEqual(vm.selectedCount, 0)
        try switchDrillSection(in: window, to: 3)
        vm.toggleSelection(id: r1.id)
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        let revoked = await vm.authorityIsRevoked(old.id)
        XCTAssertTrue(revoked)
        XCTAssertNotEqual(try XCTUnwrap(vm.issuedAuthorization).id, old.id)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }

    @MainActor
    func testHostSectionSwitchRevokesLateInMemoryTokenWithoutRepublishing() async throws {
        var late: DeletionAuthorization?
        var hold: CheckedContinuation<Void, Never>?
        let vm = TransactionPreviewDrillViewModel { token in
            late = token
            await withCheckedContinuation { hold = $0 }
        }
        let window = mountDrill(vm)
        defer {
            hold?.resume()
            window.close()
        }
        let r1 = try XCTUnwrap(vm.candidates.first { $0.riskLevel == .r1 })
        vm.toggleSelection(id: r1.id)
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        vm.triggerIssueDryRun()
        for _ in 0..<1000 where hold == nil { await Task.yield() }
        let paused = try XCTUnwrap(hold)
        let token = try XCTUnwrap(late)
        try switchDrillSection(in: window, to: 1)
        try switchDrillSection(in: window, to: 3)
        hold = nil
        paused.resume()
        for _ in 0..<1000 where vm.hasPendingAuthorityWork { await Task.yield() }
        XCTAssertFalse(vm.hasPendingAuthorityWork)
        let revoked = await vm.authorityIsRevoked(token.id)
        XCTAssertTrue(revoked)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertNil(vm.lastErrorMessage)
    }

    @MainActor
    private func mountDrill(_ model: TransactionPreviewDrillViewModel) -> NSWindow {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .en),
            catalog: LocalizedCatalog.load()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CleanReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)),
            localization: localization,
            initialSection: .transactionPreviewDrill,
            transactionPreviewViewModel: model
        ).environment(\.locale, localization.locale))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor
    private func switchDrillSection(in window: NSWindow, to index: Int) throws {
        let labels = [
            "Selected Folder Dedupe", "Rule Risk Tiers (Offline Sample)",
            "Dev Builds & Git Guard (Sample)", "Tx Preview & Tiered Confirm (Dry-Run)"
        ]
        func findPicker(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl,
               (0..<control.segmentCount).compactMap({ control.label(forSegment: $0) }) == labels {
                return control
            }
            return view.subviews.lazy.compactMap { findPicker(in: $0) }.first
        }
        let content = try XCTUnwrap(window.contentView)
        let picker = try XCTUnwrap(findPicker(in: content))
        picker.selectedSegment = index
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        content.layoutSubtreeIfNeeded()
    }
}
