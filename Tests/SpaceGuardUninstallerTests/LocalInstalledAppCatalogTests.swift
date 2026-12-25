import Darwin
import Foundation
@testable import SpaceGuardUninstaller
import XCTest

final class LocalInstalledAppCatalogTests: XCTestCase {
    func testScanDiscoversDirectAppsAcrossRootsAndPreservesDuplicateBundleIDs() throws {
        let base = try makeRealTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }

        let systemApps = base.appendingPathComponent("SystemApps", isDirectory: true)
        let userApps = base.appendingPathComponent("UserApps", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)

        try makeApp(in: systemApps, folderName: "Zeta.app", name: "Zeta", bundleID: "com.example.zeta", version: "1.0")
        try makeApp(in: systemApps, folderName: "Alpha.app", name: "Alpha", bundleID: "com.example.alpha", version: "2.1")
        try makeApp(in: userApps, folderName: "AlphaCopy.app", name: "Alpha", bundleID: "com.example.alpha", version: "2.2")

        // 支持扫描应用根目录下一级普通子目录（例如 /Applications/Setapp），但不继续向下递归到二级子目录。
        let nested = systemApps.appendingPathComponent("Subfolder", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try makeApp(in: nested, folderName: "Nested.app", name: "Nested", bundleID: "com.example.nested", version: "1.0")

        let deepNested = nested.appendingPathComponent("Deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deepNested, withIntermediateDirectories: true)
        try makeApp(in: deepNested, folderName: "TooDeep.app", name: "TooDeep", bundleID: "com.example.toodeep", version: "1.0")

        let catalog = LocalInstalledAppCatalog(roots: [systemApps, userApps])
        let snapshot = catalog.scan()

        XCTAssertEqual(snapshot.apps.count, 4)
        XCTAssertEqual(snapshot.apps.map(\.info.name), ["Alpha", "Alpha", "Nested", "Zeta"])
        XCTAssertEqual(snapshot.apps.map(\.path), [
            systemApps.appendingPathComponent("Alpha.app").path,
            userApps.appendingPathComponent("AlphaCopy.app").path,
            nested.appendingPathComponent("Nested.app").path,
            systemApps.appendingPathComponent("Zeta.app").path
        ])
        XCTAssertEqual(snapshot.skippedCount, 0)
        XCTAssertTrue(snapshot.rootIssues.isEmpty)
        XCTAssertFalse(snapshot.wasTruncated)
    }

    func testMissingRootIsIgnoredWithoutIssue() throws {
        let base = try makeRealTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }

        let missing = base.appendingPathComponent("DoesNotExist", isDirectory: true)
        let snapshot = LocalInstalledAppCatalog(roots: [missing]).scan()

        XCTAssertTrue(snapshot.apps.isEmpty)
        XCTAssertTrue(snapshot.rootIssues.isEmpty)
        XCTAssertEqual(snapshot.skippedCount, 0)
        XCTAssertFalse(snapshot.wasTruncated)
    }

    func testSymlinkedRootAndSymlinkedAppAreRejectedWithoutFollowing() throws {
        let base = try makeRealTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }

        let realRoot = base.appendingPathComponent("RealApps", isDirectory: true)
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        let targetApp = try makeApp(in: base, folderName: "Outside.app", name: "Outside", bundleID: "com.example.outside", version: "1.0")
        try makeApp(in: realRoot, folderName: "Valid.app", name: "Valid", bundleID: "com.example.valid", version: "1.0")

        let symlinkedApp = realRoot.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: symlinkedApp, withDestinationURL: targetApp)

        let symlinkedRoot = base.appendingPathComponent("RootLink")
        try FileManager.default.createSymbolicLink(at: symlinkedRoot, withDestinationURL: realRoot)

        let snapshot = LocalInstalledAppCatalog(roots: [symlinkedRoot, realRoot]).scan()

        XCTAssertEqual(snapshot.apps.map(\.info.bundleID), ["com.example.valid"])
        XCTAssertEqual(snapshot.skippedCount, 1)
        XCTAssertTrue(snapshot.hasUnverifiedSkips)
        XCTAssertTrue(snapshot.skippedReferences.isEmpty)
        XCTAssertEqual(snapshot.rootIssues.count, 1)
        XCTAssertEqual(snapshot.rootIssues.first?.reason, .symlinkRejected)
    }

    func testHiddenAndInvalidBundlesAreSkippedWithoutFailingValidApps() throws {
        let base = try makeRealTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("Apps", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try makeApp(in: root, folderName: "Good.app", name: "Good", bundleID: "com.example.good", version: "1.0")
        try makeApp(in: root, folderName: ".Hidden.app", name: "Hidden", bundleID: "com.example.hidden", version: "1.0")

        // 缺少 Info.plist 的损坏包
        let broken = root.appendingPathComponent("Broken.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)

        // 缺少 CFBundleIdentifier 的包
        try makeApp(in: root, folderName: "NoID.app", name: "NoID", bundleID: nil, version: "1.0")

        // 普通文件伪装 .app
        try Data("not a bundle".utf8).write(to: root.appendingPathComponent("Fake.app"))

        let snapshot = LocalInstalledAppCatalog(roots: [root]).scan()

        XCTAssertEqual(snapshot.apps.map(\.info.bundleID), ["com.example.good"])
        XCTAssertEqual(snapshot.skippedCount, 3)
        XCTAssertTrue(snapshot.hasUnverifiedSkips)
        XCTAssertTrue(snapshot.skippedReferences.isEmpty)
        XCTAssertTrue(snapshot.rootIssues.isEmpty)
    }

    func testSystemReferenceRequiresExactSystemLocationTargetAndProtectedOwner() {
        var system = stat()
        system.st_uid = 0
        system.st_flags = UInt32(SF_RESTRICTED)
        system.st_mode = mode_t(S_IFLNK)
        let target = "../System/Cryptexes/App/System/Applications/Safari.app"
        func recognized(root: String = "/Applications", name: String = "Safari.app",
                        destination: String? = nil) -> Bool {
            LocalInstalledAppCatalog.isSystemReference(root: root, name: name, info: system,
                                                       target: Array((destination ?? target).utf8))
        }
        XCTAssertTrue(recognized())
        XCTAssertFalse(recognized(root: "/private/tmp/Applications"))
        XCTAssertFalse(recognized(name: "Other.app"))
        XCTAssertFalse(recognized(destination: target + "/extra"))
        XCTAssertFalse(recognized(destination: "Safari.app"))
        system.st_uid = 501
        XCTAssertFalse(recognized())
        system.st_uid = 0
        system.st_flags = 0
        XCTAssertFalse(recognized())
        system.st_flags = UInt32(SF_RESTRICTED)
        system.st_mode = mode_t(S_IFREG)
        XCTAssertFalse(recognized())
    }

    func testMaxEntriesPerRootTruncatesAndReportsIssue() throws {
        let base = try makeRealTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("Apps", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try makeApp(in: root, folderName: "One.app", name: "One", bundleID: "com.example.one", version: "1.0")
        try makeApp(in: root, folderName: "Two.app", name: "Two", bundleID: "com.example.two", version: "1.0")
        try makeApp(in: root, folderName: "Three.app", name: "Three", bundleID: "com.example.three", version: "1.0")

        let snapshot = LocalInstalledAppCatalog(roots: [root], maxEntriesPerRoot: 2).scan()

        XCTAssertEqual(snapshot.apps.count, 2)
        XCTAssertTrue(snapshot.wasTruncated)
        XCTAssertEqual(snapshot.rootIssues.first?.reason, .truncated)
    }

    private func makeRealTempRoot() throws -> URL {
        let resolved = try XCTUnwrap(Darwin.realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("SpaceGuard-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func makeApp(
        in parent: URL,
        folderName: String,
        name: String,
        bundleID: String?,
        version: String?
    ) throws -> URL {
        let appURL = parent.appendingPathComponent(folderName, isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var plist: [String: String] = ["CFBundleDisplayName": name]
        if let bundleID { plist["CFBundleIdentifier"] = bundleID }
        if let version { plist["CFBundleShortVersionString"] = version }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return appURL
    }
}
