import AppKit
import Darwin
import Foundation
import SpaceGuardDedupe
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class SelectedDirectoryDedupeFlowTests: XCTestCase {
    func testPickerSelectionAndDismissedOrReplacedConfirmationDoNotStartAnalysis() async throws {
        let probe = AnalysisProbe()
        let controller = SelectedDirectoryDedupeController { url in await probe.analyze(url) }
        let first = URL(fileURLWithPath: "/synthetic-dedupe-one")
        let second = URL(fileURLWithPath: "/synthetic-dedupe-two")
        controller.select(first)
        controller.requestConfirmation()
        let dismissed = try XCTUnwrap(controller.confirmation)
        controller.dismissConfirmation(dismissed)
        XCTAssertNil(controller.confirm(dismissed))
        controller.requestConfirmation()
        let replaced = try XCTUnwrap(controller.confirmation)
        controller.select(second)
        XCTAssertNil(controller.confirm(replaced))
        XCTAssertNil(controller.result)
        XCTAssertFalse(controller.isRunning)
        let none = await probe.visits
        XCTAssertTrue(none.isEmpty)

        controller.requestConfirmation()
        let approved = try XCTUnwrap(controller.confirmation)
        let run = try XCTUnwrap(controller.confirm(approved))
        XCTAssertNil(controller.confirm(approved))
        await run.value
        let visits = await probe.visits
        XCTAssertEqual(visits, [second])
        XCTAssertEqual(controller.result, .complete([["right-a", "right-b"]]))
    }

    func testConfirmedProductionPathUsesOnlyOrdinaryLocalFixtureAndRespectsBudget() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let matching = Data(repeating: 0x47, count: 16_384)
        var nonmatching = matching
        nonmatching[8_192] = 0x62
        try matching.write(to: root.appendingPathComponent("one.bin"))
        try matching.write(to: root.appendingPathComponent("two.bin"))
        try nonmatching.write(to: root.appendingPathComponent("different.bin"))
        let controller = SelectedDirectoryDedupeController()
        controller.select(root)
        XCTAssertNil(controller.result)
        XCTAssertFalse(controller.isRunning)
        controller.requestConfirmation()
        let run = try XCTUnwrap(controller.confirm(try XCTUnwrap(controller.confirmation)))
        await run.value
        guard case let .complete(groups) = controller.result else {
            return XCTFail("应完成普通目录的真实只读查重：\(String(describing: controller.result))")
        }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(groups.flatMap { $0 }), ["one.bin", "two.bin"])

        let limited = await SelectedDirectoryDedupeAnalyzer.run(root, budget: .init(logicalByteLimit: 16_384))
        XCTAssertEqual(limited, .overBudget)
        let missing = await SelectedDirectoryDedupeAnalyzer.run(root.appendingPathComponent("absent", isDirectory: true))
        XCTAssertEqual(missing, .unavailable)
        controller.leave()
        XCTAssertNil(controller.result)
        XCTAssertNil(controller.selectedDirectory)
    }

    func testDepthGapIsPartialAndCompletedEmptyIsNotPartial() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let complete = await SelectedDirectoryDedupeAnalyzer.run(root)
        XCTAssertEqual(complete, .complete([]))
        let child = (0..<17).reduce(root) { $0.appendingPathComponent("folder-\($1)", isDirectory: true) }
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data([1]).write(to: child.appendingPathComponent("deep.bin"))
        let partial = await SelectedDirectoryDedupeAnalyzer.run(root)
        XCTAssertEqual(partial, .partial([]))
        let view = SelectedDirectoryDedupeView(isEnglish: true)
        XCTAssertNotEqual(view.resultStatus(complete), view.resultStatus(partial))
    }

    func testLateAnalysisCannotPublishAfterCancelReplacementOrLeaving() async throws {
        let alternatives = [
            URL(fileURLWithPath: "/synthetic-dedupe-one"),
            URL(fileURLWithPath: "/synthetic-dedupe-two")
        ]
        for transition in 0..<3 {
            let probe = HeldAnalysis(ignoreCancellationWhileHeld: true)
            let controller = SelectedDirectoryDedupeController { url in await probe.analyze(url) }
            controller.select(alternatives[0])
            controller.requestConfirmation()
            let run = try XCTUnwrap(controller.confirm(try XCTUnwrap(controller.confirmation)))
            defer {
                probe.release()
                run.cancel()
            }
            try await probe.waitUntilStarted(timeoutSeconds: 2.0)
            switch transition {
            case 0: controller.cancel()
            case 1: controller.select(alternatives[1])
            default: controller.leave()
            }
            probe.release()
            await run.value
            XCTAssertEqual(probe.lastReturnedResult, .complete([["stale-a", "stale-b"]]))
            XCTAssertEqual(controller.result, transition == 0 ? .cancelled : nil)
            XCTAssertFalse(controller.isRunning)
        }
    }

    func testHeldAnalysisBoundedGatesCleanUpOnTimeoutPreCancelAndLateArrival() async throws {
        // 1. 未启动时短超时抛出带准确标签的超时错误，且后续 release 不崩溃
        let timedOutProbe = HeldAnalysis()
        do {
            try await timedOutProbe.waitUntilStarted(timeoutSeconds: 0.05)
            XCTFail("未启动的分析同步门应当按时超时")
        } catch let error as DedupeFlowGateTimeoutError {
            XCTAssertEqual(error.label, "dedupe.started")
        }
        timedOutProbe.release()

        // 2. 先确认任务已取消，再调用 waitUntilStarted 绝不登记 waiter 且立即抛出 CancellationError
        let preCancelProbe = HeldAnalysis()
        let entered = BoundedDedupeFlowGate(label: "dedupe.precancel.entered")
        let allowWait = BoundedDedupeFlowGate(label: "dedupe.precancel.allow")
        defer {
            entered.finish(.success(()))
            allowWait.finish(.success(()))
        }
        let preCancelTask = Task {
            entered.finish(.success(()))
            try await allowWait.wait(timeoutSeconds: 1.0, ignoreTaskCancellation: true)
            XCTAssertTrue(Task.isCancelled)
            try await preCancelProbe.waitUntilStarted(timeoutSeconds: 1.0)
        }
        defer { preCancelTask.cancel() }
        try await entered.wait(timeoutSeconds: 1.0)
        preCancelTask.cancel()
        allowWait.finish(.success(()))
        do {
            try await preCancelTask.value
            XCTFail("预先取消的等待应当抛出 CancellationError")
        } catch is CancellationError {}
        XCTAssertFalse(preCancelProbe.didRegisterStartedWaiter)

        // 3. 清理（release）先于晚到 analyze 进入：通过有界门验证立即返回而不挂起
        let releasedProbe = HeldAnalysis()
        releasedProbe.release()
        let lateDone = BoundedDedupeFlowGate(label: "dedupe.late.done")
        let lateTask = Task {
            defer { lateDone.finish(.success(())) }
            return await releasedProbe.analyze(URL(fileURLWithPath: "/synthetic-late"))
        }
        do {
            try await lateDone.wait(timeoutSeconds: 1.0)
            let outcome = await lateTask.value
            XCTAssertEqual(outcome, .cancelled)
        } catch {
            releasedProbe.release()
            lateTask.cancel()
            _ = await lateTask.value
            throw error
        }
    }

    func testReadOnlySectionMountsWithoutShowingAWindowOrSelectingDirectory() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosted = NSHostingView(rootView: SelectedDirectoryDedupeView(isEnglish: false))
        window.contentView = hosted
        window.layoutIfNeeded()
        XCTAssertTrue(hosted.window === window)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }

    private func makeFixture() throws -> URL {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appendingPathComponent("spaceguard-dedupe-145-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private actor AnalysisProbe {
        private(set) var visits: [URL] = []

        func analyze(_ url: URL) -> SelectedDirectoryDedupeResult {
            visits.append(url)
            return .complete([["right-a", "right-b"]])
        }
    }

    private struct DedupeFlowGateTimeoutError: Error, Equatable, Sendable {
        let label: String
    }

    /// 受锁单终态有界同步门：严格锁外唤醒，支持有限超时、外部取消清理与 waiter 登记观测。
    private final class BoundedDedupeFlowGate: @unchecked Sendable {
        private enum State {
            case pending
            case waiting(CheckedContinuation<Void, Error>)
            case completed(Result<Void, Error>)
        }

        let label: String
        private let lock = NSLock()
        private var state: State = .pending
        private var waiterRegistered = false

        init(label: String) {
            self.label = label
        }

        var didRegisterWaiter: Bool { lock.withLock { waiterRegistered } }

        @discardableResult
        func finish(_ result: Result<Void, Error>) -> Bool {
            let outcome: (Bool, CheckedContinuation<Void, Error>?) = lock.withLock {
                switch state {
                case .pending:
                    state = .completed(result)
                    return (true, nil)
                case let .waiting(cont):
                    state = .completed(result)
                    return (true, cont)
                case .completed:
                    return (false, nil)
                }
            }
            outcome.1?.resume(with: result)
            return outcome.0
        }

        func wait(timeoutSeconds: TimeInterval = 2.0, ignoreTaskCancellation: Bool = false) async throws {
            let timer = Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard !Task.isCancelled, let self else { return }
                self.finish(.failure(DedupeFlowGateTimeoutError(label: self.label)))
            }
            defer { timer.cancel() }

            let body: () async throws -> Void = {
                try await withCheckedThrowingContinuation { cont in
                    if !ignoreTaskCancellation, Task.isCancelled {
                        self.finish(.failure(CancellationError()))
                    }
                    let immediate: Result<Void, Error>? = self.lock.withLock {
                        switch self.state {
                        case .pending:
                            self.state = .waiting(cont)
                            self.waiterRegistered = true
                            return nil
                        case .waiting:
                            return .failure(DedupeFlowGateTimeoutError(label: "\(self.label):duplicate"))
                        case let .completed(result):
                            return result
                        }
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    }
                }
            }

            if ignoreTaskCancellation {
                try await body()
            } else {
                try await withTaskCancellationHandler {
                    try await body()
                } onCancel: {
                    self.finish(.failure(CancellationError()))
                }
            }
        }
    }

    private final class HeldAnalysis: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private var recordedResult: SelectedDirectoryDedupeResult?
        private let ignoreCancellationWhileHeld: Bool
        private let startedGate = BoundedDedupeFlowGate(label: "dedupe.started")
        private let releaseGate = BoundedDedupeFlowGate(label: "dedupe.release")

        init(ignoreCancellationWhileHeld: Bool = false) {
            self.ignoreCancellationWhileHeld = ignoreCancellationWhileHeld
        }

        var didRegisterStartedWaiter: Bool { startedGate.didRegisterWaiter }
        var lastReturnedResult: SelectedDirectoryDedupeResult? { lock.withLock { recordedResult } }

        func waitUntilStarted(timeoutSeconds: TimeInterval = 2.0) async throws {
            try await startedGate.wait(timeoutSeconds: timeoutSeconds)
        }

        func analyze(_ url: URL) async -> SelectedDirectoryDedupeResult {
            _ = url
            let alreadyReleased = lock.withLock { released }
            if alreadyReleased || (!ignoreCancellationWhileHeld && Task.isCancelled) {
                startedGate.finish(.failure(CancellationError()))
                lock.withLock { recordedResult = .cancelled }
                return .cancelled
            }
            startedGate.finish(.success(()))
            do {
                try await releaseGate.wait(
                    timeoutSeconds: 2.0,
                    ignoreTaskCancellation: ignoreCancellationWhileHeld
                )
            } catch {
                lock.withLock { recordedResult = .cancelled }
                return .cancelled
            }
            let result: SelectedDirectoryDedupeResult = .complete([["stale-a", "stale-b"]])
            lock.withLock { recordedResult = result }
            return result
        }

        func release() {
            lock.withLock { released = true }
            releaseGate.finish(.success(()))
            startedGate.finish(.failure(CancellationError()))
        }
    }
}
