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
        let objectsNormal: URL
        let objectFile: URL
        let productsFile: URL
        let xcBuildPrior: URL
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
            objectsNormal = intermediates.appendingPathComponent("Fixture.build/Debug/Fixture.build/Objects-normal")
            objectFile = objectsNormal.appendingPathComponent("arm64/Main.o")
            productsFile = project.appendingPathComponent("Build/Products/Debug/Fixture.txt")
            xcBuildPrior = intermediates.appendingPathComponent("XCBuildData/prior-build-descriptions.txt")
            checkout = project.appendingPathComponent("SourcePackages/checkouts/user.swift")
            inventory = try XCTUnwrap(XcodeCacheInventory(fixture: home, age: 0))
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
            let eagerTBD = intermediates.appendingPathComponent("EagerLinkingTBDs/Debug/Fixture.tbd")
            let explicitTimestamp = intermediates.appendingPathComponent("ExplicitPrecompiledModules/modules.timestamp")
            let buildDB = intermediates.appendingPathComponent("XCBuildData/build.db")
            for file in [
                pcm, checkout, index.appendingPathComponent("DataStore/v5/records/AB/Fixture.swift-12345AB"),
                objectFile, eagerTBD, explicitTimestamp, buildDB, xcBuildPrior, productsFile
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
        XCTAssertEqual(Set(rows.map(\.path)), [f.modules.path, f.index.path, f.objectsNormal.path])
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
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.objectsNormal.path }.allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.linkItem(at: f.checkout, to: pointer)
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.objectsNormal.path }.allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: f.modules.appendingPathComponent("SourcePackages/checkouts"),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(try f.inventory.scan().filter { $0.path != f.objectsNormal.path }.allSatisfy { $0.evidence == nil })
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

    func testBuildObjectsIsolationAgeUnknownFilesAndUnsafeAncestors() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let rows = try f.inventory.scan()
        let objRow = try XCTUnwrap(rows.first { $0.path == f.objectsNormal.path })
        XCTAssertEqual(objRow.kind, .buildObjects)
        let proof = try XCTUnwrap(objRow.evidence)
        XCTAssertTrue(f.inventory.unchanged(proof))
        XCTAssertFalse(rows.contains { $0.path.contains("/Products") || $0.path.contains("/XCBuildData") })

        // 15 分钟冷却窗拦截近期变更的编译对象目录。
        let normalAge = try XCTUnwrap(XcodeCacheInventory(fixture: f.home))
        XCTAssertNil(try normalAge.scan().first { $0.path == f.objectsNormal.path }?.evidence)

        // 未知文件或禁止目录使整项候选 evidence == nil。
        let unknownFiles = [
            f.objectsNormal.appendingPathComponent("notes.txt"),
            f.objectsNormal.appendingPathComponent("arm64/user.swift")
        ]
        for bad in unknownFiles {
            try Data("bad".utf8).write(to: bad, options: .withoutOverwriting)
            XCTAssertNil(try f.inventory.scan().first { $0.path == f.objectsNormal.path }?.evidence)
            try FileManager.default.removeItem(at: bad)
        }

        let archiveDir = f.objectsNormal.appendingPathComponent("ArchiveIntermediates")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: false)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.objectsNormal.path }?.evidence)
        try FileManager.default.removeItem(at: archiveDir)

        // 可执行位、软链与硬链均拒绝。
        XCTAssertEqual(chmod(f.objectFile.path, 0o755), 0)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.objectsNormal.path }?.evidence)
        XCTAssertEqual(chmod(f.objectFile.path, 0o644), 0)

        let linkTarget = f.objectsNormal.appendingPathComponent("arm64/link-Main.o")
        try FileManager.default.createSymbolicLink(at: linkTarget, withDestinationURL: f.productsFile)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.objectsNormal.path }?.evidence)
        try FileManager.default.removeItem(at: linkTarget)

        try FileManager.default.linkItem(at: f.productsFile, to: linkTarget)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.objectsNormal.path }?.evidence)
        try FileManager.default.removeItem(at: linkTarget)

        // Build / Intermediates.noindex 祖先组可写时 fail-closed（不交付 evidence）。
        let buildDir = f.intermediates.deletingLastPathComponent()
        XCTAssertEqual(chmod(buildDir.path, 0o775), 0)
        XCTAssertTrue(try f.inventory.scan().filter { $0.kind == .buildObjects }.allSatisfy { $0.evidence == nil })
        XCTAssertEqual(chmod(buildDir.path, 0o755), 0)

        // 通过正式控制器选定后若文件发生变化，confirm 返回 .retained 并保留原文件。
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，按生产要求禁选") }
        let readyRow = try XCTUnwrap(model.rows.first { $0.path == f.objectsNormal.path })
        model.select(readyRow.id, checked: true)
        model.review(readyRow.id)
        let token = try XCTUnwrap(model.prompt?.manifest.id)
        try Data(repeating: 88, count: 16_384).write(to: f.objectFile)
        await model.confirm(token)
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.objectFile.path))
    }

    func testTransactionRejectsOutOfScopePaths() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let buildDir = f.intermediates.deletingLastPathComponent()
        let productsDir = buildDir.appendingPathComponent("Products")
        let xcBuildDir = f.intermediates.appendingPathComponent("XCBuildData")
        let projectBuildDir = f.intermediates.appendingPathComponent("Fixture.build")
        let targetBuildDir = f.objectsNormal.deletingLastPathComponent()
        let archDir = f.objectsNormal.appendingPathComponent("arm64")
        for forbidden in [buildDir, productsDir, f.intermediates, xcBuildDir, projectBuildDir, targetBuildDir, archDir] {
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

    func testRealSingleBuildObjectsViaController() async throws {
        guard ProcessInfo.processInfo.environment["SG471_OPT_IN_DISPOSABLE_TRASH"] == "1"
        else { throw XCTSkip("仅在明确启用的一次性临时目录实测中使用系统废纸篓") }
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        XCTAssertEqual(model.phase, .ready)
        let selected = try XCTUnwrap(model.rows.first { $0.path == f.objectsNormal.path })
        let original = try XCTUnwrap(selected.evidence?.item.identity.fileID)
        var info = stat()
        XCTAssertEqual(lstat(f.productsFile.path, &info), 0)
        let keepProduct = info.st_ino
        model.select(selected.id, checked: true)
        model.review(selected.id)
        let prompt = try XCTUnwrap(model.prompt)
        XCTAssertEqual(prompt.manifest.items.map(\.canonicalPath), [f.objectsNormal.path])
        await model.confirm(prompt.manifest.id)
        XCTAssertEqual(model.phase, .moved)
        let target = try XCTUnwrap(model.destination)
        XCTAssertEqual(lstat(target, &info), 0)
        XCTAssertEqual(info.st_ino, original)
        XCTAssertEqual(lstat(f.objectsNormal.path, &info), -1)
        XCTAssertEqual(errno, ENOENT)
        XCTAssertEqual(lstat(f.productsFile.path, &info), 0)
        XCTAssertEqual(info.st_ino, keepProduct)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.xcBuildPrior.path))
    }

    func testBuildObjectsRowRendersBilingualLabelOffscreen() async throws {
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
            XCTAssertTrue(text.contains(english ? "compiledobjectcache" : "编译对象缓存"), text)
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

        // 从真实构建结果独立枚举定位 Objects-normal 目录，不写死 Target 目录名（兼容 Xcode 26.2 Probe.build 与 27.3 Probe-p.build）。
        let intermediatesDir = projectDerived.appendingPathComponent("Build/Intermediates.noindex")
        let allSubpaths = try FileManager.default.subpathsOfDirectory(atPath: intermediatesDir.path)
        let foundObjects = allSubpaths
            .filter { $0.hasSuffix("/Objects-normal") }
            .map { intermediatesDir.appendingPathComponent($0).path }
        XCTAssertEqual(foundObjects.count, 1, "期望唯一 Objects-normal，实际：\(foundObjects)")
        let expectedObjectsPath = try XCTUnwrap(foundObjects.first)
        let objectChildren = try FileManager.default.subpathsOfDirectory(atPath: expectedObjectsPath)
        XCTAssertTrue(objectChildren.contains { $0.hasSuffix(".o") }, "应包含真实 .o 编译产物：\(objectChildren)")

        // 1. 冷却期内默认 age=900 必须不可选。
        let cooled = try XCTUnwrap(XcodeCacheInventory(fixture: home))
        let cooledRow = try XCTUnwrap(try cooled.scan().first { $0.path == expectedObjectsPath })
        XCTAssertEqual(cooledRow.kind, .buildObjects)
        XCTAssertNil(cooledRow.evidence)

        // 2. 冷却期满足后（age: 0），未删减的真实 xcodebuild 产出的 Objects-normal 必须可核验并可选，
        // 且绝不列出 Build/Products 或 XCBuildData。
        let readyInventory = try XCTUnwrap(XcodeCacheInventory(fixture: home, age: 0))
        let rows = try readyInventory.scan()
        XCTAssertFalse(rows.contains { $0.path.contains("/Products") || $0.path.contains("/XCBuildData") })
        let objRow = try XCTUnwrap(rows.first { $0.path == expectedObjectsPath })
        XCTAssertEqual(objRow.kind, .buildObjects)
        let evidence = try XCTUnwrap(objRow.evidence, "Objects-normal 存在未覆盖产物：\(objectChildren)")
        XCTAssertGreaterThan(evidence.allocated, 0)
        XCTAssertTrue(readyInventory.unchanged(evidence))

        // 3. 插入未知文件后整项立即不可选，移除后恢复。
        let unknown = URL(fileURLWithPath: expectedObjectsPath).appendingPathComponent("notes.txt")
        try Data("unknown".utf8).write(to: unknown, options: .withoutOverwriting)
        XCTAssertNil(try readyInventory.scan().first { $0.path == expectedObjectsPath }?.evidence)
        try FileManager.default.removeItem(at: unknown)
        XCTAssertNotNil(try readyInventory.scan().first { $0.path == expectedObjectsPath }?.evidence)
    }

    func testBuildObjectsBudgetOverflowPreservesLegacyCategoriesAndMarksIncomplete() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        for targetName in ["Alpha", "Beta", "Gamma"] {
            let file = f.intermediates.appendingPathComponent(
                "Fixture.build/Debug/\(targetName).build/Objects-normal/arm64/\(targetName).o"
            )
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 71, count: 16_384).write(to: file, options: .withoutOverwriting)
        }

        // A. 对象行数超限：旧模块缓存与索引仍完整可选，对象类别明确标记不完整且不超过上限。
        let rowLimited = try XCTUnwrap(XcodeCacheInventory(fixture: f.home, age: 0, objectRowLimit: 1))
        let rowOut = try rowLimited.scanDetailed()
        XCTAssertTrue(rowOut.buildObjectsIncomplete)
        XCTAssertNotNil(rowOut.rows.first { $0.path == f.modules.path }?.evidence)
        XCTAssertNotNil(rowOut.rows.first { $0.path == f.index.path }?.evidence)
        XCTAssertLessThanOrEqual(rowOut.rows.filter { $0.kind == .buildObjects }.count, 1)

        // B. 对象树节点预算耗尽：旧类别仍完整可选，且不返回任何漏验而可执行的对象行。
        let treeLimited = try XCTUnwrap(XcodeCacheInventory(fixture: f.home, age: 0, objectTreeLimit: 1))
        let treeOut = try treeLimited.scanDetailed()
        XCTAssertTrue(treeOut.buildObjectsIncomplete)
        XCTAssertNotNil(treeOut.rows.first { $0.path == f.modules.path }?.evidence)
        XCTAssertNotNil(treeOut.rows.first { $0.path == f.index.path }?.evidence)
        XCTAssertTrue(treeOut.rows.filter { $0.kind == .buildObjects }.allSatisfy { $0.evidence == nil })

        // C. 对象枚举预算超限：旧类别仍完整可选，对象类别标记不完整。
        let scanLimited = try XCTUnwrap(XcodeCacheInventory(fixture: f.home, age: 0, objectScanLimit: 2))
        let scanOut = try scanLimited.scanDetailed()
        XCTAssertTrue(scanOut.buildObjectsIncomplete)
        XCTAssertNotNil(scanOut.rows.first { $0.path == f.modules.path }?.evidence)
        XCTAssertNotNil(scanOut.rows.first { $0.path == f.index.path }?.evidence)

        // D. 控制器与视图中英文离屏渲染正确展示不完整提示与旧类别行。
        let model = DeveloperCacheCleanupController(inventory: rowLimited, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，跳过就绪视图渲染") }
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.buildObjectsIncomplete)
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
            XCTAssertTrue(text.contains(english ? "listispartial" : "列表不完整"), text)
            XCTAssertTrue(text.contains(english ? "modulecache" : "模块缓存"), text)
        }
    }
}
#endif
