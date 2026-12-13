import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardApp
import XCTest

final class UninstallAccessDiagnosisTests: XCTestCase {
    private typealias Diagnosis = UninstallAccessDiagnosis

    func testSameErrnoRequiresAnExactOperationContext() {
        let error = SpaceGuardError.permissionDenied(path: "private-path", errnoCode: EPERM)
        XCTAssertEqual(Diagnosis.readFailure(.applications, error: error), .readDenied(.applications))
        XCTAssertEqual(Diagnosis.readFailure(.cache, error: error), .readDenied(.cache))
        XCTAssertEqual(Diagnosis.preflightFailure(error), .preflightUnverified)
        XCTAssertNil(Diagnosis.preflightFailure(error).settings)
        XCTAssertEqual(Diagnosis.parentAccessFailure(errnoCode: EPERM), .parentNotWritable)
        XCTAssertEqual(Diagnosis.trashFailure(error), .trashAccessDenied)
        XCTAssertEqual(Diagnosis.trashFailure(error).settings, .appManagement)
    }

    func testMismatchedDomainDirectionAndUnconfirmedMoveDoNotGuessPermissions() {
        let other = NSError(domain: "not.posix", code: Int(EACCES))
        let denied = SpaceGuardError.systemCallFailed(operation: "open", path: "private-path", errnoCode: EACCES)
        XCTAssertEqual(Diagnosis.readFailure(.applications, error: denied).settings, .privacyAndSecurity)
        XCTAssertEqual(Diagnosis.readFailure(.cache, error: other), .readUnverified(.cache))
        XCTAssertEqual(Diagnosis.trashFailure(other), .trashUnconfirmed)
        XCTAssertEqual(Diagnosis.trashFailure(CocoaError(.fileReadNoPermission)), .trashUnconfirmed)
        XCTAssertEqual(Diagnosis.trashFailure(CocoaError(.fileWriteNoPermission)), .trashAccessDenied)
        XCTAssertEqual(Diagnosis.readFailure(.cache, error: CocoaError(.fileReadNoPermission)), .readDenied(.cache))
        XCTAssertEqual(Diagnosis.readFailure(.applications, error: CocoaError(.fileWriteNoPermission)), .readUnverified(.applications))
        XCTAssertEqual(Diagnosis.trashFailure(SpaceGuardError.storageError(reason: "EPERM")), .trashUnconfirmed)
        XCTAssertNil(Diagnosis.trashUnconfirmed.settings)
    }

    func testIdentityAndReadOnlyVolumeDoNotRequestSystemPermissions() {
        let changed = SpaceGuardError.toctouMismatch(path: "private-path", reason: "private-reason")
        XCTAssertEqual(Diagnosis.preflightFailure(changed), .installationChanged)
        XCTAssertEqual(Diagnosis.parentAccessFailure(errnoCode: EROFS), .readOnlyVolume)
        XCTAssertEqual(Diagnosis.parentAccessFailure(errnoCode: ENOENT), .preflightUnverified)
        for diagnosis in [Diagnosis.installationChanged, .parentNotWritable, .readOnlyVolume] {
            XCTAssertNil(diagnosis.settings)
        }
    }

    func testOwnTemporaryFolderFailsWriteCheckWithoutImplyingAppManagement() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer { try? manager.removeItem(at: folder) }
        let result = access(folder.path, W_OK | X_OK)
        let code = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(code, EACCES)
        XCTAssertEqual(Diagnosis.parentAccessFailure(errnoCode: code), .parentNotWritable)
        XCTAssertNil(Diagnosis.parentAccessFailure(errnoCode: code).settings)
        XCTAssertEqual(access(folder.path, R_OK | X_OK), 0)
    }

    func testBilingualGuidanceIsRedactedAndNeverSuggestsBlanketAccess() {
        let diagnoses: [Diagnosis] = [
            .readDenied(.applications), .readDenied(.cache), .readUnverified(.applications),
            .readUnverified(.cache), .installationChanged, .parentNotWritable, .readOnlyVolume,
            .preflightUnverified, .trashAccessDenied, .trashUnconfirmed
        ]
        for language in [true, false] {
            let labels = diagnoses.map { $0.message(isEnglish: language) }
            XCTAssertEqual(Set(labels).count, diagnoses.count)
            for label in labels {
                XCTAssertFalse(label.isEmpty)
                XCTAssertFalse(label.contains("private-path"))
                XCTAssertFalse(label.contains("Full Disk Access"))
                XCTAssertFalse(label.contains("完全磁盘访问"))
            }
            for outcome in [Diagnosis.trashAccessDenied, .trashUnconfirmed] {
                XCTAssertTrue(outcome.message(isEnglish: language).contains(language ? "not be retried" : "不会自动重试"))
            }
        }
    }
}
