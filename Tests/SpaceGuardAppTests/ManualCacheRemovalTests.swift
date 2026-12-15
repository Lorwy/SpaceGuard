import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardApp
@testable import SpaceGuardUninstaller
import XCTest

@MainActor
final class ManualCacheRemovalTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let apps: URL
        let app: URL
        let key: String
        let proof: ManualCacheEvidence

        init() throws {
            let fm = FileManager.default
            base = URL(fileURLWithPath: "/private/tmp/SG408-\(UUID())", isDirectory: true)
            try fm.createDirectory(at: base, withIntermediateDirectories: false)
            apps = base.appendingPathComponent("Apps", isDirectory: true)
            app = apps.appendingPathComponent("Sample.app", isDirectory: true)
            key = "local.spaceguard.synthetic.\(UUID())"
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = ["CFBundleIdentifier": key, "CFBundleName": "Sample", "CFBundleExecutable": "Sample",
                        "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: data, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let cache = base.appendingPathComponent("Library/Caches/" + key, isDirectory: true)
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let probe = SelectedAppCacheCandidateProbe(denylist: HardcodedDenylist(homeDirectory: base.path))
            let observed = try PosixScopedSignalRoot.observeSelectedLocalApp(at: app)
            proof = try XCTUnwrap(probe.manualCandidate(installation: observed.installation).1)
        }

        @MainActor
        func makeList() async -> InstalledAppsListController {
            let list = InstalledAppsListController(catalog: .init(roots: [apps]),
                                                    spotlightReader: .init(lookup: { _ in nil }),
                                                    runningBundleIDsProvider: { [] })
            await list.reload().value
            return list
        }

        @MainActor
        func load(_ list: InstalledAppsListController) async throws -> SelectedLocalAppPreviewController {
            let row = try XCTUnwrap(list.items.first { $0.entry.path == app.path })
            let detail = SelectedLocalAppPreviewController()
            list.selectedCatalogItem = row
            await detail.selectFromCatalog(row.asLastUseInstallation) { [proof] _ in
                SelectedAppAutomaticPreview(info: row.entry.info, usage: row.lastUseRow,
                                            cache: .unverified(path: proof.path), manualCache: proof)
            }?.value
            return detail
        }
    }

    func testFolderChoicesFreezeOnlyCheckedRowsAndRejectStaleOrOverlappingEvidence() throws {
        let root = URL(fileURLWithPath: "/private/tmp/SG485-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func folder(_ path: String) throws -> ManualCacheSelection.Row {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            return .init(path: url.path, identity: .init(volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
                                                        fileID: info.st_ino))
        }
        typealias Selection = ManualCacheSelection
        let key = AppInstallationKey(volumeID: 1, fileID: 1, bundleID: "test.spaceguard.browser")
        let selected = SelectedLocalAppPreviewController.Snapshot(generation: UUID(), path: "/Fixture/Browser.app",
                                                                  installation: key)
        let next = SelectedLocalAppPreviewController.Snapshot(generation: UUID(), path: selected.path, installation: key)
        let scope = Selection.Scope(selected)
        let a = try folder("Cache")
        let b = try folder("Code Cache")
        let relocated = Selection.Row(path: root.appendingPathComponent("Old Cache").path, identity: a.identity)
        let child = try folder("Cache/thumb_cache")
        var selection = Selection()
        XCTAssertEqual(selection.freeze(in: scope, eligible: [a, b]), [])
        selection.set(a, checked: true, in: scope)
        XCTAssertEqual(selection.freeze(in: scope, eligible: [a, b]), [a])
        XCTAssertNil(selection.freeze(in: scope, eligible: [a, a, b]))
        XCTAssertNil(selection.freeze(in: scope, eligible: [relocated, b]))
        XCTAssertNil(selection.freeze(in: .init(next), eligible: [a, b]))
        selection.set(b, checked: true, in: scope)
        XCTAssertEqual(selection.freeze(in: scope, eligible: [b, a]), [a, b])
        selection.set(a, checked: false, in: scope)
        XCTAssertEqual(selection.freeze(in: scope, eligible: [a, b]), [b])
        selection.set(a, checked: true, in: scope)
        selection.set(child, checked: true, in: scope)
        XCTAssertNil(selection.freeze(in: scope, eligible: [a, b, child]))
    }

    func testCacheUsageTextDoesNotPromiseReclaimedSpace() {
        XCTAssertEqual(ManualCacheRemoval.usageText(nil, isEnglish: false), "磁盘占用未知")
        XCTAssertEqual(ManualCacheRemoval.usageText(nil, isEnglish: true), "Disk usage unknown")
        XCTAssertTrue(ManualCacheRemoval.usageText(8192, isEnglish: false).contains("不是可释放空间"))
        XCTAssertTrue(ManualCacheRemoval.usageText(8192, isEnglish: true).contains("not space reclaimed"))
    }

    func testDefaultCancelReselectAndManifestAreIndependent() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let list = await fixture.makeList()
        let detail = try await fixture.load(list)
        let controller = SingleAppUninstallController(applications: fixture.apps, support: fixture.base)
        XCTAssertNil(list.cacheGeneration)
        list.requestRemoval(detail, uninstall: controller)
        XCTAssertNil(controller.cacheRequest)
        let original = try XCTUnwrap(controller.prompt)
        controller.cancel(original)
        let snapshot = try XCTUnwrap(detail.snapshot)
        list.cacheSelection.set(.init(fixture.proof), checked: true, in: .init(snapshot))
        list.requestRemoval(detail, uninstall: controller)
        #if DEBUG
        let prompt = try XCTUnwrap(controller.prompt)
        XCTAssertNil(controller.confirm(original))
        let cache = try XCTUnwrap(controller.cacheRequest)
        XCTAssertEqual(cache.manifest.items.count, 1)
        XCTAssertEqual(cache.manifest.items.first?.identity, fixture.proof.identity)
        XCTAssertEqual(cache.manifest.items.first?.riskLevel, .r3)
        XCTAssertNotEqual(cache.path, prompt.path)
        controller.cancel(prompt)
        XCTAssertNil(controller.confirm(prompt))
        #else
        XCTAssertNil(controller.prompt)
        XCTAssertEqual(controller.outcome, .notExecuted)
        #endif
        XCTAssertNil(list.cacheGeneration)
        XCTAssertNil(controller.cacheRequest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.proof.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("SpaceGuard-Uninstall").path))
        list.cacheSelection.set(.init(fixture.proof), checked: true, in: .init(snapshot))
        await list.reload().value
        XCTAssertNil(list.cacheGeneration)
        controller.invalidate()
        controller.request(detail, selectedCache: list)
        XCTAssertNil(controller.prompt)
        XCTAssertEqual(controller.outcome, .notExecuted)
    }

    func testNonExecutableFinderReferenceDoesNotConcealCopiesOrUnknownEntries() async throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.base) }
        let alias = fixture.apps.appendingPathComponent("Reference.app")
        let catalog = LocalInstalledAppCatalog(roots: [fixture.apps])
        func mark(_ header: String, aliasBit: UInt8) throws {
            let metadata = Array(header.utf8) + [aliasBit] + [UInt8](repeating: 0, count: 23)
            let result = metadata.withUnsafeBytes {
                setxattr(alias.path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            try XCTSkipIf(result != 0 && errno == ENOTSUP, "夹具卷不支持 FinderInfo")
            XCTAssertEqual(result, 0)
        }
        try Data("fixture".utf8).write(to: alias)
        XCTAssertTrue(catalog.scan().hasUnverifiedSkips)
        try mark("fapaMACS", aliasBit: 0)
        XCTAssertTrue(catalog.scan().hasUnverifiedSkips)
        try mark("fakeMACS", aliasBit: 0x80)
        XCTAssertTrue(catalog.scan().hasUnverifiedSkips)
        try mark("fapaMACS", aliasBit: 0x80)
        let list = await fixture.makeList()
        let detail = try await fixture.load(list)
        let snapshot = try XCTUnwrap(detail.snapshot)
        XCTAssertEqual(list.skippedCount, 1)
        XCTAssertEqual(list.skippedReferences.count, 1)
        XCTAssertTrue(ManualCacheRemoval.eligible(snapshot, list: list))
        let initial = list.skippedReferences
        XCTAssertEqual(catalog.scan().skippedReferences, initial)

        let moved = fixture.base.appendingPathComponent("old")
        try fm.moveItem(at: alias, to: moved)
        try Data("fixture".utf8).write(to: alias)
        try mark("fapaMACS", aliasBit: 0x80)
        XCTAssertNotEqual(catalog.scan().skippedReferences, initial)
        XCTAssertEqual(chmod(alias.path, 0o700), 0)
        XCTAssertTrue(catalog.scan().hasUnverifiedSkips)
        XCTAssertEqual(chmod(alias.path, 0o600), 0)

        let other = fixture.apps.appendingPathComponent("Other.app")
        try fm.copyItem(at: fixture.app, to: other)
        await list.reload().value
        list.selectedCatalogItem = list.items.first { $0.entry.path == fixture.app.path }
        XCTAssertFalse(list.hasUnverifiedSkips)
        XCTAssertFalse(ManualCacheRemoval.eligible(snapshot, list: list))
        try fm.removeItem(at: other)
        try fm.createSymbolicLink(at: other, withDestinationURL: fixture.app)
        await list.reload().value
        list.selectedCatalogItem = list.items.first { $0.entry.path == fixture.app.path }
        XCTAssertEqual(list.skippedCount, 2)
        XCTAssertTrue(list.hasUnverifiedSkips)
        XCTAssertFalse(ManualCacheRemoval.eligible(snapshot, list: list))
    }

    func testDuplicateAndUnreadableCatalogCannotBecomeSelections() async throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.base) }
        let list = await fixture.makeList()
        let detail = try await fixture.load(list)
        let snapshot = try XCTUnwrap(detail.snapshot)
        XCTAssertTrue(ManualCacheRemoval.eligible(snapshot, list: list))
        let second = fixture.apps.appendingPathComponent("Other.app")
        try fm.copyItem(at: fixture.app, to: second)
        await list.reload().value
        list.selectedCatalogItem = list.items.first { $0.entry.path == fixture.app.path }
        XCTAssertFalse(ManualCacheRemoval.eligible(snapshot, list: list))
        try fm.removeItem(at: second)
        try fm.createDirectory(at: second, withIntermediateDirectories: false)
        await list.reload().value
        XCTAssertEqual(list.skippedCount, 1)
        XCTAssertFalse(ManualCacheRemoval.eligible(snapshot, list: list))
    }
}
