import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardUninstaller
import XCTest

@MainActor
final class UninstallAccessRecoveryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let app: URL

        init() throws {
            let manager = FileManager.default
            let base = try XCTUnwrap(realpath(manager.temporaryDirectory.path, nil))
            defer { free(base) }
            root = URL(fileURLWithPath: String(cString: base), isDirectory: true)
                .appendingPathComponent("SG438-\(UUID())", isDirectory: true)
            app = root.appendingPathComponent("Disposable.app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try manager.createDirectory(at: contents, withIntermediateDirectories: true)
            let fields = ["CFBundleDisplayName": "Disposable", "CFBundleExecutable": "Disposable",
                          "CFBundleIdentifier": "org.example.sg438.\(UUID())", "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }

        @MainActor func catalog() -> InstalledAppsListController {
            .init(catalog: .init(roots: [root]), spotlightReader: .init(lookup: { _ in nil }),
                  runningBundleIDsProvider: { [] })
        }
    }

    func testAccessDeniedAtSecondConfirmationYieldsNoLedgerOrRetry() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let preview = SelectedLocalAppPreviewController()
        preview.choose(f.app)
        await preview.confirm()?.value
        let controller = SingleAppUninstallController(applications: f.root, support: f.root)
        controller.request(preview)
        let prompt = try XCTUnwrap(controller.prompt)
        XCTAssertEqual(chmod(f.root.path, 0o500), 0)
        defer { _ = chmod(f.root.path, 0o700) }
        await controller.confirm(prompt)?.value
        XCTAssertEqual(controller.outcome, .notExecuted)
        XCTAssertEqual(controller.diagnosis, .parentNotWritable)
        XCTAssertNil(controller.confirm(prompt))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path), ["Disposable.app"])
        controller.invalidate()
        XCTAssertNil(controller.diagnosis)
    }

    func testReplacedCopyHasNoSettingsAction() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let preview = SelectedLocalAppPreviewController()
        preview.choose(f.app)
        await preview.confirm()?.value
        let other = f.root.appendingPathComponent("Other.app")
        try FileManager.default.moveItem(at: f.app, to: other)
        try FileManager.default.copyItem(at: other, to: f.app)
        let controller = SingleAppUninstallController(applications: f.root, support: f.root)
        controller.request(preview)
        XCTAssertEqual(controller.diagnosis, .installationChanged)
        XCTAssertNil(controller.diagnosis?.settings)
        XCTAssertNil(controller.prompt)
    }

    func testSettingsReturnRefreshesOnlyOnceAndDoesNotConfirm() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let catalog = f.catalog()
        let preview = SelectedLocalAppPreviewController()
        let controller = SingleAppUninstallController(applications: f.root, support: f.root)
        let recovery = UninstallAccessRecovery { url in
            XCTAssertEqual(url.scheme, "x-apple.systempreferences")
            XCTAssertFalse(url.absoluteString.contains("AllFiles"))
            return true
        }
        XCTAssertEqual(chmod(f.root.path, 0o000), 0)
        defer { _ = chmod(f.root.path, 0o700) }
        await catalog.reload().value
        XCTAssertEqual(catalog.rootIssues.first?.reason, .permissionDenied)
        XCTAssertEqual(chmod(f.root.path, 0o700), 0)
        preview.choose(f.app)
        await preview.confirm()?.value
        controller.request(preview)
        let prompt = try XCTUnwrap(controller.prompt)
        recovery.open(.readDenied(.applications))
        await recovery.recheck(catalog: catalog, preview: preview, uninstall: controller)?.value
        XCTAssertEqual(catalog.items.count, 1)
        XCTAssertTrue(catalog.rootIssues.isEmpty)
        XCTAssertNil(controller.confirm(prompt))
        XCTAssertNil(recovery.recheck(catalog: catalog, preview: preview, uninstall: controller))
        XCTAssertNil(controller.outcome)
    }

    func testCacheReturnRechecksOnlyBoundCopy() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let catalog = f.catalog()
        let preview = SelectedLocalAppPreviewController()
        let controller = SingleAppUninstallController(applications: f.root, support: f.root)
        let recovery = UninstallAccessRecovery { _ in true }
        await preview.pickerCompleted(f.app, embedded: false) { url in
            try .inspect(url, spotlight: .init(lookup: { _ in nil }), probe: { _ in .readDenied })
        }?.value
        let before = try XCTUnwrap(preview.snapshot)
        recovery.open(.readDenied(.cache))
        await recovery.recheck(catalog: catalog, preview: preview, uninstall: controller) { url in
            try .inspect(url, spotlight: .init(lookup: { _ in nil }), probe: { _ in .missing })
        }?.value
        XCTAssertEqual(preview.automatic?.cache, .missing)
        XCTAssertEqual(preview.snapshot?.installation, before.installation)
        XCTAssertNotEqual(preview.snapshot?.generation, before.generation)
        XCTAssertEqual(catalog.phase, .idle)
        XCTAssertNil(controller.prompt)
        XCTAssertNil(controller.outcome)
    }

    func testOnlyConfirmedDenialCanOpenSettingsAndFailureDoesNotScheduleRead() {
        var opened: [URL] = []
        let recovery = UninstallAccessRecovery { opened.append($0); return false }
        for reason in [UninstallAccessDiagnosis.preflightUnverified, .parentNotWritable, .trashUnconfirmed] {
            recovery.open(reason)
        }
        XCTAssertTrue(opened.isEmpty)
        recovery.open(.trashAccessDenied)
        XCTAssertEqual(opened.first?.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")
        XCTAssertTrue(recovery.failedToOpen)
        XCTAssertNil(recovery.recheck(catalog: .init(catalog: .init(roots: [])), preview: .init(), uninstall: .init()))
    }
}
