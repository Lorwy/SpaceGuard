import Foundation
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import Testing

struct SelectedCacheNameObservationTests {
    private typealias Source = SelectedCacheNameObservation
    private let home = "/Synthetic/Users/tester"
    private let bundle = "com.example.editor"
    private let uuid = UUID()
    private var root: String { home + "/Library/Caches" }

    @Test func reportsOneExactNameOnlyAndCannotRunTwice() async {
        let source = makeSource(entries: [entry(bundle), entry(bundle + ".other")])
        guard case let .unverifiedNameMatch(match) = await source.observe() else {
            Issue.record("应返回未核实名匹配")
            return
        }
        #expect(match.name == bundle)
        #expect(match.path == root + "/" + bundle)
        #expect(match.root == rootObservation())
        #expect(match.identity == entry(bundle).identity)
        #expect(await source.observe() == .invalidated)
        let second = makeSource(entries: [entry(bundle)])
        if case let .unverifiedNameMatch(other) = await second.observe() {
            #expect(match.generation != other.generation)
        } else {
            Issue.record("新确认会话应独立获得未核实名匹配")
        }
    }

    @Test func similarAndCaseDifferentNamesAreValidNoMatches() async {
        #expect(await makeSource(entries: [entry(bundle + ".backup"), entry(bundle.uppercased())]).observe() == .empty)
        #expect(await makeSource(entries: []).observe() == .empty)
    }

    @Test func missingConfirmationAndDifferentRootDoNotCallProvider() async {
        let denylist = HardcodedDenylist(homeDirectory: home)
        let unavailable = Source(bundleID: nil, directory: URL(fileURLWithPath: root), denylist: denylist) { _ in
            Issue.record("缺 App 确认时不应打开来源")
            throw CocoaError(.fileReadNoPermission)
        }
        let other = Source(
            bundleID: bundle, directory: URL(fileURLWithPath: root.lowercased()), denylist: denylist
        ) { _ in
            Issue.record("字节路径不相同时不应打开来源")
            throw CocoaError(.fileReadNoPermission)
        }
        #expect(await unavailable.observe() == .unavailable)
        #expect(await other.observe() == .unavailable)
    }

    @Test func missingOrChangedPostObservationDoesNotPublishSnapshot() async {
        for final in [nil, rootObservation(volumeUUID: UUID())] {
            let sequence = RootSequence(values: [rootObservation(), final])
            let entries = [entry(bundle)]
            let source = Source(
                bundleID: bundle, directory: URL(fileURLWithPath: root), denylist: .init(homeDirectory: home)
            ) { _ in .init(observeRoot: { sequence.next() }, listDirectChildren: { entries }) }
            #expect(await source.observe() == .invalidated)
        }
    }

    @Test func coverageProblemsStayDistinctFromValidEmpty() async {
        #expect(await makeSource(entries: nil).observe() == .incomplete)
        #expect(await makeSource(entries: [entry(bundle, local: false)]).observe() == .incomplete)
        #expect(await makeSource(entries: [entry(bundle), entry(bundle)]).observe() == .incomplete)
        #expect(await makeSource(entries: Array(repeating: entry(bundle), count: 4_097)).observe() == .incomplete)
    }

    @Test func alreadyCancelledTaskNeverOpensSource() async {
        let source = Source(bundleID: bundle, directory: URL(fileURLWithPath: root), denylist: .init(homeDirectory: home)) { _ in
            Issue.record("取消后不应打开来源")
            throw CocoaError(.fileReadNoPermission)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await source.observe()
        }
        #expect(await task.value == .cancelled)
    }

    @Test func cancellationDuringListingDiscardsAnExactMatch() async {
        let info = rootObservation()
        let match = entry(bundle)
        let source = Source(
            bundleID: bundle, directory: URL(fileURLWithPath: root), denylist: .init(homeDirectory: home)
        ) { _ in
            .init(observeRoot: { info }, listDirectChildren: {
                withUnsafeCurrentTask { $0?.cancel() }
                return [match]
            })
        }
        // 只取消单次观察，保留测试任务来核对返回值和来源已消费状态。
        let observation = Task { await source.observe() }
        let outcome = await observation.value
        #expect(observation.isCancelled)
        #expect(outcome == .cancelled)
        #expect(await source.observe() == .invalidated)
    }

    @Test func realMetadataSamplerObservesOnlyOneLayerOfDisposableCacheRoot() async throws {
        let temporaryHome = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryHome, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporaryHome) }
        let cache = temporaryHome.appendingPathComponent("Library/Caches")
        let sibling = cache.appendingPathComponent("Unrelated")
        try FileManager.default.createDirectory(
            at: sibling.appendingPathComponent(bundle), withIntermediateDirectories: true
        )
        let denylist = HardcodedDenylist(homeDirectory: temporaryHome.path)
        let onlyNested = Source(bundleID: bundle, directory: cache, denylist: denylist, open: Source.openDefaultSampler)
        #expect(await onlyNested.observe() == .empty)

        let direct = cache.appendingPathComponent(bundle)
        try FileManager.default.createDirectory(at: direct, withIntermediateDirectories: false)
        let selected = Source(bundleID: bundle, directory: cache, denylist: denylist, open: Source.openDefaultSampler)
        guard case let .unverifiedNameMatch(match) = await selected.observe() else {
            Issue.record("隔离缓存根中的直接同名目录应获得未核实观测")
            return
        }
        #expect(match.path == direct.path)
        #expect(match.root.path == cache.path)
        #expect(match.root.identity.fileID != 0)
        var observed = stat()
        try #require(lstat(direct.path, &observed) == 0)
        #expect(match.identity.fileID == UInt64(observed.st_ino))
        #expect(match.identity.volumeID == UInt64(UInt32(bitPattern: observed.st_dev)))
    }

    @Test func protectedCandidateShortCircuitsBeforeOpeningOrListing() async {
        let denylist = HardcodedDenylist(homeDirectory: home)
        let counters = CallCounters()
        for protectedID in ["com.tencent.xinWeChat", "com.tencent.xinwechat"] {
            for hasEntry in [false, true] {
                counters.reset()
                let info = rootObservation()
                let candidate = ListingEntryFixture.directory(root: root, name: protectedID)
                let source = Source(
                    bundleID: protectedID,
                    directory: URL(fileURLWithPath: root, isDirectory: true),
                    denylist: denylist
                ) { _ in
                    counters.recordOpen()
                    return .init(
                        observeRoot: {
                            counters.recordObserveRoot()
                            return info
                        },
                        listDirectChildren: {
                            counters.recordList()
                            return hasEntry ? [candidate] : []
                        }
                    )
                }
                #expect(await source.observe() == .protected)
                #expect(counters.openCount == 0)
                #expect(counters.observeRootCount == 0)
                #expect(counters.listCount == 0)
                #expect(await source.observe() == .invalidated)
            }
        }
    }

    @Test func invalidOrUnconfirmedInputWithProtectedBundleIDReturnsUnavailableWithoutOpening() async throws {
        let denylist = HardcodedDenylist(homeDirectory: home)
        let remoteURL = try #require(URL(string: "file://remote/Library/Caches"))
        let invalidDirectories: [URL?] = [
            nil,
            remoteURL,
            URL(fileURLWithPath: root + "/nested", isDirectory: true),
            URL(fileURLWithPath: "/Synthetic/Other/Library/Caches", isDirectory: true)
        ]
        for directory in invalidDirectories {
            let counters = CallCounters()
            let source = Source(bundleID: "com.tencent.xinWeChat", directory: directory, denylist: denylist) { _ in
                counters.recordOpen()
                throw CocoaError(.fileReadNoPermission)
            }
            #expect(await source.observe() == .unavailable)
            #expect(counters.openCount == 0)
        }
    }

    private enum ListingEntryFixture {
        static func directory(root: String, name: String) -> Source.ListingEntry {
            .init(
                name: name,
                path: root + "/" + name,
                identity: .init(volumeID: 1, fileID: 99),
                fileType: .directory,
                isLocalAccessible: true
            )
        }
    }

    private final class CallCounters: @unchecked Sendable {
        private let lock = NSLock()
        private var opens = 0
        private var observes = 0
        private var lists = 0

        var openCount: Int { lock.withLock { opens } }
        var observeRootCount: Int { lock.withLock { observes } }
        var listCount: Int { lock.withLock { lists } }

        func reset() {
            lock.withLock {
                opens = 0
                observes = 0
                lists = 0
            }
        }

        func recordOpen() { lock.withLock { opens += 1 } }
        func recordObserveRoot() { lock.withLock { observes += 1 } }
        func recordList() { lock.withLock { lists += 1 } }
    }

    private func makeSource(entries: [Source.ListingEntry]?) -> Source {
        let info = rootObservation()
        return Source(bundleID: bundle, directory: URL(fileURLWithPath: root), denylist: .init(homeDirectory: home)) { _ in
            .init(observeRoot: { info }, listDirectChildren: { entries })
        }
    }

    private func rootObservation(volumeUUID: UUID? = nil) -> Source.RootObservation {
        .init(path: root, identity: .init(volumeID: 1, fileID: 10), volumeUUID: volumeUUID ?? uuid)
    }

    private func entry(_ name: String, local: Bool = true) -> Source.ListingEntry {
        .init(name: name, path: root + "/" + name, identity: .init(volumeID: 1, fileID: 11),
              fileType: .directory, isLocalAccessible: local)
    }

    private final class RootSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Source.RootObservation?]

        init(values: [Source.RootObservation?]) { self.values = values }

        func next() -> Source.RootObservation? {
            lock.withLock { values.isEmpty ? nil : values.removeFirst() }
        }
    }
}
