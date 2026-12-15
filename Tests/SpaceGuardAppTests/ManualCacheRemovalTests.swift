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
        list.cacheGeneration = try XCTUnwrap(detail.snapshot).generation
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
        list.cacheGeneration = detail.snapshot?.generation
        await list.reload().value
        XCTAssertNil(list.cacheGeneration)
        controller.invalidate()
        controller.request(detail, selectedCache: list)
        XCTAssertNil(controller.prompt)
        XCTAssertEqual(controller.outcome, .notExecuted)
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
