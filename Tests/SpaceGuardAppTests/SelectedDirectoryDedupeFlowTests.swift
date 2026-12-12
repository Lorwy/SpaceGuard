import AppKit
import Darwin
import Foundation
import SpaceGuardCore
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
        try FileManager.default.linkItem(
            at: root.appendingPathComponent("one.bin"), to: root.appendingPathComponent("one-alias.bin")
        )
        try nonmatching.write(to: root.appendingPathComponent("different.bin"))
        let controller = SelectedDirectoryDedupeController()
        controller.select(root)
        XCTAssertNil(controller.result)
        XCTAssertFalse(controller.isRunning)
        controller.requestConfirmation()
        let run = try XCTUnwrap(controller.confirm(try XCTUnwrap(controller.confirmation)))
        await run.value
        guard case let .completeWithPhysicalCopies(groups) = controller.result else {
            return XCTFail("应完成普通目录查重并保留物理副本：\(String(describing: controller.result))")
        }
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(controller.result?.groups.flatMap { $0 } ?? []), ["one.bin", "one-alias.bin", "two.bin"])
        XCTAssertEqual(Set(group.copies.map { Set($0.aliases) }), Set([["one.bin", "one-alias.bin"], ["two.bin"]]))
        XCTAssertEqual(controller.retainedCount(in: group), 2)
        XCTAssertTrue(group.copies.allSatisfy { controller.isRetained($0.id, in: group.id) })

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

    func testProjectionKeepsIncompleteGroupsReadOnlyAndAliasesDoNotCountAsCopies() throws {
        let source = duplicateGroupFixture()
        let root = Array("/Synthetic/Root/".utf8)
        let verified = try XCTUnwrap(SelectedDirectoryDedupeAnalyzer.project(
            [source], prefix: root, volume: 1, allowsPreview: true
        ))
        guard case let .completeWithPhysicalCopies(groups) = verified else {
            return XCTFail("完整的同卷物理副本应提供预览")
        }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.copies.map(\.aliases), [["a", "a-alias"], ["b"]])
        XCTAssertEqual(verified.groups, [["a", "a-alias", "b"]])

        let onlyOneCopy = DuplicateGroup(
            sha256Hex: source.sha256Hex, logicalBytes: source.logicalBytes, clusters: Array(source.clusters.prefix(1)),
            observedDuplicateAllocatedBytes: 0, estimatedReclaimableBytes: nil
        )
        XCTAssertEqual(SelectedDirectoryDedupeAnalyzer.project(
            [onlyOneCopy], prefix: root, volume: 1, allowsPreview: true
        ), .complete([["a", "a-alias"]]))
        XCTAssertEqual(SelectedDirectoryDedupeAnalyzer.project(
            [source], prefix: root, volume: 1, allowsPreview: false
        ), .partial([["a", "a-alias", "b"]]))
        let unverifiedCopy = HardLinkCluster(
            identity: FileIdentity(volumeID: 1, fileID: 3), paths: ["/Synthetic/Root/c"],
            resolvedPaths: [], logicalBytes: 1, allocatedBytes: 1, modifiedAt: nil
        )
        let missingProof = DuplicateGroup(
            sha256Hex: source.sha256Hex, logicalBytes: source.logicalBytes,
            clusters: source.clusters + [unverifiedCopy],
            observedDuplicateAllocatedBytes: 0, estimatedReclaimableBytes: nil
        )
        XCTAssertEqual(SelectedDirectoryDedupeAnalyzer.project(
            [missingProof], prefix: root, volume: 1, allowsPreview: true
        ), .complete([["a", "a-alias", "b", "c"]]))
    }

    func testProductionRetentionControlsClickOffscreenAndKeepOnePhysicalCopy() async throws {
        _ = NSApplication.shared
        let full = try XCTUnwrap(SelectedDirectoryDedupeAnalyzer.project(
            [duplicateGroupFixture()], prefix: Array("/Synthetic/Root/".utf8), volume: 1, allowsPreview: true
        ))
        guard case let .completeWithPhysicalCopies(groups) = full else { return XCTFail("预览夹具应有物理副本") }
        let group = try XCTUnwrap(groups.first)
        let first = try XCTUnwrap(group.copies.first)
        let second = try XCTUnwrap(group.copies.last)
        let original = URL(fileURLWithPath: "/Synthetic/Root", isDirectory: true)
        let fallback = URL(fileURLWithPath: "/Synthetic/Partial", isDirectory: true)
        let controller = SelectedDirectoryDedupeController { url in url == original ? full : .partial(full.groups) }
        controller.select(original)
        try await confirm(controller)
        let oldRevision = try XCTUnwrap(controller.retentionRevision)

        let view = SelectedDirectoryDedupeView(isEnglish: true, controller: controller)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 630),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        await updateOffscreenLayout(host, until: {
            self.retentionButton(in: host, identifier: view.retentionControlID(second.id)) != nil
        })
        let firstButton = try XCTUnwrap(retentionButton(in: host, identifier: view.retentionControlID(first.id)))
        let secondButton = try XCTUnwrap(retentionButton(in: host, identifier: view.retentionControlID(second.id)))
        XCTAssertEqual(firstButton.title, "Keep physical copy 1")
        XCTAssertEqual(secondButton.title, "Keep physical copy 2")
        XCTAssertEqual(firstButton.state, .on)
        XCTAssertEqual(secondButton.state, .on)
        XCTAssertTrue(firstButton.isEnabled)
        XCTAssertTrue(secondButton.isEnabled)

        // 直接触发正式页面原生复选框的目标/动作，而非调用另一个组件或在宿主桌面点按。
        firstButton.performClick(nil)
        XCTAssertFalse(controller.isRetained(first.id, in: group.id))
        XCTAssertEqual(controller.retainedCount(in: group), 1)
        await updateOffscreenLayout(host, until: { !secondButton.isEnabled })
        XCTAssertFalse(secondButton.isEnabled)
        secondButton.performClick(nil)
        XCTAssertTrue(controller.isRetained(second.id, in: group.id))
        XCTAssertEqual(controller.retainedCount(in: group), 1)
        controller.setRetained(false, copyID: second.id, groupID: group.id, revision: oldRevision)
        XCTAssertTrue(controller.isRetained(second.id, in: group.id), "Controller 也必须拒绝取消最后一份")

        controller.requestConfirmation()
        XCTAssertNil(controller.retentionRevision)
        let next = try XCTUnwrap(controller.confirm(try XCTUnwrap(controller.confirmation)))
        XCTAssertEqual(controller.retainedCount(in: group), 2)
        await next.value
        XCTAssertNotEqual(controller.retentionRevision, oldRevision)
        controller.setRetained(false, copyID: first.id, groupID: group.id, revision: oldRevision)
        XCTAssertEqual(controller.retainedCount(in: group), 2, "同一预览标识也不得复用旧代次回调")

        controller.select(fallback)
        XCTAssertNil(controller.result)
        try await confirm(controller)
        XCTAssertEqual(controller.result, .partial(full.groups))
        XCTAssertNil(controller.retentionRevision)
        await updateOffscreenLayout(host, until: {
            self.retentionButton(in: host, identifier: view.retentionControlID(first.id)) == nil
        })
        XCTAssertNil(retentionButton(in: host, identifier: view.retentionControlID(first.id)))
        XCTAssertNil(retentionButton(in: host, identifier: view.retentionControlID(second.id)))

        // 移除旧宿主会触发其离页清理；另一语言宿主使用自己的合法会话。
        let chineseController = SelectedDirectoryDedupeController { _ in full }
        chineseController.select(original)
        try await confirm(chineseController)
        let chinese = SelectedDirectoryDedupeView(isEnglish: false, controller: chineseController)
        let chineseHost = NSHostingView(rootView: chinese)
        window.contentView = chineseHost
        await updateOffscreenLayout(chineseHost, until: {
            self.retentionButton(in: chineseHost, identifier: chinese.retentionControlID(first.id)) != nil
        })
        let chineseButton = try XCTUnwrap(retentionButton(in: chineseHost, identifier: chinese.retentionControlID(first.id)))
        XCTAssertEqual(chineseButton.title, "保留物理副本 1")
        XCTAssertEqual(chineseButton.state, .on)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        chineseController.leave()
        XCTAssertNil(chineseController.retentionRevision)
        XCTAssertNil(chineseController.result)
    }

    private func preferredGroup(_ aliases: [[String]]) -> SelectedDedupeDisplayGroup {
        .init(paths: aliases.flatMap { $0 }, copies: aliases.map { .init(aliases: $0) })
    }

    func testPreferenceMatchesExactComponentsAndCountsPhysicalCopiesWithoutRescanning() async throws {
        let group = preferredGroup([["Projects/A/a", "Projects/B/b"], ["Projects-Old/b"]])
        let tie = preferredGroup([["Projects/one"], ["Projects/two"]])
        let outside = preferredGroup([["Elsewhere/a"], ["b"]])
        let unverified = SelectedDedupeDisplayGroup(paths: ["Hidden/a", "Hidden/b"], copies: [])
        let probe = AnalysisProbe()
        let controller = SelectedDirectoryDedupeController { url in
            _ = await probe.analyze(url)
            return .completeWithPhysicalCopies([group, tie, outside, unverified])
        }
        controller.select(URL(fileURLWithPath: "/Synthetic", isDirectory: true))
        try await confirm(controller)
        let revision = try XCTUnwrap(controller.retentionRevision)
        let first = try XCTUnwrap(group.copies.first)
        XCTAssertEqual(controller.directoryChoices.map { String(decoding: $0, as: UTF8.self) },
                       ["Elsewhere/", "Projects-Old/", "Projects/", "Projects/A/", "Projects/B/"])
        XCTAssertNil(controller.recommendation(in: group.id))
        controller.setRetained(false, copyID: first.id, groupID: group.id, revision: revision)
        controller.prefer(Data("Projects/".utf8), revision: revision)
        XCTAssertEqual(controller.recommendation(in: group.id), .keep(first.id))
        XCTAssertEqual(controller.recommendation(in: tie.id), .multiple)
        XCTAssertEqual(controller.recommendation(in: outside.id), .noMatch)
        XCTAssertNil(controller.recommendation(in: unverified.id))
        XCTAssertFalse(controller.isRetained(first.id, in: group.id))
        XCTAssertEqual(controller.retainedCount(in: group), 1)
        controller.prefer(Data("Projects/A/".utf8), revision: revision)
        XCTAssertEqual(controller.recommendation(in: group.id), .keep(first.id))
        controller.prefer(Data("NotAChoice/".utf8), revision: revision)
        XCTAssertEqual(controller.preferredDirectory, Data("Projects/A/".utf8))
        controller.prefer(nil, revision: revision)
        XCTAssertNil(controller.recommendation(in: group.id))
        XCTAssertFalse(controller.isRetained(first.id, in: group.id))
        let visits = await probe.visits
        XCTAssertEqual(visits.count, 1)
    }

    func testPreferenceCannotSurviveRerunReplacementLeaveOrIncompleteResults() async throws {
        let group = preferredGroup([["a/1"], ["a/2"]])
        let invalid = preferredGroup([["a/../b"], ["b/3"]])
        let selected = URL(fileURLWithPath: "/Synthetic", isDirectory: true)
        let controller = SelectedDirectoryDedupeController { _ in .completeWithPhysicalCopies([group, invalid]) }
        controller.select(selected)
        try await confirm(controller)
        let old = try XCTUnwrap(controller.retentionRevision)
        let directory = Data("a/".utf8)
        XCTAssertEqual(controller.directoryChoices, [directory])
        controller.prefer(directory, revision: old)
        XCTAssertNil(controller.recommendation(in: invalid.id))
        try await confirm(controller)
        controller.prefer(directory, revision: old)
        XCTAssertNil(controller.preferredDirectory)
        controller.prefer(directory, revision: try XCTUnwrap(controller.retentionRevision))
        controller.select(selected)
        XCTAssertNil(controller.preferredDirectory)
        try await confirm(controller)
        controller.prefer(directory, revision: try XCTUnwrap(controller.retentionRevision))
        controller.leave()
        XCTAssertTrue(controller.directoryChoices.isEmpty)
        XCTAssertNil(controller.preferredDirectory)
        let results: [SelectedDirectoryDedupeResult] = [
            .partial([group.paths]), .complete([group.paths]), .overBudget, .cancelled, .unavailable
        ]
        for result in results {
            let unavailable = SelectedDirectoryDedupeController { _ in result }
            unavailable.select(selected)
            try await confirm(unavailable)
            unavailable.prefer(directory, revision: old)
            XCTAssertTrue(unavailable.directoryChoices.isEmpty)
            XCTAssertNil(unavailable.recommendation(in: group.id))
        }
    }

    func testPreferredCopyLabelRefreshesOffscreenWithoutChangingCheckboxes() async throws {
        _ = NSApplication.shared
        let group = preferredGroup([["é/a"], ["e\u{301}/b"]])
        let first = try XCTUnwrap(group.copies.first)
        let second = try XCTUnwrap(group.copies.last)
        for english in [true, false] {
            let controller = SelectedDirectoryDedupeController { _ in .completeWithPhysicalCopies([group]) }
            controller.select(URL(fileURLWithPath: "/Synthetic", isDirectory: true))
            try await confirm(controller)
            XCTAssertEqual(controller.directoryChoices.count, 2)
            let revision = try XCTUnwrap(controller.retentionRevision)
            let view = SelectedDirectoryDedupeView(isEnglish: english, controller: controller)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 790, height: 680),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: view)
            window.contentView = host
            let identifier = view.retentionControlID(first.id)
            await updateOffscreenLayout(host, until: { self.retentionButton(in: host, identifier: identifier) != nil })
            let button = try XCTUnwrap(retentionButton(in: host, identifier: identifier))
            XCTAssertEqual(button.state, .on)
            controller.prefer(Data("é/".utf8), revision: revision)
            let suffix = english ? "Suggested to keep" : "建议保留"
            await updateOffscreenLayout(host, until: { button.title.hasSuffix(suffix) })
            XCTAssertTrue(button.title.hasSuffix(suffix))
            XCTAssertEqual(button.state, .on)
            controller.prefer(Data("e\u{301}/".utf8), revision: revision)
            await updateOffscreenLayout(host, until: { !button.title.hasSuffix(suffix) })
            XCTAssertFalse(button.title.hasSuffix(suffix))
            XCTAssertEqual(controller.recommendation(in: group.id), .keep(second.id))
            XCTAssertEqual(controller.retainedCount(in: group), 2)
            for reason in [DedupeRecommendation.noMatch, .multiple] {
                XCTAssertTrue(try XCTUnwrap(view.manualDecision(reason)).contains(english ? "Choose manually" : "手动判断"))
            }
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }

    private func confirm(_ controller: SelectedDirectoryDedupeController) async throws {
        controller.requestConfirmation()
        let token = try XCTUnwrap(controller.confirmation)
        let run = try XCTUnwrap(controller.confirm(token))
        await run.value
    }

    private func updateOffscreenLayout(_ host: NSView, until condition: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        repeat {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            await Task.yield()
        } while clock.now < deadline
    }

    private func retentionButton(in view: NSView, identifier: NSUserInterfaceItemIdentifier) -> NSButton? {
        if let button = view as? NSButton, button.identifier == identifier { return button }
        for subview in view.subviews {
            if let found = retentionButton(in: subview, identifier: identifier) { return found }
        }
        return nil
    }

    private func duplicateGroupFixture() -> DuplicateGroup {
        func copy(_ id: UInt64, paths: [String]) -> HardLinkCluster {
            HardLinkCluster(
                identity: FileIdentity(volumeID: 1, fileID: id), paths: paths, resolvedPaths: paths,
                logicalBytes: 1, allocatedBytes: 4096, modifiedAt: nil
            )
        }
        return DuplicateGroup(
            sha256Hex: String(repeating: "a", count: 64), logicalBytes: 1,
            clusters: [copy(1, paths: ["/Synthetic/Root/a", "/Synthetic/Root/a-alias"]),
                       copy(2, paths: ["/Synthetic/Root/b"])],
            observedDuplicateAllocatedBytes: 4096, estimatedReclaimableBytes: nil
        )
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
