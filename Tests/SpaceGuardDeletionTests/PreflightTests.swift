import Foundation
import XCTest
@testable import SpaceGuardCore
@testable import SpaceGuardDeletion

/// 不可变清单构建、分层风险确认授权与只读执行前校验单元测试（纯合成夹具，零磁盘副作用）。
final class PreflightTests: XCTestCase {
    private let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 1. 候选转换与不可变清单构建

    func testUnselectedAndUncertainCandidatesExcludedFromManifest() throws {
        let selectedR1 = makeCandidate(
            id: UUID(),
            fileID: 101,
            path: "/Users/alice/Library/Caches/com.example.app/cache.bin",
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
        // 不确定项默认不选，且即使标记为不确定也不应静默进入清单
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
        XCTAssertEqual(manifest.estimatedReclaimableBytes, selectedR1.logicalBytes)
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

        // 受保护子树相交：`/private` 是 `/private/etc` 的祖先目录，目录删除必须被阻断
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

        // 微信聊天数据库路径阻断
        let wechatMessage = makeCandidate(
            fileID: 204,
            path: "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4/user/Message/msg.db",
            riskLevel: .r2,
            isSelected: true
        )
        assertThrowsSpaceGuardError(
            try ManifestBuilder.build(from: [wechatMessage], denylist: denylist)
        ) { error in
            guard case .denylistBlocked = error else {
                XCTFail("期望抛出 denylistBlocked，实际为: \(error)")
                return
            }
        }

        // 重复 ID 拒绝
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

        // 重复 FileIdentity 拒绝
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

    // MARK: - 2. 分层风险确认与授权绑定

    func testRiskConfirmationTieredGatesForR1R2R3() throws {
        // R1 仅需常规确认
        let r1Item = makeCandidate(
            fileID: 301,
            path: "/Users/alice/Library/Caches/r1.cache",
            riskLevel: .r1,
            isSelected: true
        )
        let r1Manifest = try ManifestBuilder.build(from: [r1Item], denylist: denylist, createdAt: baseDate)
        let r1Auth = try DeletionAuthorization.authorize(
            manifest: r1Manifest,
            confirmation: RiskConfirmation(manifest: r1Manifest, standardConfirmed: true),
            now: baseDate,
            denylist: denylist
        )
        XCTAssertEqual(r1Auth.authorizedItemIDs, [r1Item.id])

        // R2 缺少 r2Confirmed 必须拒绝
        let r2Item = makeCandidate(
            fileID: 302,
            path: "/Users/alice/Downloads/installer.dmg",
            riskLevel: .r2,
            isSelected: true
        )
        let r2Manifest = try ManifestBuilder.build(from: [r2Item], denylist: denylist, createdAt: baseDate)
        assertThrowsSpaceGuardError(
            try DeletionAuthorization.authorize(
                manifest: r2Manifest,
                confirmation: RiskConfirmation(manifest: r2Manifest, standardConfirmed: true, r2Confirmed: false),
                now: baseDate,
                denylist: denylist
            )
        ) { error in
            guard case .riskLevelBlocked(_, .r2) = error else {
                XCTFail("期望 R2 未确认被阻断，实际为: \(error)")
                return
            }
        }

        // R2 显式确认后成功签发
        _ = try DeletionAuthorization.authorize(
            manifest: r2Manifest,
            confirmation: RiskConfirmation(manifest: r2Manifest, standardConfirmed: true, r2Confirmed: true),
            now: baseDate,
            denylist: denylist
        )

        // R3 缺少额外二次确认、原因或数量不匹配均拒绝
        let r3Item = makeCandidate(
            fileID: 303,
            path: "/Users/alice/Library/Developer/Xcode/Archives/OldArchive.xcarchive",
            fileType: .directory,
            riskLevel: .r3,
            isSelected: true
        )
        let r3Manifest = try ManifestBuilder.build(from: [r3Item], denylist: denylist, createdAt: baseDate)

        // 缺少 r3ExtraConfirmed
        assertThrowsSpaceGuardError(
            try DeletionAuthorization.authorize(
                manifest: r3Manifest,
                confirmation: RiskConfirmation(
                    manifest: r3Manifest,
                    standardConfirmed: true,
                    r2Confirmed: true,
                    r3ExtraConfirmed: false,
                    r3ConfirmationReason: "确认清理旧归档",
                    r3ConfirmedItemCount: 1
                ),
                now: baseDate,
                denylist: denylist
            )
        ) { error in
            guard case .riskLevelBlocked(_, .r3) = error else {
                XCTFail("期望 R3 缺少额外确认被阻断，实际为: \(error)")
                return
            }
        }

        // 计数不匹配
        assertThrowsSpaceGuardError(
            try DeletionAuthorization.authorize(
                manifest: r3Manifest,
                confirmation: RiskConfirmation(
                    manifest: r3Manifest,
                    standardConfirmed: true,
                    r2Confirmed: true,
                    r3ExtraConfirmed: true,
                    r3ConfirmationReason: "确认清理旧归档",
                    r3ConfirmedItemCount: 2
                ),
                now: baseDate,
                denylist: denylist
            )
        ) { error in
            guard case .riskLevelBlocked(_, .r3) = error else {
                XCTFail("期望 R3 计数不匹配被阻断，实际为: \(error)")
                return
            }
        }

        // 完整 R3 二次确认通过
        let r3Auth = try DeletionAuthorization.authorize(
            manifest: r3Manifest,
            confirmation: RiskConfirmation(
                manifest: r3Manifest,
                standardConfirmed: true,
                r2Confirmed: true,
                r3ExtraConfirmed: true,
                r3ConfirmationReason: "已确认该归档无需保留",
                r3ConfirmedItemCount: 1
            ),
            now: baseDate,
            denylist: denylist
        )
        XCTAssertEqual(r3Auth.authorizedItemIDs, [r3Item.id])
    }

    func testAuthorizationBindingAndInvalidationOnManifestChange() throws {
        let item1 = makeCandidate(
            fileID: 401,
            path: "/Users/alice/Library/Caches/item1.bin",
            logicalBytes: 1024,
            riskLevel: .r1,
            isSelected: true
        )
        let manifestV1 = try ManifestBuilder.build(from: [item1], denylist: denylist, createdAt: baseDate)
        let authV1 = try DeletionAuthorization.authorize(
            manifest: manifestV1,
            confirmation: RiskConfirmation(manifest: manifestV1, standardConfirmed: true),
            now: baseDate,
            denylist: denylist
        )

        // 未在清单中的条目 ID 拒绝
        let unregisteredID = UUID()
        assertThrowsSpaceGuardError(
            try authV1.validate(for: unregisteredID, in: manifestV1, now: baseDate)
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望未登记条目抛出 toctouMismatch，实际为: \(error)")
                return
            }
        }

        // 清单内容发生变化（哪怕复用相同 manifest ID，只要条目大小或列表改变，指纹即变化），旧授权自动失效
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
            estimatedReclaimableBytes: 2048
        )
        XCTAssertNotEqual(manifestV1.fingerprint, manifestV2SameID.fingerprint)

        assertThrowsSpaceGuardError(
            try authV1.validate(for: item1.id, in: manifestV2SameID, now: baseDate)
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望清单变更后旧授权失效，实际为: \(error)")
                return
            }
        }
    }

    func testAuthorizationRejectsExpirationAndRevocation() throws {
        let item = makeCandidate(
            fileID: 501,
            path: "/Users/alice/Library/Caches/expire.bin",
            riskLevel: .r1,
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(from: [item], denylist: denylist, createdAt: baseDate)
        let auth = try DeletionAuthorization.authorize(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, standardConfirmed: true),
            now: baseDate,
            ttl: 60,
            denylist: denylist
        )

        // 有效期临界点（now == expiresAt）拒绝
        assertThrowsSpaceGuardError(
            try auth.validate(for: item.id, in: manifest, now: baseDate.addingTimeInterval(60))
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望过期授权抛出 toctouMismatch，实际为: \(error)")
                return
            }
        }

        // 取消后的授权立即拒绝
        let revokedAuth = auth.revoked(at: baseDate.addingTimeInterval(5), reason: "用户中止")
        assertThrowsSpaceGuardError(
            try revokedAuth.validate(for: item.id, in: manifest, now: baseDate.addingTimeInterval(10))
        ) { error in
            guard case .cancelled = error else {
                XCTFail("期望已取消授权抛出 cancelled，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 3. 静态预检与只读执行前校验

    func testStaticPreflightDetectsDuplicateIdentity() throws {
        let verifier = PreflightVerifier()
        let sharedIdentity = FileIdentity(volumeID: 1, fileID: 601)
        let itemA = OperationManifestItem(
            id: UUID(),
            identity: sharedIdentity,
            canonicalPath: "/Users/alice/Library/Caches/a.bin",
            fileType: .regularFile,
            logicalBytes: 100,
            riskLevel: .r1
        )
        let itemB = OperationManifestItem(
            id: UUID(),
            identity: sharedIdentity,
            canonicalPath: "/Users/alice/Library/Caches/b.bin",
            fileType: .regularFile,
            logicalBytes: 100,
            riskLevel: .r1
        )
        let manualManifest = OperationManifest(operationType: .cleanup, items: [itemA, itemB])

        assertThrowsSpaceGuardError(
            try verifier.staticPreflight(manifest: manualManifest, denylist: denylist)
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望静态预检拒绝重复身份，实际为: \(error)")
                return
            }
        }
    }

    func testVerifyBeforeExecutionRejectsTOCTOUDriftsAndUnconfirmedPaths() throws {
        let verifier = PreflightVerifier()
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
        let auth = try DeletionAuthorization.authorize(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, standardConfirmed: true),
            now: baseDate,
            denylist: denylist
        )

        // 场景 A：观测缺失（无法确认真实路径/身份）
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: nil,
                    observedIdentity: candidate.identity,
                    observedFileType: .regularFile
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望 resolvedPath 缺失被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 B：卷或 inode 漂移
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: candidate.canonicalPath,
                    observedIdentity: FileIdentity(volumeID: 1, fileID: 9999),
                    observedFileType: .regularFile
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望 inode 漂移被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 C：文件类型变化（普通文件被替换为符号链接）
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: candidate.canonicalPath,
                    observedIdentity: candidate.identity,
                    observedFileType: .symbolicLink
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望类型变更被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 D：resolvedPath 指向受保护路径（符号链接逃逸防线）
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: "/Users/alice/.ssh/id_ed25519",
                    observedIdentity: candidate.identity,
                    observedFileType: .regularFile
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .denylistBlocked = error else {
                XCTFail("期望符号链接逃逸到 Denylist 路径被阻断，实际为: \(error)")
                return
            }
        }

        // 场景 E：logicalBytes 发生漂移
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: candidate.canonicalPath,
                    observedIdentity: candidate.identity,
                    observedFileType: .regularFile,
                    observedLogicalBytes: 8192,
                    observedModifiedAt: mtime
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望大小漂移被拒绝，实际为: \(error)")
                return
            }
        }

        // 场景 F：modifiedAt 发生漂移
        assertThrowsSpaceGuardError(
            try verifier.verifyBeforeExecution(
                manifest: manifest,
                authorization: auth,
                itemID: candidate.id,
                liveObservation: LiveTargetObservation(
                    resolvedPath: candidate.canonicalPath,
                    observedIdentity: candidate.identity,
                    observedFileType: .regularFile,
                    observedLogicalBytes: 4096,
                    observedModifiedAt: mtime.addingTimeInterval(10)
                ),
                denylist: denylist,
                now: baseDate
            )
        ) { error in
            guard case .toctouMismatch = error else {
                XCTFail("期望修改时间漂移被拒绝，实际为: \(error)")
                return
            }
        }
    }

    func testVerifyBeforeExecutionSucceedsWithZeroSideEffects() throws {
        let verifier = PreflightVerifier()
        let mtime = baseDate.addingTimeInterval(-120)
        let candidate = makeCandidate(
            fileID: 801,
            path: "/Users/alice/Library/Caches/clean.log",
            fileType: .regularFile,
            logicalBytes: 512,
            modifiedAt: mtime,
            riskLevel: .r1,
            isSelected: true
        )

        let manifest = try ManifestBuilder.build(from: [candidate], denylist: denylist, createdAt: baseDate)
        let report = try verifier.staticPreflight(manifest: manifest, denylist: denylist)
        XCTAssertEqual(report.validatedItemCount, 1)
        XCTAssertEqual(report.highestRiskLevel, .r1)

        let auth = try DeletionAuthorization.authorize(
            manifest: manifest,
            confirmation: RiskConfirmation(manifest: manifest, standardConfirmed: true),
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

        let permit = try verifier.verifyBeforeExecution(
            manifest: manifest,
            authorization: auth,
            itemID: candidate.id,
            probe: spyProbe,
            denylist: denylist,
            now: baseDate.addingTimeInterval(1)
        )

        XCTAssertEqual(spyProbe.probedItemIDs, [candidate.id])
        XCTAssertEqual(permit.manifestID, manifest.id)
        XCTAssertEqual(permit.manifestFingerprint, manifest.fingerprint)
        XCTAssertEqual(permit.authorizationID, auth.id)
        XCTAssertEqual(permit.itemID, candidate.id)
        XCTAssertEqual(permit.resolvedPath, candidate.canonicalPath)
        XCTAssertEqual(permit.identity, candidate.identity)
        XCTAssertEqual(permit.fileType, .regularFile)
    }

    // MARK: - 合成夹具辅助

    private func makeCandidate(
        id: UUID = UUID(),
        volumeID: UInt64 = 16_777_220,
        fileID: UInt64,
        path: String,
        fileType: FileEntryType = .regularFile,
        logicalBytes: Int64 = 1024,
        modifiedAt: Date? = nil,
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
