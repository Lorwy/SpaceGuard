import os
import Darwin
import Foundation
import XCTest
import SpaceGuardCore
import SpaceGuardScanner
@testable import SpaceGuardApp

final class ReclaimIndexTests: XCTestCase {
    private struct Mover: AppTrashMoving {
        let root: URL
        func moveToTrash(at url: URL) throws -> URL {
            let output = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: output)
            return output
        }
    }
    private func fixture(_ body: (URL, ReclaimIndex) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/sg-index-" + UUID().uuidString)
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = SpaceReclaimScanner(homeDirectory: home, temporaryDirectory: root.appendingPathComponent("tmp"), throttled: false)
        try body(home, ReclaimIndex(url: root.appendingPathComponent("db/store.sqlite"), scanner: scanner))
    }

    func testPagedResumeIncrementAndConfirmedCleanup() throws {
        try fixture { home, index in
            let cache = home.appendingPathComponent("Library/Caches/org.example.demo")
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for i in 0..<301 { try Data(repeating: 4, count: 4096).write(to: cache.appendingPathComponent(String(i))) }
            try index.scan(root: home.path, threshold: 1, mode: .full) { _ in }
            let page = try index.page(tab: 1, offset: 300)
            XCTAssertEqual(page.counts, [1,301,1])
            XCTAssertEqual(page.result.largeFiles.count, 1)
            try Data([7]).write(to: cache.appendingPathComponent("extra"))
            try index.scan(root: home.path, threshold: 1, mode: .changes([cache.path])) { _ in }
            let changed = try index.page(tab: 2)
            XCTAssertEqual(changed.counts, [1,302,1])
            try index.scan(root: home.path, threshold: 1, mode: .full) { _ in }
            XCTAssertEqual(try index.page(tab: 2).bytes, changed.bytes)
            let selection = ReclaimIndex.Selection(categories: [cache.path],large: [cache.path + "/1"],directories: [cache.path])
            XCTAssertEqual(try index.freeze(selection).count, 302)
            let newer = cache.appendingPathComponent("late")
            try Data([3]).write(to: newer)
            try Data([5]).write(to: cache.appendingPathComponent("1"))
            let reopened = ReclaimIndex(url: index.url, scanner: index.scanner)
            XCTAssertEqual(try reopened.job()?.phase, "confirm")
            XCTAssertEqual(try reopened.pending().count, 302)
            let cleaner = SpaceReclaimCleaner(homeDirectory: home, trashMover: Mover(root: home.deletingLastPathComponent()))
            let report = try reopened.clean(using: cleaner, batchSize: 64) { _ in }
            XCTAssertEqual(report.partialCount, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted(), ["1","late"])
            XCTAssertEqual(try reopened.pending().count, 0)
        }
    }

    func testStressBeyond450k() throws {
        guard ProcessInfo.processInfo.environment["SG_INDEX_STRESS"] == "1" else { throw XCTSkip("按需运行磁盘压力夹具") }
        try fixture { home, index in
            let count = 450_001
            let dir = home.appendingPathComponent("wide")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fd = open(dir.path, O_DIRECTORY | O_RDONLY)
            XCTAssertGreaterThanOrEqual(fd,0)
            defer { _ = close(fd) }
            for i in 0..<count {
                let file = openat(fd, String(i), O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard file >= 0 else { throw POSIXError(.EIO) }
                _ = close(file)
            }
            let nested = dir.appendingPathComponent("last")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data(repeating: 1,count: 4096).write(to: nested.appendingPathComponent("needle"))
            try index.scan(root: home.path, threshold: 1, mode: .full) { _ in }
            let page = try index.page(tab: 1)
            XCTAssertEqual(page.result.visitedEntries, count + 3)
            XCTAssertEqual(page.result.largeFiles.first?.name, "needle")
            print("INDEX_STRESS visited=\(page.result.visitedEntries) hits=\(page.matches)")
        }
    }
}

extension ReclaimIndexTests {
    func testInterruptedDirectoryAndCleanupRestart() throws {
        try fixture { home, index in
            for i in 0..<144 {
                let sub = home.appendingPathComponent("dir-\(i)")
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try Data(repeating: 1,count: 4096).write(to: sub.appendingPathComponent("file"))
            }
            let interrupted = Task.detached {
                var scanner = index.scanner
                let steps = OSAllocatedUnfairLock(initialState: 0)
                scanner.checkpoint = {
                    if steps.withLock({ $0 += 1; return $0 }) == 2 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                let worker = ReclaimIndex(url: index.url, scanner: scanner)
                try worker.scan(root: home.path, threshold: 1, mode: .full, progress: { _ in })
            }
            let done = DispatchSemaphore(value: 0)
            Task.detached { _ = await interrupted.result; done.signal() }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            XCTAssertEqual(try index.job()?.phase, "scan")
            XCTAssertEqual(try index.access { try $0.number("SELECT count(*) FROM dirs WHERE pending=0") }, 1)
            try index.scan(root: home.path, threshold: 1, mode: .resume, progress: { _ in })
            let first = try index.page(tab: 1)
            XCTAssertEqual(first.counts[1], 144)
            let selection = ReclaimIndex.Selection(large: Set(first.result.largeFiles.map(\.path)))
            XCTAssertEqual(try index.freeze(selection).count, 100)
            let cleaner = SpaceReclaimCleaner(homeDirectory: home, trashMover: Mover(root: home.deletingLastPathComponent()))
            let partial = Task.detached {
                try index.clean(using: cleaner, batchSize: 13) { _ in withUnsafeCurrentTask { $0?.cancel() } }
            }
            Task.detached { _ = await partial.result; done.signal() }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            let reopened = ReclaimIndex(url: index.url, scanner: index.scanner)
            XCTAssertEqual(try reopened.job()?.phase, "clean")
            XCTAssertEqual(try reopened.pending().count, 87)
            let report = try reopened.clean(using: cleaner) { _ in }
            XCTAssertTrue(report.isAllSucceeded)
            XCTAssertEqual(try reopened.pending().processed, 100)
        }
    }

    func testWrongVolumeAndUnwritableIndexFailClosed() throws {
        try fixture { home, index in
            try index.scan(root: home.path, threshold: 1, mode: .full, progress: { _ in })
            try index.access { db in try db.exec("UPDATE job SET phase='scan',uuid='different'") }
            XCTAssertThrowsError(try index.scan(root: home.path, threshold: 1, mode: .resume, progress: { _ in }))
            let link = home.appendingPathComponent("fake.sqlite")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: index.url)
            let invalid = ReclaimIndex(url: link, scanner: index.scanner)
            XCTAssertThrowsError(try invalid.scan(root: home.path, threshold: 1, mode: .full, progress: { _ in }))
            XCTAssertEqual(try index.job()?.uuid, "different")
        }
    }
}

extension ReclaimIndexTests {
    @MainActor
    func testControllerRestoresPendingConfirmationAndPaginates() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/sg-ui-index-" + UUID().uuidString)
        let home = root.appendingPathComponent("Home")
        let cache = home.appendingPathComponent("Library/Caches/org.example.fixture")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<102 {
            try Data(repeating: 7,count: 16384).write(to: cache.appendingPathComponent(String(i)))
        }
        let scanner = SpaceReclaimScanner(homeDirectory: home, temporaryDirectory: root.appendingPathComponent("temp"), throttled: false)
        let cleaner = SpaceReclaimCleaner(homeDirectory: home, trashMover: Mover(root: root))
        let url = root.appendingPathComponent("state/index.sqlite")
        func make() -> SpaceReclaimController {
            SpaceReclaimController(scanner: scanner, cleaner: cleaner, stateStore: InMemorySpaceReclaimStateStore(), indexURL: url)
        }
        func waitUntil(_ predicate: () -> Bool) async throws {
            for _ in 0..<500 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("等待状态切换超时")
        }
        let controller = make()
        controller.chooseCustomScanRoot(home)
        try await waitUntil { controller.phase == .ready && controller.scanResult?.wasTruncated == false }
        controller.setReclaimSelected(cache.path, isSelected: true)
        controller.requestCleanConfirmation()
        try await waitUntil { controller.phase == .confirming }
        XCTAssertEqual(controller.preview?.count,102)
        let first = controller.planPaths
        XCTAssertEqual(first.count, 100)
        controller.showPlanPage(100)
        try await waitUntil { controller.planOffset == 100 }
        XCTAssertEqual(Set(first + controller.planPaths).count, 102)
        let fresh = make()
        XCTAssertTrue(fresh.restorePersistedStateIfAvailable())
        try await waitUntil { fresh.phase == .confirming }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).count,102)
        let late = cache.appendingPathComponent("late")
        try Data([4]).write(to: late)
        fresh.confirmCleanSelected()
        try await waitUntil { fresh.phase == .finished }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path),["late"])
        XCTAssertEqual(fresh.report?.isAllSucceeded,true)
    }
}

extension ReclaimIndexTests {
    func testSQLiteFullRollsBackAndKeepsLastCheckpoint() throws {
        try fixture { home, index in
            try index.scan(root: home.path, threshold: 1, mode: .full, progress: { _ in })
            try index.access { db in
                let pages = try db.number("PRAGMA page_count")
                try db.exec("PRAGMA max_page_count=\(pages)")
                XCTAssertThrowsError(try db.transaction {
                    try db.exec("UPDATE job SET phase='broken'; CREATE TABLE overflow(payload BLOB); INSERT INTO overflow VALUES(zeroblob(1048576))")
                })
            }
            XCTAssertEqual(try index.job()?.phase, "ready")
        }
    }

    func testIndexedCleanupOver4096AndNoLateEntries() throws {
        try fixture { home, index in
            let folder = home.appendingPathComponent("wide")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for i in 0..<4097 {
                try Data([2]).write(to: folder.appendingPathComponent("entry-\(i)"))
            }
            try index.scan(root: home.path, threshold: 1, mode: .full, progress: { _ in })
            let plan = try index.freeze(.init(directories: [folder.path]))
            XCTAssertEqual(plan.count,4097)
            try Data([4]).write(to: folder.appendingPathComponent("late"))
            let cleaner = SpaceReclaimCleaner(homeDirectory: home, trashMover: Mover(root: home.deletingLastPathComponent()))
            let report = try index.clean(using: cleaner) { _ in }
            XCTAssertTrue(report.isAllSucceeded)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["late"])
        }
    }
}
