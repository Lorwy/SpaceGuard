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
    func testR1FlowSingleActiveTokenPolicyRebuildClearsConfirmationsAndRevokesOldToken() async {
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

        // 重建清单必须清空已勾选确认并作废旧令牌
        vm.buildManifestPreview()
        XCTAssertNotNil(vm.builtManifest)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertNil(vm.issuedAuthorization)
        await vm.flushPendingRevocations()
        let firstRevoked = await vm.authorityIsRevoked(firstToken.id)
        XCTAssertTrue(firstRevoked)

        // 重新确认新清单后再次签发并显式撤销
        vm.isR1Confirmed = true
        await vm.issueDryRunAuthorization()
        guard let secondToken = vm.issuedAuthorization, let rebuiltManifest = vm.builtManifest else {
            XCTFail("重建清单并重新确认后应成功签发新令牌")
            return
        }
        XCTAssertNotEqual(secondToken.id, firstToken.id)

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
    func testR1AndR2ManifestPreservesUnknownReclaimableBytesAndRevokesOnConfirmationEdit() async {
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
        guard let token = vm.issuedAuthorization else {
            XCTFail("补齐 R2 显式确认后应签发干跑令牌")
            return
        }

        // 取消勾选 R2 确认后，旧授权立即清空并在权威容器撤销
        vm.isR2ExplicitlyConfirmed = false
        XCTAssertNil(vm.issuedAuthorization)
        await vm.flushPendingRevocations()
        let revoked = await vm.authorityIsRevoked(token.id)
        XCTAssertTrue(revoked)
    }

    @MainActor
    func testR3ExtraConfirmationResetDrillAndSelectionChangeRevokesIssuedToken() async {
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

        // 缺少 R3 原因或二次确认均必须被拒收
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

        // 变更勾选触发全量重置与旧令牌撤销
        vm.toggleSelection(id: r1.id)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        XCTAssertFalse(vm.isR1Confirmed)
        XCTAssertFalse(vm.isR2ExplicitlyConfirmed)
        XCTAssertFalse(vm.isR3ExtraConfirmed)
        XCTAssertEqual(vm.r3ConfirmationReason, "")

        await vm.flushPendingRevocations()
        let revoked = await vm.authorityIsRevoked(token.id)
        XCTAssertTrue(revoked)

        // 变更勾选后只保留 R1+R3 混合清单，需补齐全部对应确认后签发，再验证 resetDrill() 生命周期
        vm.buildManifestPreview()
        vm.isR1Confirmed = true
        vm.isR2ExplicitlyConfirmed = true
        vm.isR3ExtraConfirmed = true
        vm.r3ConfirmationReason = "重置前演练确认"
        await vm.issueDryRunAuthorization()
        guard let resetToken = vm.issuedAuthorization else {
            XCTFail("重置前应成功签发令牌")
            return
        }
        vm.resetDrill()
        XCTAssertEqual(vm.selectedCount, 0)
        XCTAssertNil(vm.builtManifest)
        XCTAssertNil(vm.issuedAuthorization)
        await vm.flushPendingRevocations()
        let resetRevoked = await vm.authorityIsRevoked(resetToken.id)
        XCTAssertTrue(resetRevoked)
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
}
