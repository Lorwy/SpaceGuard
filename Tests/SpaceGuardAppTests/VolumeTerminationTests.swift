import AppKit
import XCTest
@testable import SpaceGuardApp

@MainActor
final class VolumeTerminationTests: XCTestCase {
    private func wait(_ ready: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard ContinuousClock.now < end else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testIdleExitDoesNotCreateHistoryOrWaitForTimeout() async throws {
        let absent = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let session = VolumeGrowthSession(support: absent)
        let coordinator = VolumeTerminationCoordinator()
        var results: [VolumeTerminationCoordinator.Outcome] = []
        let action = coordinator.begin(stop: session.stop, close: session.closeHistory) { results.append($0) }
        XCTAssertEqual(action, .terminateLater)
        XCTAssertTrue(results.isEmpty)
        try await wait { !results.isEmpty }
        XCTAssertEqual(results, [.finished])
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
    }

    func testRepeatedQuitStopsOnceAndWaitsForInFlightClose() async throws {
        let coordinator = VolumeTerminationCoordinator()
        var events: [String] = []
        var pending: CheckedContinuation<Void, Never>?
        func quit() -> NSApplication.TerminateReply {
            coordinator.begin(stop: { events.append("stop") }, close: {
                events.append("close")
                await withCheckedContinuation { pending = $0 }
            }, reply: { status in
                XCTAssertEqual(status, .finished)
                events.append("reply")
            })
        }
        XCTAssertEqual(quit(), .terminateLater)
        XCTAssertEqual(quit(), .terminateLater)
        try await wait { pending != nil }
        XCTAssertEqual(events, ["stop", "close"])
        XCTAssertEqual(quit(), .terminateLater)
        pending?.resume()
        try await wait { events.count == 3 }
        XCTAssertEqual(quit(), .terminateNow)
        XCTAssertEqual(events, ["stop", "close", "reply"])
    }

    func testCloseCancellationOrFailureNeverClaimsSuccess() async throws {
        for error: any Error in [CancellationError(), CocoaError(.fileWriteUnknown)] {
            let coordinator = VolumeTerminationCoordinator()
            var results: [VolumeTerminationCoordinator.Outcome] = []
            let decision = coordinator.begin(stop: {}, close: { throw error }) { results.append($0) }
            XCTAssertEqual(decision, .terminateLater)
            try await wait { !results.isEmpty }
            XCTAssertEqual(results, [.failed])
        }
    }

    func testTimeoutReleasesQuitAndLateCloseCannotReplyTwice() async throws {
        let coordinator = VolumeTerminationCoordinator()
        var pending: CheckedContinuation<Void, Never>?
        var finished = false
        var results: [VolumeTerminationCoordinator.Outcome] = []
        let decision = coordinator.begin(limit: .milliseconds(20), stop: {}, close: {
            await withCheckedContinuation { pending = $0 }
            finished = true
        }, reply: { results.append($0) })
        XCTAssertEqual(decision, .terminateLater)
        try await wait { pending != nil && !results.isEmpty }
        XCTAssertEqual(results, [.timedOut])
        pending?.resume()
        try await wait { finished }
        XCTAssertEqual(results, [.timedOut])
    }
}
