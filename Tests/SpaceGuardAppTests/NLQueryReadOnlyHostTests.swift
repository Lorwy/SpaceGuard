import AppKit
import Darwin
import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest

/// 设置页自然语言只读筛选真实目录宿主页测试。
final class NLQueryReadOnlyHostTests: XCTestCase {
    @MainActor
    func testSelectedDirectoryNLQueryIndexScansRealTempDirectoryAndFiltersWithPaging() async throws {
        let rawTemp = FileManager.default.temporaryDirectory.path
        let realTempPtr = try XCTUnwrap(realpath(rawTemp, nil))
        defer { free(realTempPtr) }
        let tempRoot = URL(fileURLWithPath: String(cString: realTempPtr), isDirectory: true)
            .appendingPathComponent("spaceguard-nlquery-\(UUID().uuidString)", isDirectory: true)
        let cachesDir = tempRoot.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bigPayload = Data(repeating: 0x41, count: 1_500_000)
        for index in 1...4 {
            try bigPayload.write(to: cachesDir.appendingPathComponent("blob-\(index).cache"))
        }

        let vm = NLQueryReadOnlyHostViewModel(homeDirectory: tempRoot.path)
        XCTAssertTrue(vm.usesLocalDirectoryPicker)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.indexedRootPath)

        // 未开启开关时拒绝执行
        await vm.runQuery(locale: .zhHans)
        XCTAssertNotNil(vm.errorMessage)

        await vm.buildIndex(for: tempRoot)
        XCTAssertEqual(vm.indexedRootPath, tempRoot.path)
        XCTAssertEqual(vm.indexSummary?.coverage, .complete)
        XCTAssertEqual(vm.indexSummary?.wasTruncated, false)

        await vm.setEnabled(true)
        vm.queryText = "查找缓存 且 至少占用1 MiB 且 最多10条"
        await vm.runQuery(locale: .zhHans)

        guard case let .matched(firstPage) = vm.outcome else {
            return XCTFail("真实目录索引筛选应命中记录，实际为：\(String(describing: vm.outcome)), 错误：\(String(describing: vm.errorMessage))")
        }
        XCTAssertGreaterThanOrEqual(firstPage.totalMatchedInSnapshot, 4)
        XCTAssertEqual(firstPage.items.count, NLQueryReadOnlyHostViewModel.defaultPageSize)
        XCTAssertTrue(firstPage.hasMoreWithinLimit)

        await vm.goToNextPage(locale: .zhHans)
        guard case let .matched(secondPage) = vm.outcome else {
            return XCTFail("翻页应返回第二页")
        }
        XCTAssertEqual(secondPage.offset, NLQueryReadOnlyHostViewModel.defaultPageSize)

        await vm.setEnabled(false)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
    }

    @MainActor
    func testTruncatedDirectoryIndexDowngradesCoverageAndPreventsFalseEmptyOrCompleteRankingConclusions() async throws {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let homePath = "/Users/nlquery-truncation-test"

        // 场景 A：前 3 个为 4 KiB 小缓存，第 4 个（截断之外）为 50 MiB 大缓存 -> 大文件筛选空命中但绝不能标为 .complete
        let dirA = URL(fileURLWithPath: "\(homePath)/Library/Caches/DirA", isDirectory: true)
        let entriesA = [
            makeScannedEntry(path: "\(dirA.path)/small-1.cache", fileID: 101, allocatedBytes: 4_096),
            makeScannedEntry(path: "\(dirA.path)/small-2.cache", fileID: 102, allocatedBytes: 4_096),
            makeScannedEntry(path: "\(dirA.path)/small-3.cache", fileID: 103, allocatedBytes: 4_096),
            makeScannedEntry(path: "\(dirA.path)/giant-outside-cap.cache", fileID: 104, allocatedBytes: 50 * 1_048_576)
        ]
        let vmA = NLQueryReadOnlyHostViewModel(
            homeDirectory: homePath,
            maxIndexedRecords: 3,
            runDirectoryScan: { url in Self.makeCompletedScanResult(rootPath: url.path, entries: entriesA) }
        )
        await vmA.buildIndex(for: dirA)
        XCTAssertEqual(vmA.indexSummary?.wasTruncated, true)
        XCTAssertEqual(vmA.indexSummary?.indexedRecordCount, 3)
        XCTAssertEqual(vmA.indexSummary?.observedEntryCount, 4)
        XCTAssertEqual(vmA.indexSummary?.coverage, .unknown)

        await vmA.setEnabled(true)
        vmA.queryText = "查找缓存 且 至少占用10 MiB 且 最多10条"
        await vmA.runQuery(locale: .zhHans)

        guard case let .noMatches(_, coverageA) = vmA.outcome else {
            return XCTFail("大文件在截断之外时应落入 .noMatches，实际为：\(String(describing: vmA.outcome))")
        }
        XCTAssertNotEqual(coverageA, .complete)

        let viewA = NLQueryReadOnlyHostView(localization: localization, viewModel: vmA)
        localization.setPreference(.zhHans)
        let warningZhA = try XCTUnwrap(viewA.currentCoverageWarning)
        XCTAssertTrue(warningZhA.contains("截断"))
        localization.setPreference(.en)
        let warningEnA = try XCTUnwrap(viewA.currentCoverageWarning)
        XCTAssertTrue(warningEnA.contains("truncated"))

        // 场景 B：前 3 个为 2 MiB，第 4 个（截断之外）为 50 MiB -> 排名结果绝不可标为 .complete
        let dirB = URL(fileURLWithPath: "\(homePath)/Library/Caches/DirB", isDirectory: true)
        let entriesB = [
            makeScannedEntry(path: "\(dirB.path)/mid-1.cache", fileID: 201, allocatedBytes: 2 * 1_048_576),
            makeScannedEntry(path: "\(dirB.path)/mid-2.cache", fileID: 202, allocatedBytes: 2 * 1_048_576),
            makeScannedEntry(path: "\(dirB.path)/mid-3.cache", fileID: 203, allocatedBytes: 2 * 1_048_576),
            makeScannedEntry(path: "\(dirB.path)/largest-outside-cap.cache", fileID: 204, allocatedBytes: 50 * 1_048_576)
        ]
        let vmB = NLQueryReadOnlyHostViewModel(
            homeDirectory: homePath,
            maxIndexedRecords: 3,
            runDirectoryScan: { url in Self.makeCompletedScanResult(rootPath: url.path, entries: entriesB) }
        )
        await vmB.buildIndex(for: dirB)
        await vmB.setEnabled(true)
        vmB.queryText = "查找缓存 且 至少占用1 MiB 且 按占用从大到小 且 最多10条"
        await vmB.runQuery(locale: .zhHans)

        guard case let .matched(pageB) = vmB.outcome else {
            return XCTFail("前 3 项应命中，实际为：\(String(describing: vmB.outcome))")
        }
        XCTAssertNotEqual(pageB.coverage, .complete)
        XCTAssertTrue(vmB.isCurrentIndexTruncated)

        let viewB = NLQueryReadOnlyHostView(localization: localization, viewModel: vmB)
        localization.setPreference(.zhHans)
        XCTAssertNotNil(viewB.currentCoverageWarning)
        localization.setPreference(.en)
        XCTAssertNotNil(viewB.currentCoverageWarning)

        // 场景 C：查询加载阶段再次超出 maxRecords 时绝不沿用 .complete
        let entriesC = (1...5).map { idx in
            makeScannedEntry(path: "\(dirB.path)/item-\(idx).cache", fileID: UInt64(300 + idx), allocatedBytes: 4_096)
        }
        let storeC = SelectedDirectoryNLQueryIndexStore(
            homeDirectory: homePath,
            maxIndexedRecords: 10,
            runDirectoryScan: { url in Self.makeCompletedScanResult(rootPath: url.path, entries: entriesC) }
        )
        try await storeC.beginIndexBuild(generation: 1)
        let summaryC = try await storeC.scanAndBuildIndex(at: dirB, generation: 1)
        XCTAssertEqual(summaryC.coverage, .complete)
        let limitedSnapshot = try await storeC.loadReadOnlySnapshot(maxRecords: 3)
        XCTAssertEqual(limitedSnapshot.records.count, 4)
        XCTAssertEqual(limitedSnapshot.coverage, .unknown)
    }

    @MainActor
    func testDirectorySwitchBlocksQueriesDuringRebuildAndAfterFailureOrCancellation() async throws {
        let homePath = "/Users/nlquery-switch-test"
        let dirA = URL(fileURLWithPath: "\(homePath)/Library/Caches/DirA", isDirectory: true)
        let dirB = URL(fileURLWithPath: "\(homePath)/Library/Caches/DirB", isDirectory: true)
        let dirC = URL(fileURLWithPath: "\(homePath)/Library/Logs/DirC", isDirectory: true)

        final class ScanGate: @unchecked Sendable {
            private let lock = NSLock()
            private var startWaiter: CheckedContinuation<Void, Never>?
            private var resumeWaiter: CheckedContinuation<Result<ScanResult, Error>, Never>?
            private var cancelled = false

            func waitForBStart() async {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    startWaiter = continuation
                    lock.unlock()
                }
            }

            func suspendBScan() async throws -> ScanResult {
                try Task.checkCancellation()
                let result: Result<ScanResult, Error> = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        lock.lock()
                        resumeWaiter = continuation
                        let waiter = startWaiter
                        startWaiter = nil
                        lock.unlock()
                        waiter?.resume()
                    }
                } onCancel: {
                    self.lock.lock()
                    self.cancelled = true
                    let waiter = self.resumeWaiter
                    self.resumeWaiter = nil
                    self.lock.unlock()
                    waiter?.resume(returning: .failure(CancellationError()))
                }
                return try result.get()
            }

            func failB(_ error: Error) {
                lock.lock()
                let waiter = resumeWaiter
                resumeWaiter = nil
                lock.unlock()
                waiter?.resume(returning: .failure(error))
            }
        }

        let gate = ScanGate()
        let vm = NLQueryReadOnlyHostViewModel(
            homeDirectory: homePath,
            runDirectoryScan: { url in
                if url == dirA {
                    return Self.makeCompletedScanResult(
                        rootPath: url.path,
                        entries: [Self.makeScannedEntry(path: "\(url.path)/a.cache", fileID: 1, allocatedBytes: 2 * 1_048_576)]
                    )
                }
                if url == dirB {
                    return try await gate.suspendBScan()
                }
                return Self.makeCompletedScanResult(
                    rootPath: url.path,
                    entries: [Self.makeScannedEntry(path: "\(url.path)/c.log", fileID: 3, allocatedBytes: 3 * 1_048_576)]
                )
            }
        )

        // 1. A 构建成功并可查询
        await vm.setEnabled(true)
        await vm.buildIndex(for: dirA)
        XCTAssertEqual(vm.indexedRootPath, dirA.path)
        vm.queryText = "查找缓存 且 至少占用1 MiB 且 最多10条"
        await vm.runQuery(locale: .zhHans)
        guard case let .matched(pageA) = vm.outcome else {
            return XCTFail("目录 A 应查询成功")
        }
        XCTAssertEqual(pageA.items.count, 1)

        // 2. 启动 B 重建，重建中禁止查询旧目录 A
        let bStartTask = Task { await gate.waitForBStart() }
        let buildBTask = Task { await vm.buildIndex(for: dirB) }
        await bStartTask.value

        XCTAssertTrue(vm.isIndexing)
        XCTAssertNil(vm.indexedRootPath)
        XCTAssertNil(vm.indexSummary)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertNotNil(vm.errorMessage)

        // 3. B 失败后，依然绝不回退查询旧目录 A
        gate.failB(SpaceGuardError.permissionDenied(path: dirB.path, errnoCode: EACCES))
        await buildBTask.value
        XCTAssertFalse(vm.isIndexing)
        XCTAssertNil(vm.indexedRootPath)
        XCTAssertNotNil(vm.errorMessage)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertNotNil(vm.errorMessage)

        // 4. A 再次成功后，发起 B 重建并在挂起中取消 B，取消后同样绝不查询旧目录 A
        await vm.buildIndex(for: dirA)
        XCTAssertEqual(vm.indexedRootPath, dirA.path)
        let bCancelStartTask = Task { await gate.waitForBStart() }
        let cancelBuildBTask = Task { await vm.buildIndex(for: dirB) }
        await bCancelStartTask.value
        cancelBuildBTask.cancel()
        await cancelBuildBTask.value

        XCTAssertFalse(vm.isIndexing)
        XCTAssertNil(vm.indexedRootPath)
        XCTAssertNotNil(vm.errorMessage)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertNotNil(vm.errorMessage)

        // 5. 切换到 C 构建成功后仅能查询 C 的记录
        await vm.buildIndex(for: dirC)
        XCTAssertEqual(vm.indexedRootPath, dirC.path)
        vm.queryText = "查找日志 且 至少占用1 MiB 且 最多10条"
        await vm.runQuery(locale: .zhHans)
        guard case let .matched(pageC) = vm.outcome else {
            return XCTFail("目录 C 应查询成功，实际为：\(String(describing: vm.outcome)), 错误：\(String(describing: vm.errorMessage))")
        }
        XCTAssertEqual(pageC.items.count, 1)
        XCTAssertEqual(pageC.items.first?.category, .userLibraryLogs)
    }

    @MainActor
    func testNLQueryHostViewMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let vm = NLQueryReadOnlyHostViewModel()
            let view = NLQueryReadOnlyHostView(localization: localization, viewModel: vm)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    private static func makeScannedEntry(path: String, fileID: UInt64, allocatedBytes: Int64) -> ScannedEntry {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let node = FileNode(
            name: URL(fileURLWithPath: path).lastPathComponent,
            path: path,
            identity: FileIdentity(volumeID: 1, fileID: fileID),
            fileType: .regularFile,
            size: SizeMetrics(logicalBytes: allocatedBytes, allocatedBytes: allocatedBytes),
            timestamps: TimestampSet(createdAt: now, modifiedAt: now, firstSeenAt: now),
            lastSeenAt: now,
            permissionState: .accessible
        )
        return ScannedEntry(
            node: node,
            linkCount: 1,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )
    }

    private func makeScannedEntry(path: String, fileID: UInt64, allocatedBytes: Int64) -> ScannedEntry {
        Self.makeScannedEntry(path: path, fileID: fileID, allocatedBytes: allocatedBytes)
    }

    private static func makeCompletedScanResult(rootPath: String, entries: [ScannedEntry]) -> ScanResult {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let total = entries.reduce(Int64(0)) { $0 + max(0, $1.node.size.allocatedBytes) }
        return ScanResult(
            scanID: nil,
            rootPath: rootPath,
            rootVolumeID: 1,
            status: .completed,
            coverageScope: .complete,
            coverageReasons: [],
            startedAt: now,
            finishedAt: now,
            entries: entries,
            snapshots: [],
            gaps: [],
            totalLogicalBytes: total,
            deduplicatedAllocatedBytes: total,
            estimatedReclaimableBytes: total,
            knownReclaimableBytes: total,
            hasUnknownReclaimableItems: false,
            inaccessibleCount: 0,
            datalessFileCount: 0,
            datalessSkippedCount: 0,
            datalessUnknownCount: 0,
            volumeBoundaryCount: 0,
            symlinkSkippedCount: 0,
            zeroByteFileCount: 0,
            hardLinkDuplicateCount: 0
        )
    }
}
