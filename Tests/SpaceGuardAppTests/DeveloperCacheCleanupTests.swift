import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardDeletion
import SpaceGuardScanner
import SwiftUI
import Vision
import XCTest

#if DEBUG
@MainActor
final class DeveloperCacheCleanupTests: XCTestCase {
    private struct Sample {
        let home: URL
        let support: URL
        let root: URL
        let project: URL
        let modules: URL
        let pcm: URL
        let index: URL
        let intermediates: URL
        let objectFile: URL
        let productsFile: URL
        let checkout: URL
        let inventory: XcodeCacheInventory

        init() throws {
            home = URL(fileURLWithPath: "/private/tmp/SG471-" + UUID().uuidString, isDirectory: true)
            support = home.appendingPathComponent("Support")
            root = home.appendingPathComponent("Library/Developer/Xcode/DerivedData")
            modules = root.appendingPathComponent("ModuleCache.noindex")
            pcm = modules.appendingPathComponent("ABC123456/Fixture-ABCDEF12345.pcm")
            project = root.appendingPathComponent("Fixture-abcdefghijklmnopqrstuvwxyzab")
            index = project.appendingPathComponent("Index.noindex")
            intermediates = project.appendingPathComponent("Build/Intermediates.noindex")
            objectFile = intermediates.appendingPathComponent("Fixture.build/Debug/Fixture.build/Objects-normal/arm64/Main.o")
            productsFile = project.appendingPathComponent("Build/Products/Debug/Fixture.txt")
            checkout = project.appendingPathComponent("SourcePackages/checkouts/user.swift")
            inventory = try XCTUnwrap(XcodeCacheInventory(fixture: home, age: 0))
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
            let precompiledHeader = intermediates.appendingPathComponent("PrecompiledHeaders/Shared-ABC123/Prefix.pch")
            let explicitModule = intermediates.appendingPathComponent("ExplicitPrecompiledModules/Core-ABC123.pcm")
            let explicitTimestamp = intermediates.appendingPathComponent("ExplicitPrecompiledModules/modules.timestamp")
            let swiftExplicitTimestamp = intermediates.appendingPathComponent("SwiftExplicitPrecompiledModules/modules.timestamp")
            let eagerTBD = intermediates.appendingPathComponent("EagerLinkingTBDs/Debug/Fixture.tbd")
            let moduleMap = intermediates.appendingPathComponent("GeneratedModuleMaps/Fixture.modulemap")
            let buildDB = intermediates.appendingPathComponent("XCBuildData/build.db")
            let xcBuildManifest = intermediates.appendingPathComponent("XCBuildData/59c762d1c3fe27da68aa2e30c250c2f5.xcbuilddata/manifest.json")
            let xcBuildAttach = intermediates.appendingPathComponent("XCBuildData/59c762d1c3fe27da68aa2e30c250c2f5.xcbuilddata/attachments/ad58f972b10089a135f82b04a4fae940")
            let pifEntry = intermediates.appendingPathComponent("XCBuildData/PIFCache/target/0123abcd@v11_hash=4567ef")
            let pifWorkspace = intermediates.appendingPathComponent("XCBuildData/PIFCache/workspace/WORKSPACE@v11_hash=(null)_subobjects=829f969eb013a8f55edce1ce0d660218-json")
            for file in [
                pcm, checkout, index.appendingPathComponent("DataStore/v5/records/AB/Fixture.swift-12345AB"),
                objectFile, precompiledHeader, explicitModule, explicitTimestamp, swiftExplicitTimestamp,
                eagerTBD, moduleMap, buildDB, xcBuildManifest, xcBuildAttach, pifEntry, pifWorkspace, productsFile
            ] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 71, count: 16_384).write(to: file, options: .withoutOverwriting)
            }
        }
    }

    func testCandidateIsolationAndUnknownDescendants() throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let rows = try f.inventory.scan()
        XCTAssertEqual(Set(rows.map(\.path)), [f.modules.path, f.index.path, f.intermediates.path])
        XCTAssertTrue(rows.allSatisfy { ($0.evidence?.allocated ?? 0) >= 16_384 })
        let normalAge = try XCTUnwrap(XcodeCacheInventory(fixture: f.home))
        XCTAssertTrue(try normalAge.scan().allSatisfy { $0.evidence == nil })
        let frozen = try XCTUnwrap(rows.first { $0.path == f.modules.path }?.evidence)
        XCTAssertTrue(f.inventory.unchanged(frozen))
        try Data(repeating: 72, count: 16_384).write(to: f.pcm)
        XCTAssertFalse(f.inventory.unchanged(frozen))
        let suspicious = f.modules.appendingPathComponent("personal-file.pcm")
        try Data().write(to: suspicious, options: .withoutOverwriting)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.modules.path }?.evidence)
        try FileManager.default.removeItem(at: suspicious)
        let pointer = f.modules.appendingPathComponent("Unsafe-XCODE123.pcm")
        try FileManager.default.createSymbolicLink(at: pointer, withDestinationURL: f.checkout)
        try FileManager.default.createDirectory(at: f.index.appendingPathComponent(".git"), withIntermediateDirectories: false)
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.intermediates.path }.allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.linkItem(at: f.checkout, to: pointer)
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.intermediates.path }.allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: f.modules.appendingPathComponent("SourcePackages/checkouts"),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.intermediates.path }.allSatisfy { $0.evidence == nil })
    }

    func testNoSelectionCancelStaleAndLedgerRefusal() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，按生产要求禁选") }
        let row = try XCTUnwrap(model.rows.first { $0.path == f.modules.path })
        XCTAssertNil(model.selection)
        model.review(row.id)
        XCTAssertNil(model.prompt)
        model.select(row.id, checked: true)
        model.review(row.id)
        let token = try XCTUnwrap(model.prompt?.manifest.id)
        model.cancel(token)
        XCTAssertNil(model.selection)
        model.select(row.id, checked: true)
        model.review(row.id)
        await model.confirm(token)
        let next = try XCTUnwrap(model.prompt?.manifest.id)
        XCTAssertNotEqual(token, next)
        try Data("changed".utf8).write(to: f.pcm)
        await model.confirm(next)
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.pcm.path))
        try Data().write(to: f.support.appendingPathComponent("SpaceGuard-XcodeCache"), options: .withoutOverwriting)
        await model.scan()
        let index = try XCTUnwrap(model.rows.first { $0.path == f.index.path })
        model.select(index.id, checked: true)
        model.review(index.id)
        await model.confirm(try XCTUnwrap(model.prompt?.manifest.id))
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.index.path))
    }

    func testRealSingleItemViaController() async throws {
        guard ProcessInfo.processInfo.environment["SG471_OPT_IN_DISPOSABLE_TRASH"] == "1"
        else { throw XCTSkip("仅在明确启用的一次性临时目录实测中使用系统废纸篓") }
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        XCTAssertEqual(model.phase, .ready)
        let selected = try XCTUnwrap(model.rows.first { $0.path == f.modules.path })
        let original = try XCTUnwrap(selected.evidence?.item.identity.fileID)
        var info = stat()
        XCTAssertEqual(lstat(f.checkout.path, &info), 0)
        let keep = info.st_ino
        model.select(selected.id, checked: true)
        model.review(selected.id)
        let prompt = try XCTUnwrap(model.prompt)
        XCTAssertEqual(prompt.manifest.items.map(\.canonicalPath), [f.modules.path])
        await model.confirm(prompt.manifest.id)
        XCTAssertEqual(model.phase, .moved)
        let target = try XCTUnwrap(model.destination)
        XCTAssertEqual(lstat(target, &info), 0)
        XCTAssertEqual(info.st_ino, original)
        XCTAssertEqual(lstat(f.modules.path, &info), -1)
        XCTAssertEqual(errno, ENOENT)
        XCTAssertEqual(lstat(f.checkout.path, &info), 0)
        XCTAssertEqual(info.st_ino, keep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.index.path))
        print("SG471 明确单选移动 inode=\(original)，原址不存在，未选索引保留，邻接源码 inode=\(keep) 未变")
    }

    func testSmallMainWindowShowsActualCacheEntryInBothLanguages() throws {
        _ = NSApplication.shared
        for pref in [AppLanguagePreference.zhHans, .en] {
            let locale = LocalizationController(store: InMemoryLanguagePreferenceStore(initial: pref),
                                                catalog: LocalizedCatalog.load())
            let shell = AppShellState(selectedDestination: .clean, localization: locale,
                                      fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 560),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = NSHostingView(rootView: MainWindowView(shellState: shell)
                .environment(\.colorScheme, .light).background(Color.white))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertFalse(window.isVisible)
            let bits = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bits)
            let ocr = VNRecognizeTextRequest()
            ocr.recognitionLanguages = pref == .en ? ["en-US"] : ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(bits.cgImage)).perform([ocr])
            let text = (ocr.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined().filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(text.contains(pref == .en ? "scanxcodecaches" : "扫描xcode缓存"), text)
        }
    }

    func testIntermediatesIsolationAgeUnknownFilesAndUnsafeBuildParent() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let rows = try f.inventory.scan()
        let inter = try XCTUnwrap(rows.first { $0.path == f.intermediates.path })
        XCTAssertEqual(inter.kind, .buildIntermediates)
        let proof = try XCTUnwrap(inter.evidence)
        XCTAssertTrue(f.inventory.unchanged(proof))
        XCTAssertFalse(rows.contains { $0.path.contains("/Products") })

        // 15 分钟冷却窗拦截近期变更的编译中间产物。
        let normalAge = try XCTUnwrap(XcodeCacheInventory(fixture: f.home))
        XCTAssertNil(try normalAge.scan().first { $0.path == f.intermediates.path }?.evidence)

        // 未知文件或禁止目录使整项候选 evidence == nil。
        let unknownFiles = [
            f.intermediates.appendingPathComponent("notes.txt"),
            f.intermediates.appendingPathComponent("Fixture.build/Debug/Fixture.build/Objects-normal/arm64/user.swift"),
            f.intermediates.appendingPathComponent("XCBuildData/personal.json")
        ]
        for bad in unknownFiles {
            try Data("bad".utf8).write(to: bad, options: .withoutOverwriting)
            XCTAssertNil(try f.inventory.scan().first { $0.path == f.intermediates.path }?.evidence)
            try FileManager.default.removeItem(at: bad)
        }

        let archiveDir = f.intermediates.appendingPathComponent("ArchiveIntermediates")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: false)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.intermediates.path }?.evidence)
        try FileManager.default.removeItem(at: archiveDir)

        // 可执行位、软链与硬链均拒绝。
        XCTAssertEqual(chmod(f.objectFile.path, 0o755), 0)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.intermediates.path }?.evidence)
        XCTAssertEqual(chmod(f.objectFile.path, 0o644), 0)

        let linkTarget = f.intermediates.appendingPathComponent("XCBuildData/link-build.db")
        try FileManager.default.createSymbolicLink(at: linkTarget, withDestinationURL: f.productsFile)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.intermediates.path }?.evidence)
        try FileManager.default.removeItem(at: linkTarget)

        try FileManager.default.linkItem(at: f.productsFile, to: linkTarget)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.intermediates.path }?.evidence)
        try FileManager.default.removeItem(at: linkTarget)

        // Build 父目录组可写时 fail-closed（保留 rows 记录但 evidence == nil）。
        let buildDir = f.intermediates.deletingLastPathComponent()
        XCTAssertEqual(chmod(buildDir.path, 0o775), 0)
        let unsafeRow = try XCTUnwrap(try f.inventory.scan().first { $0.path == f.intermediates.path })
        XCTAssertNil(unsafeRow.evidence)
        XCTAssertEqual(chmod(buildDir.path, 0o755), 0)

        // 通过正式控制器选定后若文件发生变化，confirm 返回 .retained 并保留原文件。
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，按生产要求禁选") }
        let readyRow = try XCTUnwrap(model.rows.first { $0.path == f.intermediates.path })
        model.select(readyRow.id, checked: true)
        model.review(readyRow.id)
        let token = try XCTUnwrap(model.prompt?.manifest.id)
        try Data(repeating: 88, count: 16_384).write(to: f.objectFile)
        await model.confirm(token)
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.objectFile.path))
    }

    func testTransactionRejectsBuildRootProductsAndDeepSubpaths() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let buildDir = f.intermediates.deletingLastPathComponent()
        let productsDir = buildDir.appendingPathComponent("Products")
        let subBuildDir = f.intermediates.appendingPathComponent("Fixture.build")
        for forbidden in [buildDir, productsDir, subBuildDir] {
            var info = stat()
            XCTAssertEqual(lstat(forbidden.path, &info), 0)
            var parentInfo = stat()
            XCTAssertEqual(lstat(forbidden.deletingLastPathComponent().path, &parentInfo), 0)
            let identity = FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: info.st_ino)
            let parentID = FileIdentity(volumeID: UInt64(UInt32(bitPattern: parentInfo.st_dev)), fileID: parentInfo.st_ino)
            let item = OperationManifestItem(
                id: UUID(),
                identity: identity,
                canonicalPath: forbidden.path,
                fileType: .directory,
                logicalBytes: info.st_size,
                modifiedAt: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)),
                riskLevel: .r3
            )
            let manifest = OperationManifest(operationType: .cleanup, items: [item])
            let consent = RiskConfirmation(
                manifest: manifest, isR1Confirmed: true, isR2ExplicitlyConfirmed: true,
                isR3ExtraConfirmed: true, r3ConfirmationReason: "越界路径拒绝验证", r3ConfirmedItemCount: 1
            )
            let result = await XcodeCacheTransaction.execute(
                manifest: manifest, confirmation: consent, parent: parentID,
                deadline: ContinuousClock.now.advanced(by: .seconds(30)),
                home: f.home.path, support: f.support
            ) { true }
            if case .retained = result {} else { XCTFail("越界路径 \(forbidden.path) 必须返回 .retained") }
            XCTAssertTrue(FileManager.default.fileExists(atPath: forbidden.path))
        }
    }

    func testRealSingleIntermediatesViaController() async throws {
        guard ProcessInfo.processInfo.environment["SG471_OPT_IN_DISPOSABLE_TRASH"] == "1"
        else { throw XCTSkip("仅在明确启用的一次性临时目录实测中使用系统废纸篓") }
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        XCTAssertEqual(model.phase, .ready)
        let selected = try XCTUnwrap(model.rows.first { $0.path == f.intermediates.path })
        let original = try XCTUnwrap(selected.evidence?.item.identity.fileID)
        var info = stat()
        XCTAssertEqual(lstat(f.productsFile.path, &info), 0)
        let keepProduct = info.st_ino
        model.select(selected.id, checked: true)
        model.review(selected.id)
        let prompt = try XCTUnwrap(model.prompt)
        XCTAssertEqual(prompt.manifest.items.map(\.canonicalPath), [f.intermediates.path])
        await model.confirm(prompt.manifest.id)
        XCTAssertEqual(model.phase, .moved)
        let target = try XCTUnwrap(model.destination)
        XCTAssertEqual(lstat(target, &info), 0)
        XCTAssertEqual(info.st_ino, original)
        XCTAssertEqual(lstat(f.intermediates.path, &info), -1)
        XCTAssertEqual(errno, ENOENT)
        XCTAssertEqual(lstat(f.productsFile.path, &info), 0)
        XCTAssertEqual(info.st_ino, keepProduct)
    }

    func testIntermediatesRowRendersBilingualLabelOffscreen() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，跳过就绪视图渲染") }
        XCTAssertEqual(model.phase, .ready)

        for english in [false, true] {
            let renderer = ImageRenderer(
                content: DeveloperCacheCleanupView(english: english, model: model)
                    .frame(width: 720, alignment: .leading)
                    .environment(\.colorScheme, .light)
                    .background(Color.white)
            )
            renderer.scale = 3.0
            let cgImage = try XCTUnwrap(renderer.cgImage)
            let ocr = VNRecognizeTextRequest()
            ocr.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
            ocr.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: cgImage).perform([ocr])
            let text = (ocr.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined().filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(text.contains(english ? "buildintermediates" : "编译中间产物"), text)
            XCTAssertTrue(text.contains(english ? "rebuiltduringnextbuild" : "下次构建时重建"), text)
        }
    }

    /// 使用本机真实 xcodebuild 构建无依赖最小 Swift 工程到独立临时 DerivedData，不删减任何生成物。
    func testRealXcodeBuildOutputBecomesSelectableAfterCooldown() throws {
        let xcodebuildPath = "/usr/bin/xcodebuild"
        guard FileManager.default.isExecutableFile(atPath: xcodebuildPath) else {
            throw XCTSkip("需要本机 /usr/bin/xcodebuild")
        }
        let home = URL(fileURLWithPath: "/private/tmp/SG471-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }

        let packageDir = home.appendingPathComponent("WorkPkg", isDirectory: true)
        let sourcesDir = packageDir.appendingPathComponent("Sources/Probe", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcesDir, withIntermediateDirectories: true)
        try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "Probe",
            platforms: [.macOS(.v14)],
            targets: [.executableTarget(name: "Probe")]
        )
        """.write(to: packageDir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try """
        print("probe-ok")
        """.write(to: sourcesDir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)

        let derivedData = home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        let projectDerived = derivedData.appendingPathComponent("Probe-abcdefghijklmnopqrstuvwxyzab", isDirectory: true)
        let moduleCache = derivedData.appendingPathComponent("ModuleCache.noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDerived, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: moduleCache, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: xcodebuildPath)
        process.currentDirectoryURL = packageDir
        process.arguments = [
            "-scheme", "Probe",
            "-destination", "platform=macOS",
            "-derivedDataPath", projectDerived.path,
            "CLANG_MODULE_CACHE_PATH=" + moduleCache.path,
            "build"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let log = String(data: outputData, encoding: .utf8) ?? ""
            XCTFail("xcodebuild 失败（exit \(process.terminationStatus)）：\(log)")
            return
        }

        let intermediatesPath = projectDerived.appendingPathComponent("Build/Intermediates.noindex").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: intermediatesPath))

        // 1. 冷却期内默认 age=900 必须不可选。
        let cooled = try XCTUnwrap(XcodeCacheInventory(fixture: home))
        let cooledRow = try XCTUnwrap(try cooled.scan().first { $0.path == intermediatesPath })
        XCTAssertEqual(cooledRow.kind, .buildIntermediates)
        XCTAssertNil(cooledRow.evidence)

        // 2. 冷却期满足后（age: 0），未删减的真实 xcodebuild 输出必须可核验并可选，且不含 Build/Products。
        let readyInventory = try XCTUnwrap(XcodeCacheInventory(fixture: home, age: 0))
        let rows = try readyInventory.scan()
        XCTAssertFalse(rows.contains { $0.path.contains("/Products") })
        let interRow = try XCTUnwrap(rows.first { $0.path == intermediatesPath })
        XCTAssertEqual(interRow.kind, .buildIntermediates)
        let evidence = try XCTUnwrap(interRow.evidence, "真实 xcodebuild 输出存在未覆盖产物，需检查 \(intermediatesPath)")
        XCTAssertGreaterThan(evidence.allocated, 0)
        XCTAssertTrue(readyInventory.unchanged(evidence))

        // 3. 插入未知文件后整项立即不可选，移除后恢复。
        let unknown = URL(fileURLWithPath: intermediatesPath).appendingPathComponent("notes.txt")
        try Data("unknown".utf8).write(to: unknown, options: .withoutOverwriting)
        XCTAssertNil(try readyInventory.scan().first { $0.path == intermediatesPath }?.evidence)
        try FileManager.default.removeItem(at: unknown)
        XCTAssertNotNil(try readyInventory.scan().first { $0.path == intermediatesPath }?.evidence)
    }
}
#endif
