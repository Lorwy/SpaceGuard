import Foundation
import XCTest
@testable import SpaceGuardCore

/// 核心值类型、风险门禁、错误域与操作清单校验测试。
final class CoreContractsTests: XCTestCase {
    func testFileIdentityAndSizeMetrics() {
        let id1 = FileIdentity(volumeID: 16777220, fileID: 123456)
        let id2 = FileIdentity(volumeID: 16777220, fileID: 123456)
        XCTAssertEqual(id1, id2)
        XCTAssertEqual(FileEntryType.allCases.count, 8)

        let zero = SizeMetrics.zero
        XCTAssertEqual(zero.logicalBytes, 0)
        XCTAssertEqual(zero.allocatedBytes, 0)
        XCTAssertEqual(zero.estimatedReclaimableBytes, 0)
        XCTAssertNil(zero.actualFreedBytes)

        let updated = zero.withActualFreedBytes(4096)
        XCTAssertNil(zero.actualFreedBytes)
        XCTAssertEqual(updated.actualFreedBytes, 4096)
    }

    func testTimestampSetKeepsFourTimestampsDistinct() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        let t4 = Date(timeIntervalSince1970: 400)

        let timestamps = TimestampSet(
            createdAt: t1,
            modifiedAt: t2,
            accessedAt: t3,
            firstSeenAt: t4
        )
        XCTAssertEqual(timestamps.createdAt, t1)
        XCTAssertEqual(timestamps.modifiedAt, t2)
        XCTAssertEqual(timestamps.accessedAt, t3)
        XCTAssertEqual(timestamps.firstSeenAt, t4)
    }

    func testRiskLevelOrderingAndPolicyFlags() {
        XCTAssertTrue(RiskLevel.r0 < .r1)
        XCTAssertTrue(RiskLevel.r1 < .r2)
        XCTAssertTrue(RiskLevel.r2 < .r3)
        XCTAssertTrue(RiskLevel.r3 < .r4)

        XCTAssertFalse(RiskLevel.r0.isDeletable)
        XCTAssertTrue(RiskLevel.r1.isDeletable)
        XCTAssertTrue(RiskLevel.r2.isDeletable)
        XCTAssertTrue(RiskLevel.r3.isDeletable)
        XCTAssertFalse(RiskLevel.r4.isDeletable)

        XCTAssertFalse(RiskLevel.r0.allowsDefaultSelection)
        XCTAssertTrue(RiskLevel.r1.allowsDefaultSelection)
        XCTAssertFalse(RiskLevel.r2.allowsDefaultSelection)
        XCTAssertFalse(RiskLevel.r3.allowsDefaultSelection)
        XCTAssertFalse(RiskLevel.r4.allowsDefaultSelection)

        XCTAssertEqual(RiskLevel.r1.elevated(to: .r3), .r3)
        XCTAssertEqual(RiskLevel.r3.elevated(to: .r1), .r3)
        XCTAssertEqual(RiskLevel.r4.elevated(to: .r0), .r4)
    }

    func testPermissionStatesAndSpaceGuardErrors() {
        XCTAssertEqual(PermissionState.allCases.count, 6)
        XCTAssertEqual(FullDiskAccessStatus.allCases.count, 3)

        let errors: [SpaceGuardError] = [
            .denylistBlocked(path: "/System", matchedRule: "/System"),
            .riskLevelBlocked(path: "/tmp/a", riskLevel: .r4),
            .toctouMismatch(path: "/tmp/b", reason: "inode changed"),
            .permissionDenied(path: "/tmp/c", errnoCode: EACCES),
            .systemCallFailed(operation: "lstat", path: "/tmp/d", errnoCode: ENOENT),
            .invalidPath(path: "", reason: "empty"),
            .restoreConflict(originalPath: "/tmp/e", trashPath: "/Users/a/.Trash/e"),
            .storageError(reason: "disk full"),
            .signatureVerificationFailed(reason: "bad sig"),
            .invalidRulePack(reason: "schema mismatch"),
            .aiProtocolError(reason: "timeout"),
            .cancelled
        ]
        for error in errors {
            XCTAssertNotNil(error.errorDescription)
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true)
        }
    }

    func testOperationManifestValidationGate() throws {
        let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
        let identity = FileIdentity(volumeID: 1, fileID: 42)

        let validManifest = OperationManifest(
            operationType: .trash,
            items: [
                OperationManifestItem(
                    identity: identity,
                    canonicalPath: "/Users/alice/Library/Caches/com.example.app",
                    fileType: .directory,
                    logicalBytes: 1024,
                    modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    riskLevel: .r1,
                    ruleID: "app-cache"
                )
            ],
            estimatedReclaimableBytes: 1024
        )
        XCTAssertNoThrow(try validManifest.validateForDeletion(denylist: denylist))

        let r0Manifest = OperationManifest(
            operationType: .cleanup,
            items: [
                OperationManifestItem(
                    identity: identity,
                    canonicalPath: "/Users/alice/Downloads/archive.zip",
                    fileType: .regularFile,
                    logicalBytes: 512,
                    riskLevel: .r0
                )
            ]
        )
        XCTAssertThrowsError(try r0Manifest.validateForDeletion(denylist: denylist)) { error in
            XCTAssertEqual(
                error as? SpaceGuardError,
                .riskLevelBlocked(path: "/Users/alice/Downloads/archive.zip", riskLevel: .r0)
            )
        }

        let r4Manifest = OperationManifest(
            operationType: .trash,
            items: [
                OperationManifestItem(
                    identity: identity,
                    canonicalPath: "/Users/alice/Downloads/file.txt",
                    fileType: .regularFile,
                    logicalBytes: 128,
                    riskLevel: .r4
                )
            ]
        )
        XCTAssertThrowsError(try r4Manifest.validateForDeletion(denylist: denylist)) { error in
            XCTAssertEqual(
                error as? SpaceGuardError,
                .riskLevelBlocked(path: "/Users/alice/Downloads/file.txt", riskLevel: .r4)
            )
        }

        let denylistManifest = OperationManifest(
            operationType: .trash,
            items: [
                OperationManifestItem(
                    identity: identity,
                    canonicalPath: "/Users/alice/.ssh/id_ed25519",
                    fileType: .regularFile,
                    logicalBytes: 256,
                    riskLevel: .r1
                )
            ]
        )
        XCTAssertThrowsError(try denylistManifest.validateForDeletion(denylist: denylist)) { error in
            XCTAssertEqual(
                error as? SpaceGuardError,
                .denylistBlocked(path: "/Users/alice/.ssh/id_ed25519", matchedRule: "~/.ssh")
            )
        }
    }
}
