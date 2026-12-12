import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardUninstaller
import XCTest

/// 只使用纯值快照和记录调用次数的闭包，不创建目录、启动应用或调用系统废纸篓。
@MainActor
final class SingleAppUninstallIntentTests: XCTestCase {
    private typealias Intent = SingleAppUninstallIntent

    @MainActor
    private final class Fixture {
        let denylist = HardcodedDenylist(homeDirectory: "/Synthetic/Home")
        var time = ContinuousClock.now
        var generation = UUID()
        var path = "/Synthetic/Editor.app"
        var bundle = "com.example.editor"
        var appID: UInt64 = 10
        var parent = FileIdentity(volumeID: 1, fileID: 9)
        var leaf = "Editor.app"
        var eligibility = Intent.Eligibility.eligible
        var hasObservation = true
        var hasTargetIdentity = true
        var manifestID = UUID()
        let itemID = UUID()
        var createdAt = Date(timeIntervalSinceReferenceDate: 1_000)
        var operation = OperationType.uninstall
        var risk = RiskLevel.r3
        var extra = false
        var targetOverride: ConfirmedTargetSnapshot?
        var unavailable = false
        var reads = 0
        var submissions: [Intent.Input] = []
        var outcome = Intent.Outcome.movedToSystemTrash
        var inFlight: (@MainActor () async throws -> Void)?

        var input: Intent.Input {
            let identity = FileIdentity(volumeID: 1, fileID: appID)
            let key = AppInstallationKey(installation: identity, bundleID: bundle)
            let target = targetOverride ?? ConfirmedTargetSnapshot(
                resolvedPath: path, observedIdentity: hasTargetIdentity ? identity : nil, observedFileType: .directory
            )
            var items = [OperationManifestItem(
                id: itemID, identity: identity, canonicalPath: path, fileType: .directory,
                logicalBytes: 10, riskLevel: risk
            )]
            if extra {
                items.append(.init(
                    identity: .init(volumeID: 1, fileID: 20), canonicalPath: "/Synthetic/Cache",
                    fileType: .directory, logicalBytes: 5, riskLevel: .r2
                ))
            }
            return Intent.Input(
                selected: .init(generation: generation, path: path, installation: key),
                observation: hasObservation ? .init(
                    installation: key, originalParent: parent, leaf: leaf, target: target, eligibility: eligibility
                ) : nil,
                manifest: .init(id: manifestID, createdAt: createdAt, operationType: operation, items: items)
            )
        }

        func makeIntent() -> Intent {
            Intent(denylist: denylist, now: { self.time }, observe: {
                self.reads += 1
                return self.unavailable ? nil : self.input
            }, submitToSystemTrash: { submitted in
                self.submissions.append(submitted)
                let callback = self.inFlight
                self.inFlight = nil
                try await callback?()
                return self.outcome
            })
        }
    }

    func testExplicitSecondConfirmationConsumesExactlyOnceEvenDuringSuspension() async throws {
        let fixture = Fixture()
        let intent = fixture.makeIntent()
        XCTAssertEqual(fixture.reads, 0)
        let prompt = try XCTUnwrap(intent.requestUninstall())
        XCTAssertEqual(prompt.path, fixture.path)
        XCTAssertEqual(prompt.bundleID, fixture.bundle)
        XCTAssertTrue(prompt.warning(isEnglish: false).contains("移入系统废纸篓"))
        XCTAssertTrue(prompt.warning(isEnglish: true).contains("not permanent deletion"))
        XCTAssertTrue(prompt.warning(isEnglish: true).contains("cannot undo"))
        XCTAssertNil(intent.requestUninstall())
        XCTAssertTrue(fixture.submissions.isEmpty)
        fixture.inFlight = {
            XCTAssertEqual(intent.phase, .submitting)
            await Task.yield()
            await intent.confirmMoveToSystemTrash(prompt)
            intent.cancel(prompt)
            intent.invalidate()
            XCTAssertEqual(intent.phase, .submitting)
        }
        await intent.confirmMoveToSystemTrash(prompt)
        await intent.confirmMoveToSystemTrash(prompt)
        XCTAssertEqual(fixture.reads, 2)
        XCTAssertEqual(fixture.submissions, [fixture.input])
        XCTAssertEqual(intent.phase, .finished(.movedToSystemTrash))
        XCTAssertNil(intent.requestUninstall())
    }

    func testMissingBoundaryAndMissingOrProtectedEvidenceDoNotOfferConfirmation() {
        let fixture = Fixture()
        let unsupported = Intent(denylist: fixture.denylist, observe: {
            XCTFail("缺注入边界时不应读取观察")
            return nil
        })
        XCTAssertNil(unsupported.requestUninstall())
        XCTAssertEqual(unsupported.phase, .finished(.notExecuted))

        let invalid: [(String, (Fixture) -> Void)] = [
            ("缺当前观察", { $0.hasObservation = false }),
            ("缺目标身份", { $0.hasTargetIdentity = false }),
            ("缺安装身份", { $0.appID = 0 }),
            ("缺父身份", { $0.parent = .init(volumeID: 1, fileID: 0) }),
            ("归属未定", { $0.eligibility = .unknown }),
            ("共享", { $0.eligibility = .shared }),
            ("受保护", { $0.eligibility = .protected }),
            ("受保护路径", { $0.path = "/System/Editor.app" }),
            ("只读等级", { $0.risk = .r0 }),
            ("受保护等级", { $0.risk = .r4 }),
            ("未声明高影响", { $0.risk = .r1 }),
            ("非卸载清单", { $0.operation = .cleanup }),
            ("附加缓存", { $0.extra = true }),
            ("末段不符", { $0.leaf = "Other.app" }),
            ("非 App", { $0.path = "/Synthetic/Editor"; $0.leaf = "Editor" }),
            ("非目录", { item in
                item.targetOverride = .init(
                    resolvedPath: item.path, observedIdentity: .init(volumeID: 1, fileID: item.appID),
                    observedFileType: .regularFile
                )
            })
        ]
        for (name, change) in invalid {
            let item = Fixture()
            change(item)
            let intent = item.makeIntent()
            XCTAssertNil(intent.requestUninstall(), name)
            XCTAssertEqual(intent.phase, .finished(.notExecuted), name)
            XCTAssertTrue(item.submissions.isEmpty, name)
        }
    }

    func testCurrentObservationAndSingleItemManifestMustStillMatch() async throws {
        let changes: [(String, (Fixture) -> Void)] = [
            ("重选相同路径", { $0.generation = UUID() }),
            ("另一位置同名", { $0.path = "/Synthetic/Other/Editor.app" }),
            ("同标识另一副本", { $0.appID += 1 }),
            ("安装标识改变", { $0.bundle = "com.example.new" }),
            ("父目录更换", { $0.parent = .init(volumeID: 1, fileID: 70) }),
            ("当前观察缺失", { $0.unavailable = true }),
            ("新增保护", { $0.eligibility = .protected }),
            ("额外残留", { $0.extra = true }),
            ("清单更换", { $0.manifestID = UUID() }),
            ("同标识清单重建", { $0.createdAt.addTimeInterval(1) }),
            ("确认已过期", { $0.time = $0.time.advanced(by: .seconds(60)) })
        ]
        for (name, change) in changes {
            let fixture = Fixture()
            let intent = fixture.makeIntent()
            let confirmation = try XCTUnwrap(intent.requestUninstall(), name)
            change(fixture)
            await intent.confirmMoveToSystemTrash(confirmation)
            XCTAssertEqual(intent.phase, .finished(.notExecuted), name)
            XCTAssertTrue(fixture.submissions.isEmpty, name)
        }
    }

    func testCancelLeaveAndForeignConfirmationCannotConsumeNewSession() async throws {
        let fixture = Fixture()
        let old = fixture.makeIntent()
        let previous = try XCTUnwrap(old.requestUninstall())
        old.cancel(previous)
        await old.confirmMoveToSystemTrash(previous)
        XCTAssertEqual(old.phase, .finished(.notExecuted))

        let current = fixture.makeIntent()
        let prompt = try XCTUnwrap(current.requestUninstall())
        await current.confirmMoveToSystemTrash(previous)
        current.cancel(previous)
        XCTAssertEqual(current.phase, .awaiting(prompt))
        current.invalidate()
        await current.confirmMoveToSystemTrash(prompt)
        XCTAssertEqual(current.phase, .finished(.notExecuted))
        XCTAssertTrue(fixture.submissions.isEmpty)
    }

    func testCancellationBeforeBoundaryIsNotExecuted() async throws {
        let fixture = Fixture()
        let intent = fixture.makeIntent()
        let prompt = try XCTUnwrap(intent.requestUninstall())
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await intent.confirmMoveToSystemTrash(prompt)
        }
        await task.value
        XCTAssertEqual(intent.phase, .finished(.notExecuted))
        XCTAssertTrue(fixture.submissions.isEmpty)
    }

    func testUncertainSubmissionIsNeverSuccessOrAutomaticRetry() async throws {
        for (reported, throwsAfterSubmission) in [
            (Intent.Outcome.notExecuted, false), (.unknown, false), (.movedToSystemTrash, true)
        ] {
            let fixture = Fixture()
            fixture.outcome = reported
            if throwsAfterSubmission { fixture.inFlight = { throw CancellationError() } }
            let intent = fixture.makeIntent()
            let prompt = try XCTUnwrap(intent.requestUninstall())
            await intent.confirmMoveToSystemTrash(prompt)
            intent.invalidate()
            await intent.confirmMoveToSystemTrash(prompt)
            XCTAssertNil(intent.requestUninstall())
            XCTAssertEqual(intent.phase, .finished(throwsAfterSubmission ? .unknown : reported))
            XCTAssertEqual(fixture.submissions.count, 1)
        }
    }
}
