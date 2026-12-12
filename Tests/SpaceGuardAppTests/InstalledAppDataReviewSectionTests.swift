import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import SwiftUI
import XCTest

@MainActor
final class InstalledAppDataReviewSectionTests: XCTestCase {
    private typealias Section = InstalledAppDataReviewSection
    private typealias Review = InstalledAppDataReview

    private func mount(_ section: Section) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: section)
        host.frame = NSRect(x: 0, y: 0, width: 365, height: 600)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(host.window)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    func testLocalNameIsNeverPresentedAsProvenCacheOrKnownSize() {
        let path = "/Fixture/Library/Caches/example.editor"
        for english in [true, false] {
            let message = english ? "Matching name only." : "仅名称匹配。"
            let section = Section(source: .localCache(message: message, matchingPath: path), isEnglish: english)
            mount(section)
            let groups = section.groups
            XCTAssertEqual(groups.count, 3)
            XCTAssertEqual(groups.first?.title, english ? "Cache location" : "缓存位置")
            XCTAssertTrue(groups[0].note?.contains(english ? "unknown" : "实际用途未知") == true)
            XCTAssertEqual(groups.flatMap(\.items), [
                .init(path: path, ownership: english ? "Ownership unverified" : "归属未核实", reason: message,
                      occupancy: english ? "Size on disk unknown" : "占用未知")
            ])
            XCTAssertEqual(groups[1].note, english ? "Settings and usage history were not checked." : "设置和使用记录未检查。")
            XCTAssertEqual(groups[2].note, english ? "Other locations were not checked." : "其他位置未检查。")
        }
    }

    func testLocalEmptyAndIncompleteKeepTheirOwnMessagesAndNoRows() {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans), catalog: LocalizedCatalog.load()
        )
        let page = LeftoversReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)), localization: localization
        )
        for language in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(language)
            let outcomes: [SelectedCacheNameObservation.Outcome] = [.empty, .incomplete, .invalidated, .cancelled, .unavailable]
            let notes = outcomes.compactMap { outcome -> String? in
                let message = page.cacheEvidenceMessage(outcome)
                let section = Section(source: .localCache(message: message, matchingPath: nil), isEnglish: language == .en)
                XCTAssertTrue(section.groups.flatMap(\.items).isEmpty)
                XCTAssertEqual(section.groups.first?.note, message)
                return section.groups.first?.note
            }
            XCTAssertEqual(Set(notes).count, outcomes.count)
        }
    }

    func testInjectedReviewPreservesPurposeReasonAndKnownZeroWithoutClaimingLocalData() {
        let selected = Review.Selection(
            installation: .init(volumeID: 2, fileID: 1, bundleID: "example.editor"),
            generation: UUID(), observedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: "/Fixture"))
        func input(_ id: UInt64, _ purpose: Review.Purpose, _ amount: Int64?, _ risk: RiskLevel) -> Review.Input {
            let path = "/Fixture/Data/item\(id)"
            return .init(
                target: .init(path: path, kind: .applicationSupport, baseRisk: risk),
                observation: .init(path: path, identity: .init(volumeID: 2, fileID: id), volumeUUID: UUID(), isDirectory: true),
                association: .unknown, purpose: purpose, allocatedBytes: amount
            )
        }
        let review = Review(selection: selected, graph: builder.build(), inputs: [
            input(2, .settingsAndHistory, 0, .r4), input(3, .otherOrUnknown, nil, .r2),
            input(4, .rebuildableCache, 512, .r2)
        ])
        for english in [false, true] {
            let section = Section(source: .supplied(review), isEnglish: english)
            mount(section)
            XCTAssertTrue(section.title.contains(english ? "Not a local check" : "非本机检查结果"))
            let items = section.groups.flatMap(\.items)
            XCTAssertEqual(items.map(\.path), [review.rows[2].path, review.rows[0].path, review.rows[1].path])
            XCTAssertEqual(items.map(\.reason), [review.rows[2].reason, review.rows[0].reason, review.rows[1].reason])
            XCTAssertEqual(items[1].ownership, english ? "Protected" : "受保护")
            XCTAssertEqual(items.map(\.occupancy), english
                           ? ["Size on disk: 512 bytes", "Size on disk: 0 bytes", "Size on disk unknown"]
                           : ["占用：512 字节", "占用：0 字节", "占用未知"])
        }
    }

    func testHostDropsMatchedPathWhenLeavingAndDoesNotRestoreOnSameAppReselection() async throws {
        _ = NSApplication.shared
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let app = home.appendingPathComponent("Editor.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "example.editor"],
                                                       format: .binary, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let preview = LeftoversCachePreviewController { name, url in
            .unverifiedNameMatch(.init(generation: UUID(), root: .init(path: url.path,
                identity: .init(volumeID: 1, fileID: 30), volumeUUID: UUID()),
                identity: .init(volumeID: 1, fileID: 31), name: name, path: url.path + "/" + name))
        }
        let page = LeftoversReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .en), catalog: LocalizedCatalog.load()),
            cachePreview: preview
        )
        let host = NSHostingView(rootView: AnyView(page))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func picker(_ node: NSView) -> NSSegmentedControl? {
            if let segments = node as? NSSegmentedControl, segments.segmentCount == 2,
               segments.label(forSegment: 1) == "Local cache names" { return segments }
            return node.subviews.lazy.compactMap { picker($0) }.first
        }
        let control = try XCTUnwrap(picker(host))
        control.selectedSegment = 1
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(control.action), to: control.target, from: control))
        try await Task.sleep(for: .milliseconds(60))
        let root = home.appendingPathComponent("Library/Caches", isDirectory: true)
        for _ in 0..<2 {
            preview.app.choose(app)
            guard case .idle = preview.phase else { return XCTFail("换选后仍有旧线索") }
            await preview.app.confirm()?.value
            let request = try XCTUnwrap(preview.prepareDirectorySelection())
            preview.chooseDirectory(root, request: request)
            guard case .awaiting(let selection) = preview.phase else { return XCTFail("未等待二次确认") }
            await preview.confirm(selection)?.value
            host.layoutSubtreeIfNeeded()
            guard case .matched(let evidence) = preview.phase else { return XCTFail("未显示已确认的同名线索") }
            XCTAssertEqual(evidence.match.path, root.path + "/example.editor")
        }
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(preview.app.snapshot)
        guard case .idle = preview.phase else { return XCTFail("离页后仍有旧线索") }
        XCTAssertFalse(window.isVisible)
    }
}
