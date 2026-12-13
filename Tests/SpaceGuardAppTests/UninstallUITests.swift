import AppKit
import Darwin
import os
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import SwiftUI
import XCTest

final class UninstallUITests: XCTestCase {
    func testPreviewGroupsInjectedEvidenceWithoutPromotingUncertainStates() throws {
        let example = try exampleApplication()
        let groups = UninstallPreviewSnapshot.groups(for: example)
        XCTAssertEqual(groups.map(\.kind), [.caches, .groupContainer, .other])
        XCTAssertEqual(groups.map {
            UninstallPreviewSnapshot.state(for: $0.candidates[0].assessment)
        }, [.incomplete, .shared, .protected])
        XCTAssertTrue(groups.allSatisfy { !$0.candidates[0].assessment.defaultSelected })
        XCTAssertTrue(groups.allSatisfy { !$0.candidates[0].assessment.reasons.isEmpty })
        let graph = OwnershipGraphBuilder(discoveryCoverage: .complete).build()
        XCTAssertEqual(UninstallPreviewSnapshot.state(for: graph.assess(target: .init(
            path: "/Synthetic/Library/Caches/weak", weakNameMatchHint: "candidate"
        ))), .unverified)
    }

    func testPreviewSwitchingAndMissingObservationsNeverReuseOldEvidence() throws {
        let example = try exampleApplication()
        let pending = UninstallPreviewSnapshot.Application(
            id: UUID(), name: "Second Example", bundleID: "example.second", candidates: nil
        )
        let first = UninstallPreviewSnapshot.example([example, pending])
        XCTAssertEqual(first.application(id: example.id), example)
        XCTAssertEqual(first.application(id: pending.id), pending)
        XCTAssertTrue(UninstallPreviewSnapshot.groups(for: pending).isEmpty)
        let changed = UninstallPreviewSnapshot.unverified([pending])
        XCTAssertNil(changed.application(id: example.id))
        XCTAssertNil(UninstallPreviewSnapshot.unavailable.application(id: example.id))
        XCTAssertNil(UninstallPreviewSnapshot.example([example, example]).application(id: example.id))
        let sameIdentityWithNewEvidence = UninstallPreviewSnapshot.Application(
            id: example.id, name: example.name, bundleID: example.bundleID, candidates: []
        )
        let updated = UninstallPreviewSnapshot.unverified([sameIdentityWithNewEvidence])
        XCTAssertEqual(updated.application(id: example.id)?.candidates, [])
        XCTAssertNotEqual(updated.application(id: example.id), example)
        XCTAssertTrue(first.message(isEnglish: true).contains("not your installed apps"))
        XCTAssertTrue(changed.message(isEnglish: false).contains("未经核实"))
        XCTAssertTrue(UninstallPreviewSnapshot.unavailable.message(isEnglish: true).contains("No app observations"))
    }

    @MainActor
    func testUninstallPreviewMountsWithoutShowingWideOrNarrowWindow() throws {
        _ = NSApplication.shared
        let example = try exampleApplication()
        for width: CGFloat in [480, 1_000] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 620),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = NSHostingView(rootView: UninstallPreviewView(snapshot: .example([example]))
                .environment(\.locale, Locale(identifier: width < 600 ? "zh-Hans" : "en")))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isKeyWindow || window.isVisible)
        }
    }

    @MainActor
    func testSelectedAppDoesNotReadUntilConfirmationAndReportsOnlyMinimalBundleFields() async throws {
        let fixture = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let controller = SelectedLocalAppPreviewController()
        XCTAssertNil(controller.confirm())
        controller.choose(fixture.app)
        XCTAssertEqual(controller.phase, .awaitingConfirmation(fixture.app))
        XCTAssertNil(controller.appInfo)
        let task = try XCTUnwrap(controller.confirm())
        XCTAssertNil(controller.confirm())
        await task.value
        guard case let .loaded(_, info) = controller.phase else {
            return XCTFail("自建普通 App 包应能读取有限元数据")
        }
        XCTAssertEqual(info, .init(name: "Synthetic Editor", bundleID: "example.selected", version: "2.4"))
        let report = SelectedLocalAppPreviewReport(info: try XCTUnwrap(controller.appInfo), isEnglish: false)
        XCTAssertEqual(report.info.name, "Synthetic Editor")
        XCTAssertEqual(report.info.bundleID, "example.selected")
        XCTAssertEqual(report.version, "2.4")
        XCTAssertEqual(report.title, "从 Info.plist 读取的应用信息")
        XCTAssertEqual(report.signatureStatus, "签名未核验。")
        XCTAssertEqual(report.ownershipStatus, "未检查其他文件，无法判断文件归属或是否有残留。")

        let host = NSHostingView(rootView: SelectedLocalAppPreviewPage(controller: controller))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 420)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(host.window)
        XCTAssertEqual(controller.appInfo, info)
        controller.choose(nil)
        XCTAssertNil(controller.appInfo)
    }

    @MainActor
    func testSelectedAppCancelReplacementAndLateResultDoNotShowOldEvidence() async throws {
        let reader = SelectedAppProbe()
        let controller = SelectedLocalAppPreviewController { await reader.read($0) }
        let first = URL(fileURLWithPath: "/Fixture/First.app", isDirectory: true)
        let second = URL(fileURLWithPath: "/Fixture/Second.app", isDirectory: true)
        controller.choose(first)
        controller.choose(nil)
        let zero = await reader.requestCount
        XCTAssertEqual(zero, 0)
        XCTAssertNil(controller.confirm())
        controller.choose(first)
        let old = try XCTUnwrap(controller.confirm())
        try await reader.waitForRequests(1)
        controller.choose(second)
        await reader.completeFirst(with: .init(name: "Old", bundleID: "fixture.old", version: nil))
        await old.value
        XCTAssertNil(controller.confirmedLocation)
        XCTAssertEqual(controller.phase, .awaitingConfirmation(second))
        XCTAssertNil(controller.appInfo)

        let pending = try XCTUnwrap(controller.confirm())
        try await reader.waitForRequests(2)
        controller.cancel()
        await reader.completeFirst(with: .init(name: "New", bundleID: "fixture.new", version: "3"))
        await pending.value
        XCTAssertNil(controller.confirmedLocation)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.appInfo)
    }

    @MainActor
    func testSelectedAppConfirmationBindsDisplayedCopyAndSelectionGeneration() async throws {
        let reader = ImmediateSelectedAppProbe()
        let controller = SelectedLocalAppPreviewController { await reader.read($0) }
        let first = URL(fileURLWithPath: "/Fixture/First/Editor.app", isDirectory: true)
        let second = URL(fileURLWithPath: "/Fixture/Second/Editor.app", isDirectory: true)
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)

        controller.choose(first)
        let previous = try XCTUnwrap(controller.pendingConfirmation)
        XCTAssertEqual(previous.path, "/Fixture/First/Editor.app")
        controller.choose(second)
        let cancelled = try XCTUnwrap(controller.pendingConfirmation)
        XCTAssertEqual(cancelled.path, "/Fixture/Second/Editor.app")
        XCTAssertNil(controller.confirm(previous))
        controller.cancel()
        XCTAssertNil(controller.pendingConfirmation)
        controller.choose(second)
        let current = try XCTUnwrap(controller.pendingConfirmation)
        XCTAssertEqual(cancelled.path, current.path)
        XCTAssertNotEqual(cancelled, current)
        XCTAssertNil(controller.confirm(cancelled))
        let beforeConfirmation = await reader.requests
        XCTAssertTrue(beforeConfirmation.isEmpty)

        let read = try XCTUnwrap(controller.confirm(current))
        XCTAssertNil(controller.pendingConfirmation)
        XCTAssertNil(controller.confirm(current))
        await read.value
        let afterConfirmation = await reader.requests
        XCTAssertEqual(afterConfirmation, [second])
        XCTAssertEqual(controller.appInfo?.bundleID, "fixture.editor")
        XCTAssertNil(controller.pendingConfirmation)
    }

    @MainActor
    func testConfirmedLocationFollowsOnlyCurrentCopyInBothBilingualPages() async throws {
        _ = NSApplication.shared
        let first = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: first.root) }
        let second = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: second.root) }
        XCTAssertEqual(first.app.lastPathComponent, second.app.lastPathComponent)
        XCTAssertNotEqual(first.app.path, second.app.path)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for embedded in [false, true] {
            for english in [false, true] {
                let app = SelectedLocalAppPreviewController()
                let settings = LocalizationController(
                    store: InMemoryLanguagePreferenceStore(initial: english ? .en : .zhHans),
                    catalog: LocalizedCatalog.load()
                )
                let page: AnyView
                if embedded {
                    let cache = LeftoversCachePreviewController(app: app) { _, _ in
                        XCTFail("显示所选位置不应读取缓存")
                        return .unavailable
                    }
                    page = AnyView(LeftoversReadOnlyHostPage(
                        fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)),
                        localization: settings, cachePreview: cache
                    ))
                } else {
                    page = AnyView(SelectedLocalAppPreviewPage(controller: app))
                }
                let host = NSHostingView(rootView: AnyView(page.environment(\.locale, settings.locale)))
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                if embedded {
                    try openLocalCacheDetails(host, english: english)
                    try await Task.sleep(for: .milliseconds(60))
                    host.layoutSubtreeIfNeeded()
                }
                for url in [first.app, second.app] {
                    app.choose(url)
                    XCTAssertNil(app.confirmedLocation)
                    let old = try XCTUnwrap(app.pendingConfirmation)
                    app.choose(url)
                    XCTAssertNil(app.confirm(old))
                    let read = try XCTUnwrap(app.confirm())
                    XCTAssertNil(app.confirmedLocation)
                    await read.value
                    host.layoutSubtreeIfNeeded()
                    XCTAssertEqual(app.appInfo, .init(name: "Synthetic Editor", bundleID: "example.selected", version: "2.4"))
                    XCTAssertEqual(app.confirmedLocation, url.path)
                    XCTAssertEqual(app.confirmedLocation, app.snapshot?.path)
                }
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                host.rootView = AnyView(EmptyView())
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                XCTAssertNil(app.confirmedLocation)
                XCTAssertNil(app.snapshot)
            }
        }
    }

    @MainActor
    private func openLocalCacheDetails(_ host: NSView, english: Bool) throws {
        var views = [host]
        while let view = views.popLast() {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == 2,
               picker.label(forSegment: 1) == (english ? "Local cache names" : "本机缓存名称") {
                picker.selectedSegment = 1
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker))
                return
            }
            views.append(contentsOf: view.subviews)
        }
        XCTFail("未挂载残留页本机入口")
    }

    @MainActor
    func testInfoOnlyLocationStaysUnknownWithoutAdditionalReads() async throws {
        let probe = ImmediateSelectedAppProbe()
        let app = SelectedLocalAppPreviewController { await probe.read($0) }
        let url = URL(fileURLWithPath: "/Fixture/Unverified.app", isDirectory: true)
        app.choose(url)
        await app.confirm()?.value
        XCTAssertNotNil(app.appInfo)
        XCTAssertNil(app.snapshot)
        for embedded in [false, true] {
            let host = NSHostingView(rootView: SelectedLocalAppPreviewPage(controller: app, embedded: embedded))
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(app.confirmedLocation)
        }
        let reads = await probe.requests
        XCTAssertEqual(reads, [url])
    }

    @MainActor
    func testSelectedAppIdentityRejectsTrimmedIDsWithoutReusingPreviousSnapshot() async throws {
        let controller = SelectedLocalAppPreviewController()
        let identifier = "org.Example.My-Editor2"
        let good = try makeSelectedAppFixture(bundleID: identifier, displayPadding: " \u{00A0}")
        defer { try? FileManager.default.removeItem(at: good.root) }

        for invalid in [" " + identifier, identifier + " ", "\u{00A0}" + identifier, identifier + "\u{00A0}"] {
            controller.choose(good.app)
            let first = try XCTUnwrap(controller.confirm())
            await first.value
            let snapshot = try XCTUnwrap(controller.snapshot)
            XCTAssertTrue(snapshot.installation.bundleID.utf8.elementsEqual(identifier.utf8))
            XCTAssertEqual(controller.appInfo, .init(name: "Synthetic Editor", bundleID: identifier, version: "2.4"))

            let bad = try makeSelectedAppFixture(bundleID: invalid)
            defer { try? FileManager.default.removeItem(at: bad.root) }
            controller.choose(bad.app)
            XCTAssertNil(controller.snapshot)
            let replacement = try XCTUnwrap(controller.confirm())
            await replacement.value
            XCTAssertEqual(controller.phase, .unavailable)
            XCTAssertNil(controller.snapshot)
            XCTAssertNil(controller.appInfo)
            XCTAssertNil(controller.confirmedLocation)
        }
    }

    @MainActor
    func testSelectedAppWithOrdinaryIncompleteMetadataIsUnavailable() async throws {
        let fixture = try makeSelectedAppFixture(bundleID: nil)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let controller = SelectedLocalAppPreviewController()
        controller.choose(fixture.root)
        XCTAssertEqual(controller.phase, .unavailable)
        XCTAssertNil(controller.confirm())
        controller.choose(fixture.app)
        let pending = try XCTUnwrap(controller.confirm())
        await pending.value
        XCTAssertEqual(controller.phase, .unavailable)
        XCTAssertNil(controller.appInfo)
    }

    func testSelectedAppEnglishReportDistinguishesMissingVersionFromUnverifiedEvidence() {
        let info = SelectedLocalAppInfo(name: "Synthetic App", bundleID: "example.selected", version: nil)
        let report = SelectedLocalAppPreviewReport(info: info, isEnglish: true)
        XCTAssertEqual(report.title, "App information read from Info.plist")
        XCTAssertEqual(report.version, "Not available")
        XCTAssertEqual(report.signatureStatus, "Signature not verified.")
        XCTAssertEqual(report.ownershipStatus, "No other files were checked. File ownership and leftovers are unknown.")
        XCTAssertEqual(SelectedLocalAppPreviewReport(info: info, isEnglish: false).version, "未提供")
    }

    @MainActor
    func testUninstallRouteMountsWithoutOpeningSelectionOrActivatingWindow() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 620),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let state = AppShellState(selectedDestination: .uninstall)
        let host = NSHostingView(rootView: MainWindowView(shellState: state))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(state.selectedDestination, .uninstall)
        XCTAssertTrue(window.contentView === host)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }

    func testSelectedPlistObservationIncludesLengthAndNanosecondStamps() {
        let identity = FileIdentity(volumeID: 1, fileID: 2)
        func sample(size: Int64 = 128, modified: Int = 20, changed: Int = 25) -> PosixScopedSignalRoot.SelectedPlistObservation {
            .init(identity: identity, size: size, modifiedSeconds: 100, modifiedNanoseconds: modified,
                  changedSeconds: 100, changedNanoseconds: changed)
        }
        XCTAssertEqual(sample(), sample())
        XCTAssertNotEqual(sample(), sample(size: 129))
        XCTAssertNotEqual(sample(), sample(modified: 21))
        XCTAssertNotEqual(sample(), sample(changed: 26))
    }

    @MainActor
    func testUninstallRequiresInstallationDirectoryAndExcludesSystemBundles() async throws {
        let fixture = try makeSelectedAppFixture(bundleID: "com.apple.synthetic")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let preview = SelectedLocalAppPreviewController()
        preview.choose(fixture.app)
        await preview.confirm()?.value
        let session = SingleAppUninstallController(applications: fixture.root, support: fixture.root)
        session.request(preview)
        XCTAssertNil(session.prompt)
        XCTAssertEqual(session.outcome, .notExecuted)
        let ordinary = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: ordinary.root) }
        preview.choose(ordinary.app)
        await preview.confirm()?.value
        session.invalidate()
        session.request(preview)
        XCTAssertNil(session.prompt)
        XCTAssertEqual(session.outcome, .notExecuted)
    }

    @MainActor
    func testSingleAppCancellationNeverCreatesLedgerOrConsumesAnotherPrompt() async throws {
        let fixture = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let preview = SelectedLocalAppPreviewController()
        preview.choose(fixture.app)
        await preview.confirm()?.value
        let session = SingleAppUninstallController(applications: fixture.root, support: fixture.root)
        session.request(preview)
        let prompt = try XCTUnwrap(session.prompt)
        XCTAssertEqual(prompt.path, fixture.app.path)
        session.cancel(prompt)
        session.request(preview)
        let next = try XCTUnwrap(session.prompt)
        XCTAssertNotEqual(prompt, next)
        session.cancel(prompt)
        XCTAssertEqual(next, session.prompt)
        session.invalidate()
        XCTAssertNil(session.prompt)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), ["Synthetic.app"])
    }

    @MainActor
    private func loadComparison(_ urls: [URL], reader: SelectedAppSpotlightReader = .init(lookup: { _ in nil }))
        async throws -> (SelectedAppsUsageController, UUID) {
        let comparison = SelectedAppsUsageController(reader: reader)
        comparison.choose(urls)
        guard case .pending(let batch) = comparison.phase else { throw CocoaError(.coderReadCorrupt) }
        await comparison.confirm(batch)?.value
        guard case .loaded(let result) = comparison.phase else { throw CocoaError(.coderReadCorrupt) }
        return (comparison, result.generation)
    }

    @MainActor
    func testComparisonUsesOnlyClickedCopyAndDoesNotBorrowItsPeersDate() async throws {
        let a = try makeSelectedAppFixture()
        let b = try makeSelectedAppFixture()
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        let reader = SelectedAppSpotlightReader(lookup: { url in
            url == a.app ? .init(path: url.path, bundleID: "example.selected", lastOpened: Date(timeIntervalSince1970: 1_700_000_000)) : nil
        })
        let (source, generation) = try await loadComparison([a.app, b.app], reader: reader)
        source.showCopies(at: b.app.path, generation: generation)
        let preview = SelectedLocalAppPreviewController()
        let transfer = try XCTUnwrap(preview.openComparisonDetail(from: source, path: b.app.path, generation: generation))
        XCTAssertEqual(source.phase, .idle)
        await transfer.value
        XCTAssertEqual(preview.confirmedLocation, b.app.path)
        XCTAssertEqual(preview.appInfo?.name, "Synthetic Editor")
        XCTAssertNotNil(preview.compared)
        XCTAssertNil(preview.compared?.usage)
        let identity = try PosixScopedSignalRoot.observeSelectedLocalApp(at: b.app).installation
        XCTAssertEqual(preview.snapshot?.installation, identity)
        preview.cancel()
        XCTAssertNil(preview.compared)
        XCTAssertNil(preview.openComparisonDetail(from: source, path: a.app.path, generation: generation))
        let (fresh, newGeneration) = try await loadComparison([a.app, b.app], reader: reader)
        XCTAssertNil(preview.openComparisonDetail(from: fresh, path: a.app.path, generation: generation))
        await preview.openComparisonDetail(from: fresh, path: a.app.path, generation: newGeneration)?.value
        XCTAssertEqual(preview.compared?.usage?.path, a.app.path)
    }

    @MainActor
    func testComparisonRejectsMissingIdentityAndReplacedCopyAtSamePath() async throws {
        let a = try makeSelectedAppFixture()
        let b = try makeSelectedAppFixture()
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        let missing = a.root.appendingPathComponent("Missing.app", isDirectory: true)
        let (source, generation) = try await loadComparison([a.app, missing])
        let preview = SelectedLocalAppPreviewController()
        XCTAssertNil(preview.openComparisonDetail(from: source, path: missing.path, generation: generation))
        try FileManager.default.moveItem(at: a.app, to: a.root.appendingPathComponent("Old.app"))
        try FileManager.default.moveItem(at: b.app, to: a.app)
        await preview.openComparisonDetail(from: source, path: a.app.path, generation: generation)?.value
        XCTAssertEqual(preview.phase, .unavailable)
        XCTAssertNil(preview.snapshot)
        XCTAssertNil(preview.compared)
        let returned = try XCTUnwrap(preview.returnToComparison(token: XCTUnwrap(preview.returnToken), uninstall: .init()))
        guard case .pending(let draft) = returned.phase else { return XCTFail("保留其他项") }
        XCTAssertEqual(draft.urls, [missing])
        XCTAssertTrue(returned.requiresReselection)
    }

    @MainActor
    func testCancelUninstallReturnsOriginalUnrankedURLsOnlyUntilReconfirmed() async throws {
        let a = try makeSelectedAppFixture()
        let b = try makeSelectedAppFixture()
        let c = try makeSelectedAppFixture(bundleID: "example.other")
        defer {
            for root in [a.root, b.root, c.root] { try? FileManager.default.removeItem(at: root) }
        }
        let order = [a.app, c.app, b.app]
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let reader = SelectedAppSpotlightReader(lookup: { url in
            calls.withLock { $0.append(url) }
            let date = Date(timeIntervalSince1970: url == b.app ? 1_600_000_000 : 1_700_000_000)
            return .init(path: url.path, bundleID: url == c.app ? "example.other" : "example.selected", lastOpened: date)
        })
        let original = SelectedAppsUsageController(reader: reader)
        original.choose(order)
        guard case .pending(let previous) = original.phase else { return XCTFail("原始清单") }
        await original.confirm(previous)?.value
        guard case .loaded(let list) = original.phase else { return XCTFail("比较") }
        XCTAssertEqual(list.known.first?.path, b.app.path)
        original.showCopies(at: b.app.path, generation: list.generation)
        XCTAssertNil(original.focused?.details(at: c.app.path))
        let preview = SelectedLocalAppPreviewController()
        await preview.openComparisonDetail(from: original, path: b.app.path, generation: list.generation)?.value
        let token = try XCTUnwrap(preview.returnToken)
        let session = SingleAppUninstallController(applications: b.root, support: b.root)
        session.request(preview)
        let prompt = try XCTUnwrap(session.prompt)
        XCTAssertNil(preview.returnToComparison(token: token, uninstall: session))
        XCTAssertEqual(session.prompt, prompt)
        session.cancel(prompt)
        let returned = try XCTUnwrap(preview.returnToComparison(token: token, uninstall: session, reader: reader))
        XCTAssertNil(session.confirm(prompt))
        XCTAssertNil(preview.snapshot)
        XCTAssertNil(preview.compared)
        XCTAssertNil(preview.automatic)
        XCTAssertNil(preview.returnToken)
        XCTAssertNil(returned.focused)
        XCTAssertNil(returned.confirm(previous))
        guard case .pending(let pending) = returned.phase else { return XCTFail("需再次明确确认") }
        XCTAssertEqual(pending.urls, order)
        XCTAssertNotEqual(previous, pending)
        XCTAssertEqual(calls.withLock { $0 }, order)
        await returned.confirm(pending)?.value
        XCTAssertEqual(calls.withLock { $0 }, order + order)
        guard case .loaded(let again) = returned.phase else { return XCTFail("重新读取") }
        XCTAssertNotEqual(again.generation, list.generation)
        await preview.openComparisonDetail(from: returned, path: a.app.path, generation: again.generation)?.value
        XCTAssertNil(preview.returnToComparison(token: token, uninstall: session))
        XCTAssertEqual(preview.confirmedLocation, a.app.path)
        XCTAssertNotNil(preview.returnToken)
        preview.choose(c.app)
        XCTAssertNil(preview.returnToken)
        XCTAssertNil(preview.compared)
    }

    @MainActor
    func testReturnDuringRecheckInvalidatesLateResultAndRouteExitClearsDraft() async throws {
        _ = NSApplication.shared
        let a = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: a.root) }
        let (source, generation) = try await loadComparison([a.app])
        let delayed = SelectedAppProbe()
        let key = try PosixScopedSignalRoot.observeSelectedLocalApp(at: a.app).installation
        let preview = SelectedLocalAppPreviewController(observe: { url in (await delayed.read(url), key) })
        let task = try XCTUnwrap(preview.openComparisonDetail(from: source, path: a.app.path, generation: generation))
        try await delayed.waitForRequests(1)
        let returned = try XCTUnwrap(preview.returnToComparison(
            token: XCTUnwrap(preview.returnToken), uninstall: .init(), reader: .init(lookup: { _ in nil })
        ))
        await delayed.completeFirst(with: .init(name: "Late", bundleID: key.bundleID, version: nil))
        await task.value
        XCTAssertEqual(preview.phase, .idle)
        XCTAssertNil(preview.snapshot)
        guard case .pending(let pending) = returned.phase else { return XCTFail("返回应取消前次读取") }
        XCTAssertEqual(pending.urls, [a.app])
        await returned.confirm(pending)?.value
        guard case .loaded(let again) = returned.phase else { return XCTFail("新比较") }
        let page = SelectedLocalAppPreviewController()
        await page.openComparisonDetail(from: returned, path: a.app.path, generation: again.generation)?.value
        let token = try XCTUnwrap(page.returnToken)
        let host = NSHostingView(rootView: AnyView(SelectedLocalAppPreviewPage(controller: page)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertNil(page.returnToken)
        XCTAssertNil(page.returnToComparison(token: token, uninstall: .init()))
    }

    @MainActor
    func testComparisonReadFinishingLateCannotTakeOverNewSelection() async throws {
        let app = try makeSelectedAppFixture(bundleID: "fixture.editor")
        defer { try? FileManager.default.removeItem(at: app.root) }
        let (source, generation) = try await loadComparison([app.app])
        let reader = SelectedAppProbe()
        let key = try PosixScopedSignalRoot.observeSelectedLocalApp(at: app.app).installation
        let preview = SelectedLocalAppPreviewController(observe: { url in (await reader.read(url), key) })
        let read = try XCTUnwrap(preview.openComparisonDetail(from: source, path: app.app.path, generation: generation))
        try await reader.waitForRequests(1)
        preview.choose(app.app)
        await reader.completeFirst(with: .init(name: "Editor", bundleID: key.bundleID, version: nil))
        await read.value
        XCTAssertEqual(preview.phase, .awaitingConfirmation(app.app))
        XCTAssertNil(preview.snapshot)
        XCTAssertNil(preview.compared)
    }

    @MainActor
    func testPickerImmediatelyShowsRealBundleAndOneUnverifiedCacheButNeverUninstalls() async throws {
        let fixture = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let candidate = fixture.root.appendingPathComponent("Library/Caches/example.selected", isDirectory: true)
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let probe = SelectedAppCacheCandidateProbe(denylist: HardcodedDenylist(homeDirectory: fixture.root.path))
        let app = SelectedLocalAppPreviewController()
        let session = SingleAppUninstallController(applications: fixture.root, support: fixture.root)
        let task = try XCTUnwrap(app.pickerCompleted(fixture.app, embedded: false) { url in
            try SelectedAppAutomaticPreview.inspect(url, probe: probe.observe)
        })
        XCTAssertNil(app.pendingConfirmation)
        XCTAssertEqual(app.phase, .reading)
        await task.value
        XCTAssertEqual(app.confirmedLocation, fixture.app.path)
        XCTAssertEqual(app.appInfo, .init(name: "Synthetic Editor", bundleID: "example.selected", version: "2.4"))
        XCTAssertEqual(app.automatic?.cache, .unverified(path: candidate.path))
        XCTAssertEqual(app.automatic?.usage.installation, app.snapshot?.installation)
        XCTAssertNil(session.prompt)
        session.request(app)
        session.cancel(try XCTUnwrap(session.prompt))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
        XCTAssertNil(app.pickerCompleted(fixture.app, embedded: true))
        XCTAssertNotNil(app.pendingConfirmation)
        XCTAssertNil(app.automatic)
    }

    @MainActor
    func testDefaultAutomaticReaderSkipsProtectedCacheWithoutLosingApp() async throws {
        let fixture = try makeSelectedAppFixture(bundleID: "com.tencent.xinWeChat")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let app = SelectedLocalAppPreviewController()
        await app.pickerCompleted(fixture.app, embedded: false)?.value
        XCTAssertEqual(app.automatic?.cache, .protected)
        XCTAssertEqual(app.confirmedLocation, fixture.app.path)
        XCTAssertNil(app.pendingConfirmation)
    }

    func testAutomaticReadingKeepsInformationWhenDateOrCacheUnavailable() throws {
        let fixture = try makeSelectedAppFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for date: Date? in [nil, Date().addingTimeInterval(86_400), Date().addingTimeInterval(-172_800)] {
            let reader = SelectedAppSpotlightReader(lookup: { url in
                date.map { .init(path: url.path, bundleID: "example.selected", lastOpened: $0) }
            })
            let result = try SelectedAppAutomaticPreview.inspect(fixture.app, spotlight: reader, probe: { _ in .unavailable })
            XCTAssertEqual(result.info.name, "Synthetic Editor")
            XCTAssertEqual(result.cache, .unavailable)
            if let date, date < Date() {
                XCTAssertEqual(result.usage.state, .recordedLastOpened(date))
            } else {
                XCTAssertTrue(result.usage.label(isEnglish: false).contains("未知"))
            }
        }
    }

    func testReplacementDuringCacheProbeDiscardsTheWholeResult() throws {
        let fixture = try makeSelectedAppFixture()
        let replacement = try makeSelectedAppFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: replacement.root)
        }
        XCTAssertThrowsError(try SelectedAppAutomaticPreview.inspect(
            fixture.app, spotlight: .init(lookup: { _ in nil }), probe: { _ in
                do {
                    try FileManager.default.moveItem(at: fixture.app, to: fixture.root.appendingPathComponent("Old.app"))
                    try FileManager.default.moveItem(at: replacement.app, to: fixture.app)
                } catch { XCTFail("无法准备同名替换夹具：\(error)") }
                return .missing
            }
        ))
    }

    @MainActor
    func testLateAutomaticResultsCannotSurviveCancelSameNameReselectionOrExit() async throws {
        let a = try makeSelectedAppFixture()
        let b = try makeSelectedAppFixture()
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        let app = SelectedLocalAppPreviewController()
        let host = NSHostingView(rootView: AnyView(SelectedLocalAppPreviewPage(controller: app)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let initial = try SelectedAppAutomaticPreview.inspect(a.app, spotlight: .init(lookup: { _ in nil }),
                                                               probe: { _ in .unavailable })
        for url in [b.app, a.app, nil] as [URL?] {
            let gate = SelectedAppProbe()
            let late = try XCTUnwrap(app.pickerCompleted(a.app, embedded: false) { url in
                _ = await gate.read(url)
                return initial
            })
            try await gate.waitForRequests(1)
            if let url {
                await app.pickerCompleted(url, embedded: false) { selected in
                    try SelectedAppAutomaticPreview.inspect(selected, spotlight: .init(lookup: { _ in nil }),
                                                            probe: { _ in .missing })
                }?.value
            } else {
                app.pickerCompleted(nil, embedded: false)
            }
            await gate.completeFirst(with: initial.info)
            await late.value
            XCTAssertEqual(app.confirmedLocation, url?.path)
            XCTAssertEqual(app.automatic?.cache, url == nil ? nil : .missing)
        }
        await app.pickerCompleted(a.app, embedded: false) { _ in initial }?.value
        XCTAssertNotNil(app.automatic)
        let exitGate = SelectedAppProbe()
        let exiting = try XCTUnwrap(app.pickerCompleted(a.app, embedded: false) { url in
            _ = await exitGate.read(url)
            return initial
        })
        try await exitGate.waitForRequests(1)
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        await exitGate.completeFirst(with: initial.info)
        await exiting.value
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertNil(app.automatic)
        XCTAssertNil(app.snapshot)
    }

    private func makeSelectedAppFixture(
        bundleID: String? = "example.selected", displayPadding: String = ""
    ) throws -> (root: URL, app: URL) {
        // 仅把测试自身临时根锚定到 macOS 的真实本地命名空间，而非改变产品拒跟随边界。
        let base = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let root = URL(fileURLWithPath: String(cString: base), isDirectory: true)
            .appendingPathComponent("SpaceGuard-selected-app-\(UUID())", isDirectory: true)
        let app = root.appendingPathComponent("Synthetic.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var fields: [String: String] = [
            "CFBundleDisplayName": displayPadding + "Synthetic Editor" + displayPadding,
            "CFBundleShortVersionString": displayPadding + "2.4" + displayPadding,
            "CFBundleVersion": "100", "CFBundleExecutable": "IgnoredField"
        ]
        fields["CFBundleIdentifier"] = bundleID
        let plist = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        return (root, app)
    }

    private func exampleApplication() throws -> UninstallPreviewSnapshot.Application {
        let home = "/SyntheticHome"
        var builder = OwnershipGraphBuilder(discoveryCoverage: .partialVolumes,
                                           denylist: HardcodedDenylist(homeDirectory: home))
        let primary = try record(bundleID: "example.editor", fileID: 7)
        builder.addApps([primary, try record(bundleID: "example.viewer", fileID: 8)])
        let graph = builder.build()
        let inputs = [
            CandidateTargetInput(path: home + "/Library/Group Containers/group.example.shared",
                                 kind: .groupContainer, associatedAppGroupID: "group.example.shared"),
            CandidateTargetInput(path: home + "/Library/Caches/example.editor", kind: .caches),
            CandidateTargetInput(path: home + "/.ssh", kind: .other)
        ]
        return .init(id: UUID(), name: "Example Editor", bundleID: primary.identity.bundleID,
                     candidates: inputs.map { .init(kind: $0.kind, assessment: graph.assess(target: $0)) })
    }

    private func record(bundleID: String, fileID: UInt64) throws -> InstalledAppRecord {
        try InstalledAppRecord(
            installation: FileIdentity(volumeID: 51, fileID: fileID),
            bundlePath: "/SyntheticApps/\(bundleID).app",
            bundleInfo: AppBundleInfoSignal(bundleID: bundleID, displayName: bundleID),
            codeSignature: AppCodeSignatureSignal(teamID: "EXAMPLE", signatureState: .signed,
                                                  applicationGroups: ["group.example.shared"]),
            observedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
    }
}

private actor ImmediateSelectedAppProbe {
    private(set) var requests: [URL] = []

    func read(_ url: URL) -> SelectedLocalAppInfo {
        requests.append(url)
        return .init(name: "Editor", bundleID: "fixture.editor", version: nil)
    }
}

private actor SelectedAppProbe {
    private(set) var requestCount = 0
    private var pending: [CheckedContinuation<SelectedLocalAppInfo, Never>] = []

    func read(_ url: URL) async -> SelectedLocalAppInfo {
        requestCount += 1
        return await withCheckedContinuation { pending.append($0) }
    }

    func waitForRequests(_ count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while requestCount < count {
            if clock.now >= deadline { throw CocoaError(.coderReadCorrupt) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func completeFirst(with info: SelectedLocalAppInfo) {
        pending.removeFirst().resume(returning: info)
    }
}
