import Foundation
import XCTest
@testable import SpaceGuardCore
@testable import SpaceGuardDeletion

/// 不可变清单构建、共享权威授权撤销、采样后时钟复检与只读预检证据单元测试（纯合成夹具，零磁盘副作用）。
final class PreflightTests: XCTestCase {
    private let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 1. 候选转换、保守可释放估算与不可变清单构建

    func testUnselectedAndUncertainCandidatesExcludedFromManifest() throws {
        let selectedR1 = makeCandidate(
            id: UUID(),
            fileID: 101,
            path: "/Users/alice/Library/Caches/com.example.app/cache.bin",
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: true,
            isUncertaintyFlagged: false
        )
        let unselectedR1 = makeCandidate(
            id: UUID(),
            fileID: 102,
            path: "/Users/alice/Library/Caches/com.example.app/unselected.bin",
            riskLevel: .r1,
            isSelected: false,
            isUncertaintyFlagged: false
        )
        let uncertainDefault = makeCandidate(
            id: UUID(),
            fileID: 103,
            path: "/Users/alice/Library/Caches/com.example.app/uncertain.bin",
            riskLevel: .r2,
            isUncertaintyFlagged: true
        )
        let uncertainFlaggedEvenSelected = makeCandidate(
            id: UUID(),
            fileID: 104,
            path: "/Users/alice/Library/Caches/com.example.app/uncertain-selected.bin",
            riskLevel: .r2,
            isSelected: true,
            isUncertaintyFlagged: true
        )

        XCTAssertFalse(uncertainDefault.isSelected)

        let manifest = try ManifestBuilder.build(
            from: [selectedR1, unselectedR1, uncertainDefault, uncertainFlaggedEvenSelected],
            operationType: .cleanup,
            denylist: denylist,
            createdAt: baseDate
        )

        XCTAssertEqual(manifest.items.count, 1)
        XCTAssertEqual(manifest.items.first?.id, selectedR1.id)
        XCTAssertEqual(manifest.estimatedReclaimableBytes, 4096)
    }

    func testManifestEstimatedReclaimableBytesNeverUsesLogicalBytesFallback() throws {
        // 场景 A：全部入选条目都有可信保守估算值，且与 logicalBytes 不同（如稀疏文件）时，仅累加保守估算值
        let sparseCandidate = makeCandidate(
            fileID: 151,
            path: "/Users/alice/Library/Caches/sparse.img",
            logicalBytes: 10_000_000,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: true
        )
        let normalCandidate = makeCandidate(
            fileID: 152,
            path: "/Users/alice/Library/Caches/normal.bin",
            logicalBytes: 2048,
            estimatedReclaimableBytes: 2048,
            riskLevel: .r1,
            isSelected: true
        )
        let knownManifest = try ManifestBuilder.build(
            from: [sparseCandidate, normalCandidate],
            denylist: denylist,
            createdAt: baseDate
        )
        XCTAssertEqual(knownManifest.estimatedReclaimableBytes, 6144)

        // 场景 B：任一条目未提供可信保守估算值（estimatedReclaimableBytes == nil），清单必须保持 nil（未知）
        let unknownEstimateCandidate = makeCandidate(
            fileID: 153,
            path: "/Users/alice/Library/Caches/icloud-placeholder.bin",
            logicalBytes: 5_000_000,
            estimatedReclaimableBytes: nil,
            riskLevel: .r1,
            isSelected: true
        )
        let unknownManifest = try ManifestBuilder.build(
            from: [sparseCandidate, unknownEstimateCandidate],
            denylist: denylist,
            createdAt: baseDate
        )
        XCTAssertNil(unknownManifest.estimatedReclaimableBytes)
    }

    func testManifestBuilderRejectsR0R4DenylistSubtreeIntersectionAndDuplicates() throws {
        let r0Candidate = makeCandidate(
            fileID: 201,
            path: "/Users/alice/Library/Caches/r0.dat",
            riskLevel: .r0,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [r0Candidate], denylist: denylist)
        ) { error in
            guard case .riskLevelBlocked(_, .r0) = error else {
                XCTFail("期望抛出 R0 阻断错误，实际为: \(error)")
                return
            }
        }

        let r4Candidate = makeCandidate(
            fileID: 202,
            path: "/Users/alice/Library/Caches/r4.dat",
            riskLevel: .r4,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [r4Candidate], denylist: denylist)
        ) { error in
            guard case .riskLevelBlocked(_, .r4) = error else {
                XCTFail("期望抛出 R4 阻断错误，实际为: \(error)")
                return
            }
        }

        let intersectingDir = makeCandidate(
            fileID: 203,
            path: "/private",
            fileType: .directory,
            riskLevel: .r3,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [intersectingDir], denylist: denylist)
        ) { error in
            guard case .denylistBlocked = error else {
                XCTFail("期望抛出 denylistBlocked，实际为: \(error)")
                return
            }
        }

        let dupID = UUID()
        let firstByID = makeCandidate(
            id: dupID,
            fileID: 205,
            path: "/Users/alice/Library/Caches/a.bin",
            riskLevel: .r1,
            isSelected: true
        )
        let secondByID = makeCandidate(
            id: dupID,
            fileID: 206,
            path: "/Users/alice/Library/Caches/b.bin",
            riskLevel: .r1,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [firstByID, secondByID], denylist: denylist)
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望抛出重复 ID 的 toctouMismatch，实际为: \(error)")
                return
            }
        }

        let firstByIdentity = makeCandidate(
            id: UUID(),
            fileID: 207,
            path: "/Users/alice/Library/Caches/c.bin",
            riskLevel: .r1,
            isSelected: true
        )
        let secondByIdentity = makeCandidate(
            id: UUID(),
            fileID: 207,
            path: "/Users/alice/Library/Caches/d.bin",
            riskLevel: .r1,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [firstByIdentity, secondByIdentity], denylist: denylist)
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望抛出重复身份的 toctouMismatch，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 2. 显式确认默认值、分层风险门禁与共享权威撤销

    func testRiskConfirmationDefaultsToUnconfirmedAndRejectsImplicitApproval() async throws {
        let authority = AuthorizationAuthority()
        let r1Item = makeCandidate(
            fileID: 300,
            path: "/Users/alice/Library/Caches/default-unconfirmed.cache",
            riskLevel: .r1,
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(from: [r1Item], denylist: denylist, createdAt: baseDate)

        // 默认构造的 RiskConfirmation 全部确认标记必须为 false，严禁隐式同意
        let defaultConfirmation = RiskConfirmation(manifest: manifest)
        XCTAssertFalse(defaultConfirmation.isR1Confirmed)
        XCTAssertFalse(defaultConfirmation.isR2ExplicitlyConfirmed)
        XCTAssertFalse(defaultConfirmation.isR3ExtraConfirmed)

        await assertThrowsSpaceGuardErrorAsync {
            _ = try await authority.issue(
                manifest: manifest,
                confirmation: defaultConfirmation,
                now: baseDate,
                denylist: denylist
            )
        } verify: { error in
            guard case .riskLevelBlocked(_, .r1) = error else {
                XCTFail("期望未显式确认时被 R1 门禁阻断，实际为: \(error)")
                return
            }
        }
    }

    func testRiskConfirmationTieredGatesForR1R2R3() async throws {
        let authority = AuthorizationAuthority()

        // R1 显式常规确认
        let r1Item = makeCandidate(
            fileID: 301,
            path: "/Users/alice/Library/Caches/r1.cache",
            riskLevel: .r1,
            isSelected: true
        )
        let r1Manifest = try ManifestBuilder.build(from: [r1Item], denylist: denylist, createdAt: baseDate)
        let r1Auth = try await authority.issue(
            manifest: r1Manifest,
            confirmation: RiskConfirmation(manifest: r1Manifest, isR1Confirmed: true),
            now: baseDate,
            denylist: denylist
        )
        XCTAssertEqual(r1Auth.authorizedItemIDs, [r1Item.id])

        // R2 缺少显式 R2 确认必须拒绝
        let r2Item = makeCandidate(
            fileID: 302,
            path: "/Users/alice/Downloads/installer.dmg",
            riskLevel: .r2,
            isSelected: true
        )
        let r2Manifest = try ManifestBuilder.build(from: [r2Item], denylist: denylist, createdAt: baseDate)
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await authority.issue(
                manifest: r2Manifest,
                confirmation: RiskConfirmation(
                    manifest: r2Manifest,
                    isR1Confirmed: true,
                    isR2ExplicitlyConfirmed: false
                ),
                now: baseDate,
                denylist: denylist
            )
        } verify: { error in
            guard case .riskLevelBlocked(_, .r2) = error else {
                XCTFail("期望 R2 未确认被阻断，实际为: \(error)")
                return
            }
        }

        _ = try await authority.issue(
            manifest: r2Manifest,
            confirmation: RiskConfirmation(
                manifest: r2Manifest,
                isR1Confirmed: true,
                isR2ExplicitlyConfirmed: true
            ),
            now: baseDate,
            denylist: denylist
        )

        // R3 缺少额外二次确认或计数不匹配均拒绝
        let r3Item = makeCandidate(
            fileID: 303,
            path: "/Users/alice/Library/Developer/Xcode/Archives/OldArchive.xcarchive",
            fileType: .directory,
            riskLevel: .r3,
            isSelected: true
        )
        let r3Manifest = try ManifestBuilder.build(from: [r3Item], denylist: denylist, createdAt: baseDate)

        await assertThrowsSpaceGuardErrorAsync {
            _ = try await authority.issue(
                manifest: r3Manifest,
                confirmation: RiskConfirmation(
                    manifest: r3Manifest,
                    isR1Confirmed: true,
                    isR2ExplicitlyConfirmed: true,
                    isR3ExtraConfirmed: false,
                    r3ConfirmationReason: "确认清理旧归档",
                    r3ConfirmedItemCount: 1
                ),
                now: baseDate,
                denylist: denylist
            )
        } verify: { error in
            guard case .riskLevelBlocked(_, .r3) = error else {
                XCTFail("期望 R3 缺少额外确认被阻断，实际为: \(error)")
                return
            }
        }

        let r3Auth = try await authority.issue(
            manifest: r3Manifest,
            confirmation: RiskConfirmation(
                manifest: r3Manifest,
                isR1Confirmed: true,
                isR2ExplicitlyConfirmed: true,
                isR3ExtraConfirmed: true,
                r3ConfirmationReason: "已确认该归档无需保留",
                r3ConfirmedItemCount: 1
            ),
            now: baseDate,
            denylist: denylist
        )
        XCTAssertEqual(r3Auth.authorizedItemIDs, [r3Item.id])
    }

    func testAuthorityRevocationImmediatelyInvalidatesExistingTokenCopies() async throws {
        let authority = AuthorizationAuthority()
        let item = makeCandidate(
            fileID: 501,
            path: "/Users/alice/Library/Caches/shared-revoke.bin",
            riskLevel: .r1,
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(from: [item], denylist: denylist, createdAt: baseDate)

        // 签发令牌后模拟多个并发持有方各自持有值拷贝
        let holderAToken = try await authority.issue(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            now: baseDate,
            ttl: 60,
            denylist: denylist
        )
        let holderBToken = holderAToken

        // 在权威容器中撤销后，holderB 手里的旧值拷贝必须立即失效
        await authority.revoke(authorizationID: holderAToken.id, at: baseDate.addingTimeInterval(5), reason: "用户中止")

        await assertThrowsSpaceGuardErrorAsync {
            try await authority.validate(
                authorization: holderBToken,
                for: item.id,
                in: manifest,
                now: baseDate.addingTimeInterval(10)
            )
        } verify: { error in
            guard case .cancelled = error else {
                XCTFail("期望权威容器撤销后旧引用抛出 cancelled，实际为: \(error)")
                return
            }
        }

        // 未经权威容器签发登记的伪造令牌也必须被拒绝
        let unregisteredToken = DeletionAuthorization(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizedItemIDs: [item.id],
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            issuedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(300)
        )
        await assertThrowsSpaceGuardErrorAsync {
            try await authority.validate(
                authorization: unregisteredToken,
                for: item.id,
                in: manifest,
                now: baseDate
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望未登记令牌抛出 toctouMismatch，实际为: \(error)")
                return
            }
        }
    }

    func testAuthorizationBindingAndInvalidationOnManifestChange() async throws {
        let authority = AuthorizationAuthority()
        let item1 = makeCandidate(
            fileID: 401,
            path: "/Users/alice/Library/Caches/item1.bin",
            logicalBytes: 1024,
            riskLevel: .r1,
            isSelected: true
        )
        let manifestV1 = try ManifestBuilder.build(from: [item1], denylist: denylist, createdAt: baseDate)
        let authV1 = try await authority.issue(
            manifest: manifestV1,
            confirmation: RiskConfirmation(manifest: manifestV1, isR1Confirmed: true),
            now: baseDate,
            denylist: denylist
        )

        let mutatedItem1 = OperationManifestItem(
            id: item1.id,
            identity: item1.identity,
            canonicalPath: item1.canonicalPath,
            fileType: item1.fileType,
            logicalBytes: 2048,
            modifiedAt: item1.modifiedAt,
            riskLevel: item1.riskLevel,
            ruleID: item1.ruleID
        )
        let manifestV2SameID = OperationManifest(
            id: manifestV1.id,
            createdAt: baseDate,
            operationType: manifestV1.operationType,
            items: [mutatedItem1],
            estimatedReclaimableBytes: nil
        )
        XCTAssertNotEqual(manifestV1.fingerprint, manifestV2SameID.fingerprint)

        await assertThrowsSpaceGuardErrorAsync {
            try await authority.validate(
                authorization: authV1,
                for: item1.id,
                in: manifestV2SameID,
                now: baseDate
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望清单变更后旧授权失效，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 3. 完整实时证据、采样后时钟复检与零副作用

    func testVerifyBeforeExecutionRejectsMissingFieldsAndTOCTOUDrifts() async throws {
        let authority = AuthorizationAuthority()
        let fixedNow = baseDate
        let verifier = PreflightVerifier(clock: { fixedNow })
        let mtime = baseDate.addingTimeInterval(-3600)
        let candidate = makeCandidate(
            fileID: 701,
            path: "/Users/alice/Library/Caches/target.bin",
            fileType: .regularFile,
            logicalBytes: 4096,
            modifiedAt: mtime,
            riskLevel: .r1,
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(from: [candidate], denylist: denylist, createdAt: baseDate)
        let auth = try await authority.issue(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            now: baseDate,
            denylist: denylist
        )

        // 场景 A：缺少 observedLogicalBytes（不允许缺项通过）
        let missingBytesProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: item.identity,
                observedFileType: item.fileType,
                observedLogicalBytes: nil,
                observedModifiedAt: mtime
            )
        }
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: candidate.id,
                probe: missingBytesProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望缺少逻辑字节大小被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 B：缺少 observedModifiedAt（不允许缺项通过）
        let missingMtimeProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: item.identity,
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: nil
            )
        }
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: candidate.id,
                probe: missingMtimeProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望缺少修改时间被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 C：卷/inode 漂移
        let inodeDriftProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: FileIdentity(volumeID: 1, fileID: 9999),
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: mtime
            )
        }
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: candidate.id,
                probe: inodeDriftProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望 inode 漂移被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 D：resolvedPath 指向 Denylist 受保护路径
        let symlinkEscapeProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: "/Users/alice/.ssh/id_ed25519",
                observedIdentity: item.identity,
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: mtime
            )
        }
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: candidate.id,
                probe: symlinkEscapeProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .denylistBlocked = error else {
                XCTFail("期望符号链接逃逸被阻断，实际为: \(error)")
                return
            }
        }
    }

    func testVerifyBeforeExecutionRejectsExpirationDuringProbeUsingPostProbeClock() async throws {
        let authority = AuthorizationAuthority()
        let clock = MutableTestClock(now: baseDate)
        let verifier = PreflightVerifier(clock: { clock.now })

        let mtime = baseDate.addingTimeInterval(-60)
        let candidate = makeCandidate(
            fileID: 750,
            path: "/Users/alice/Library/Caches/clock-advance.bin",
            logicalBytes: 1024,
            modifiedAt: mtime,
            riskLevel: .r1,
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(from: [candidate], denylist: denylist, createdAt: baseDate)
        let auth = try await authority.issue(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            now: baseDate,
            ttl: 30,
            denylist: denylist
        )

        // 采样前时钟尚在有效期内，但采样耗时推进时钟超过 expiresAt（ttl=30）
        let slowProbe = SpyReadOnlyProbe { item in
            clock.advance(by: 35)
            return LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: item.identity,
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: item.modifiedAt
            )
        }

        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: candidate.id,
                probe: slowProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望采样期间超时在采样后时钟复检被拒绝，实际为: \(error)")
                return
            }
        }
    }

    func testVerifyBeforeExecutionProducesNonExecutableEvidenceWithZeroSideEffects() async throws {
        let authority = AuthorizationAuthority()
        let fixedNow = baseDate.addingTimeInterval(1)
        let verifier = PreflightVerifier(clock: { fixedNow })
        let mtime = baseDate.addingTimeInterval(-120)
        let candidate = makeCandidate(
            fileID: 801,
            path: "/Users/alice/Library/Caches/clean.log",
            fileType: .regularFile,
            logicalBytes: 512,
            estimatedReclaimableBytes: 512,
            modifiedAt: mtime,
            riskLevel: .r1,
            isSelected: true
        )

        let manifest = try ManifestBuilder.build(from: [candidate], denylist: denylist, createdAt: baseDate)
        let report = try verifier.staticPreflight(manifest: manifest, denylist: denylist)
        XCTAssertEqual(report.validatedItemCount, 1)
        XCTAssertEqual(report.highestRiskLevel, .r1)

        let auth = try await authority.issue(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            now: baseDate,
            denylist: denylist
        )

        let spyProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: item.identity,
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: item.modifiedAt
            )
        }

        let evidence = try await verifier.verifyBeforeExecution(
            manifest: manifest,
            authority: authority,
            authorization: auth,
            itemID: candidate.id,
            probe: spyProbe,
            denylist: denylist
        )

        XCTAssertEqual(spyProbe.probedItemIDs, [candidate.id])
        XCTAssertEqual(evidence.manifestID, manifest.id)
        XCTAssertEqual(evidence.manifestFingerprint, manifest.fingerprint)
        XCTAssertEqual(evidence.authorizationID, auth.id)
        XCTAssertEqual(evidence.itemID, candidate.id)
        XCTAssertEqual(evidence.resolvedPath, candidate.canonicalPath)
        XCTAssertEqual(evidence.identity, candidate.identity)
        XCTAssertEqual(evidence.fileType, .regularFile)
        XCTAssertEqual(evidence.observedLogicalBytes, 512)
        XCTAssertEqual(evidence.observedModifiedAt, mtime)
    }

    func testRejectsZeroPlaceholderIdentityAcrossManifestAuthorizationAndPreflight() async throws {
        let authority = AuthorizationAuthority()
        let fixedNow = baseDate
        let verifier = PreflightVerifier(clock: { fixedNow })
        let mtime = baseDate.addingTimeInterval(-60)

        let zeroCases: [(volumeID: UInt64, fileID: UInt64)] = [
            (0, 901),
            (16_777_220, 0)
        ]

        for (volumeID, fileID) in zeroCases {
            let zeroCandidate = makeCandidate(
                volumeID: volumeID,
                fileID: fileID,
                path: "/Users/alice/Library/Caches/zero-identity.bin",
                modifiedAt: mtime,
                riskLevel: .r1,
                isSelected: true
            )

            // 1. 清单构建层拒绝零身份占位
            assertThrowsSpaceGuardError(
                try ManifestBuilder.build(from: [zeroCandidate], denylist: denylist, createdAt: baseDate)
            ) { error in
                guard case .toctouMismatch = error else {
                    XCTFail("期望 ManifestBuilder 拒绝零身份占位，实际为: \(error)")
                    return
                }
            }

            // 2. 手工构造绕过构建器的零身份清单，静态预检与授权签发均必须拒绝
            let manualItem = OperationManifestItem(
                id: zeroCandidate.id,
                identity: FileIdentity(volumeID: volumeID, fileID: fileID),
                canonicalPath: zeroCandidate.canonicalPath,
                fileType: .regularFile,
                logicalBytes: 1024,
                modifiedAt: mtime,
                riskLevel: .r1
            )
            let manualManifest = OperationManifest(
                createdAt: baseDate,
                operationType: .cleanup,
                items: [manualItem]
            )

            assertThrowsSpaceGuardError(
                try verifier.staticPreflight(manifest: manualManifest, denylist: denylist)
            ) { error in
                guard case .toctouMismatch = error else {
                    XCTFail("期望 staticPreflight 拒绝零身份占位，实际为: \(error)")
                    return
                }
            }

            await assertThrowsSpaceGuardErrorAsync {
                _ = try await authority.issue(
                    manifest: manualManifest,
                    confirmation: RiskConfirmation(manifest: manualManifest, isR1Confirmed: true),
                    now: baseDate,
                    denylist: denylist
                )
            } verify: { error in
                guard case .toctouMismatch = error else {
                    XCTFail("期望 AuthorizationAuthority 拒绝零身份占位，实际为: \(error)")
                    return
                }
            }
        }

        // 3. 实时探针返回零身份占位时，verifyBeforeExecution 必须拒绝
        let validCandidate = makeCandidate(
            fileID: 902,
            path: "/Users/alice/Library/Caches/valid-item.bin",
            modifiedAt: mtime,
            riskLevel: .r1,
            isSelected: true
        )
        let validManifest = try ManifestBuilder.build(from: [validCandidate], denylist: denylist, createdAt: baseDate)
        let validAuth = try await authority.issue(
            manifest: validManifest,
            confirmation: RiskConfirmation(manifest: validManifest, isR1Confirmed: true),
            now: baseDate,
            denylist: denylist
        )

        let zeroProbe = SpyReadOnlyProbe { item in
            LiveTargetObservation(
                resolvedPath: item.canonicalPath,
                observedIdentity: FileIdentity(volumeID: 0, fileID: 0),
                observedFileType: item.fileType,
                observedLogicalBytes: item.logicalBytes,
                observedModifiedAt: item.modifiedAt
            )
        }
        await assertThrowsSpaceGuardErrorAsync {
            _ = try await verifier.verifyBeforeExecution(
                manifest: validManifest,
                authority: authority,
                authorization: validAuth,
                itemID: validCandidate.id,
                probe: zeroProbe,
                denylist: denylist
            )
        } verify: { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望实时探针零身份占位被拒绝，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 合成夹具辅助

    func testManifestBuilderRejectsParentAndChildOverlapRegardlessOfOrderAndResolvedPath() {
        let parentDir = makeCandidate(
            fileID: 1101,
            path: "/Users/alice/Library/Caches/OverlapApp",
            fileType: .directory,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: true
        )
        let childFile = makeCandidate(
            fileID: 1102,
            path: "/Users/alice/Library/Caches/OverlapApp/data.bin",
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            riskLevel: .r1,
            isSelected: true
        )
        let subDir = makeCandidate(
            fileID: 1103,
            path: "/Users/alice/Library/Caches/OverlapApp/sub",
            fileType: .directory,
            logicalBytes: 2048,
            estimatedReclaimableBytes: 2048,
            riskLevel: .r1,
            isSelected: true
        )
        let grandchildFile = makeCandidate(
            fileID: 1104,
            path: "/Users/alice/Library/Caches/OverlapApp/sub/deep.log",
            fileType: .regularFile,
            logicalBytes: 512,
            estimatedReclaimableBytes: 512,
            riskLevel: .r1,
            isSelected: true
        )
        let unrelatedSibling = makeCandidate(
            fileID: 1105,
            path: "/Users/alice/Library/Caches/OtherApp/item.tmp",
            fileType: .regularFile,
            logicalBytes: 256,
            estimatedReclaimableBytes: 256,
            riskLevel: .r1,
            isSelected: true
        )

        let overlappingSets: [[DeletionCandidate]] = [
            [parentDir, childFile],
            [childFile, parentDir],
            [grandchildFile, unrelatedSibling, parentDir],
            [parentDir, subDir],
            [subDir, parentDir]
        ]
        for set in overlappingSets {
            assertThrowsSpaceGuardError(
                try ManifestBuilder.build(from: set, denylist: denylist, createdAt: baseDate)
            ) { error in
                guard case let .invalidPath(_, reason) = error else {
                    XCTFail("期望抛出 invalidPath 拒绝父子路径重叠，实际为: \(error)")
                    return
                }
                XCTAssertTrue(reason.contains("父目录"), "错误信息应明确说明父目录覆盖原因，实际: \(reason)")
            }
        }

        // 含 `~` 展开、尾部斜杠、大小写差异与 `..` 的父子重叠路径同样拒绝
        let tildeParent = makeCandidate(
            fileID: 1106,
            path: "~/Library/Caches/OverlapApp/",
            fileType: .directory,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: true
        )
        let dotDotChild = makeCandidate(
            fileID: 1107,
            path: "/Users/alice/Library/Caches/overlapapp/sub/../a.log",
            fileType: .regularFile,
            logicalBytes: 512,
            estimatedReclaimableBytes: 512,
            riskLevel: .r1,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [tildeParent, dotDotChild], denylist: denylist, createdAt: baseDate)
        ) { error in
            guard case .invalidPath = error else {
                XCTFail("期望规范化后仍拒绝父子路径重叠，实际为: \(error)")
                return
            }
        }

        // 通过 resolvedPath 形成父子包含的候选组合同样拒绝
        let aliasedParent = DeletionCandidate(
            id: UUID(),
            identity: FileIdentity(volumeID: 16_777_220, fileID: 1108),
            canonicalPath: "/Users/alice/Library/Caches/AliasParent",
            resolvedPath: "/Users/alice/Library/Caches/RealTarget",
            fileType: .directory,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            modifiedAt: Date(timeIntervalSince1970: 1_699_999_000),
            riskLevel: .r1,
            ruleID: "test.rule",
            isSelected: true,
            isUncertaintyFlagged: false
        )
        let realChild = makeCandidate(
            fileID: 1109,
            path: "/Users/alice/Library/Caches/RealTarget/child.cache",
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            riskLevel: .r1,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [aliasedParent, realChild], denylist: denylist, createdAt: baseDate)
        ) { error in
            guard case .invalidPath = error else {
                XCTFail("期望 resolvedPath 形成父子重叠时同样抛出 invalidPath，实际为: \(error)")
                return
            }
        }
    }

    func testManifestBuilderAllowsSingleSelectionAndSimilarPrefixSiblings() throws {
        let parentUnselected = makeCandidate(
            fileID: 1201,
            path: "/Users/alice/Library/Caches/foo",
            fileType: .directory,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: false
        )
        let childSelected = makeCandidate(
            fileID: 1202,
            path: "/Users/alice/Library/Caches/foo/only-child.bin",
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            riskLevel: .r1,
            isSelected: true
        )
        let onlyChildManifest = try ManifestBuilder.build(
            from: [parentUnselected, childSelected], denylist: denylist, createdAt: baseDate
        )
        XCTAssertEqual(onlyChildManifest.items.count, 1)
        XCTAssertEqual(onlyChildManifest.estimatedReclaimableBytes, 1024)

        let parentUncertain = makeCandidate(
            fileID: 1203,
            path: "/Users/alice/Library/Caches/bar",
            fileType: .directory,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            riskLevel: .r1,
            isSelected: true,
            isUncertaintyFlagged: true
        )
        let barChild = makeCandidate(
            fileID: 1204,
            path: "/Users/alice/Library/Caches/bar/child.log",
            fileType: .regularFile,
            logicalBytes: 512,
            estimatedReclaimableBytes: 512,
            riskLevel: .r1,
            isSelected: true
        )
        let barManifest = try ManifestBuilder.build(
            from: [parentUncertain, barChild], denylist: denylist, createdAt: baseDate
        )
        XCTAssertEqual(barManifest.items.count, 1)
        XCTAssertEqual(barManifest.estimatedReclaimableBytes, 512)

        // 仅选父目录时照常通过
        let parentOnly = makeCandidate(
            fileID: 1205,
            path: "/Users/alice/Library/Caches/baz",
            fileType: .directory,
            logicalBytes: 8192,
            estimatedReclaimableBytes: 8192,
            riskLevel: .r1,
            isSelected: true
        )
        let childUnselected = makeCandidate(
            fileID: 1206,
            path: "/Users/alice/Library/Caches/baz/nested.bin",
            fileType: .regularFile,
            logicalBytes: 2048,
            estimatedReclaimableBytes: 2048,
            riskLevel: .r1,
            isSelected: false
        )
        let onlyParentManifest = try ManifestBuilder.build(
            from: [parentOnly, childUnselected], denylist: denylist, createdAt: baseDate
        )
        XCTAssertEqual(onlyParentManifest.items.count, 1)
        XCTAssertEqual(onlyParentManifest.estimatedReclaimableBytes, 8192)

        // 相似前缀的兄弟目录/文件按路径组件比较不得误判
        let siblingFoo = makeCandidate(
            fileID: 1207,
            path: "/Users/alice/Library/Caches/foo",
            fileType: .directory,
            logicalBytes: 1000,
            estimatedReclaimableBytes: 1000,
            riskLevel: .r1,
            isSelected: true
        )
        let siblingFoobar = makeCandidate(
            fileID: 1208,
            path: "/Users/alice/Library/Caches/foobar/a.log",
            fileType: .regularFile,
            logicalBytes: 200,
            estimatedReclaimableBytes: 200,
            riskLevel: .r1,
            isSelected: true
        )
        let siblingFooBak = makeCandidate(
            fileID: 1209,
            path: "/Users/alice/Library/Caches/foo.bak/b.log",
            fileType: .regularFile,
            logicalBytes: 300,
            estimatedReclaimableBytes: 300,
            riskLevel: .r1,
            isSelected: true
        )
        let siblingFooDash = makeCandidate(
            fileID: 1210,
            path: "/Users/alice/Library/Caches/foo-2",
            fileType: .regularFile,
            logicalBytes: 400,
            estimatedReclaimableBytes: 400,
            riskLevel: .r1,
            isSelected: true
        )
        let siblingsManifest = try ManifestBuilder.build(
            from: [siblingFoo, siblingFoobar, siblingFooBak, siblingFooDash],
            denylist: denylist,
            createdAt: baseDate
        )
        XCTAssertEqual(siblingsManifest.items.count, 4)
        XCTAssertEqual(siblingsManifest.estimatedReclaimableBytes, 1900)
        let report = try PreflightVerifier().staticPreflight(manifest: siblingsManifest, denylist: denylist)
        XCTAssertEqual(report.validatedItemCount, 4)
    }

    func testPreflightVerifierRejectsOverlappingManualManifestWithoutProbing() async throws {
        let mtime = baseDate.addingTimeInterval(-60)
        let parentItem = OperationManifestItem(
            identity: FileIdentity(volumeID: 16_777_220, fileID: 1301),
            canonicalPath: "/Users/alice/Library/Caches/ManualApp",
            fileType: .directory,
            logicalBytes: 4096,
            modifiedAt: mtime,
            riskLevel: .r1
        )
        let childItem = OperationManifestItem(
            identity: FileIdentity(volumeID: 16_777_220, fileID: 1302),
            canonicalPath: "/Users/alice/Library/Caches/manualapp/sub/../nested.bin",
            fileType: .regularFile,
            logicalBytes: 1024,
            modifiedAt: mtime,
            riskLevel: .r1
        )

        let fixedNow = baseDate.addingTimeInterval(1)
        let verifier = PreflightVerifier(clock: { fixedNow })
        let authority = AuthorizationAuthority()

        for items in [[parentItem, childItem], [childItem, parentItem]] {
            let manualManifest = OperationManifest(
                createdAt: baseDate,
                operationType: .cleanup,
                items: items,
                estimatedReclaimableBytes: 5120
            )
            assertThrowsSpaceGuardError(
                try verifier.staticPreflight(manifest: manualManifest, denylist: denylist)
            ) { error in
                guard case let .invalidPath(_, reason) = error else {
                    XCTFail("期望 staticPreflight 拒绝重叠清单，实际为: \(error)")
                    return
                }
                XCTAssertTrue(reason.contains("父目录"))
            }

            let auth = try await authority.issue(
                manifest: manualManifest,
                confirmation: RiskConfirmation(manifest: manualManifest, isR1Confirmed: true),
                now: baseDate,
                denylist: denylist
            )
            let spyProbe = SpyReadOnlyProbe { item in
                LiveTargetObservation(
                    resolvedPath: item.canonicalPath,
                    observedIdentity: item.identity,
                    observedFileType: item.fileType,
                    observedLogicalBytes: item.logicalBytes,
                    observedModifiedAt: item.modifiedAt
                )
            }

            await assertThrowsSpaceGuardErrorAsync {
                _ = try await verifier.verifyBeforeExecution(
                    manifest: manualManifest,
                    authority: authority,
                    authorization: auth,
                    itemID: childItem.id,
                    probe: spyProbe,
                    denylist: denylist
                )
            } verify: { error in
                guard case .invalidPath = error else {
                    XCTFail("期望 verifyBeforeExecution 拒绝重叠清单，实际为: \(error)")
                    return
                }
            }
            XCTAssertTrue(spyProbe.probedItemIDs.isEmpty, "重叠清单在进入探针采样前必须被拒绝")
        }
    }

    private func makeCandidate(
        id: UUID = UUID(),
        volumeID: UInt64 = 16_777_220,
        fileID: UInt64,
        path: String,
        fileType: FileEntryType = .regularFile,
        logicalBytes: Int64 = 1024,
        estimatedReclaimableBytes: Int64? = nil,
        modifiedAt: Date? = Date(timeIntervalSince1970: 1_699_999_000),
        riskLevel: RiskLevel,
        ruleID: String? = "rule.test.cache",
        isSelected: Bool = false,
        isUncertaintyFlagged: Bool = false
    ) -> DeletionCandidate {
        DeletionCandidate(
            id: id,
            identity: FileIdentity(volumeID: volumeID, fileID: fileID),
            canonicalPath: path,
            fileType: fileType,
            logicalBytes: logicalBytes,
            estimatedReclaimableBytes: estimatedReclaimableBytes,
            modifiedAt: modifiedAt,
            riskLevel: riskLevel,
            ruleID: ruleID,
            isSelected: isSelected,
            isUncertaintyFlagged: isUncertaintyFlagged
        )
    }

    private func assertThrowsSpaceGuardError(
        _ expression: @autoclosure () throws -> Any,
        verify: (SpaceGuardError) -> Void
    ) {
        do {
            _ = try expression()
            XCTFail("期望抛出 SpaceGuardError，但调用成功返回")
        } catch let error as SpaceGuardError {
            verify(error)
        } catch {
            XCTFail("期望抛出 SpaceGuardError，实际抛出: \(error)")
        }
    }

    private func assertThrowsSpaceGuardErrorAsync(
        _ operation: () async throws -> Void,
        verify: (SpaceGuardError) -> Void
    ) async {
        do {
            try await operation()
            XCTFail("期望抛出 SpaceGuardError，但调用成功返回")
        } catch let error as SpaceGuardError {
            verify(error)
        } catch {
            XCTFail("期望抛出 SpaceGuardError，实际抛出: \(error)")
        }
    }
}

/// 仅用于测试的只读探针 Spy（记录调用次数，绝不触碰真实磁盘）。
private final class SpyReadOnlyProbe: ReadOnlyTargetProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedIDs: [UUID] = []
    private let handler: (OperationManifestItem) throws -> LiveTargetObservation?

    init(_ handler: @escaping (OperationManifestItem) throws -> LiveTargetObservation?) {
        self.handler = handler
    }

    var probedItemIDs: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return recordedIDs
    }

    func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        lock.lock()
        recordedIDs.append(item.id)
        lock.unlock()
        return try handler(item)
    }
}

/// 测试用可变线程安全时钟。
private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(now: Date) {
        self.current = now
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}
