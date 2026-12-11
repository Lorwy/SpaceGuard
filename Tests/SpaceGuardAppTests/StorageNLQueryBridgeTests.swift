import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

@Suite("StorageActor 临时只读数据库 NLQuery 桥接集成测试")
struct StorageNLQueryBridgeTests {
    @Test("默认关闭拒绝读取且空白库返回明确空存储")
    func defaultDisabledAndEmptyDatabase() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)

        let adapter = StorageNLQueryIndexAdapter(storage: storage, scanID: nil)
        let executor = NLQueryReadOnlyExecutor(indexProvider: adapter)

        let disabledResult = await executor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        #expect(disabledResult == .failure(.featureDisabled))

        await executor.setEnabled(true)
        let emptyResult = await executor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        #expect(emptyResult == .success(.emptyNoStoredData))

        try await storage.close()
    }

    @Test("运行中或不存在的扫描绝不伪装为空数据")
    func runningOrMissingScanReportsUnknownCoverageGap() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let runningScanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: context.referenceDate.addingTimeInterval(-300)
        )

        let runningExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, scanID: runningScanID)
        )
        await runningExecutor.setEnabled(true)
        let runningResult = await runningExecutor.execute(
            query: "list caches",
            evaluatedAt: context.referenceDate
        )
        #expect(runningResult == .success(.emptyWithCoverageGap(coverage: .unknown)))

        let missingExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, scanID: 99_999)
        )
        await missingExecutor.setEnabled(true)
        let missingResult = await missingExecutor.execute(
            query: "list caches",
            evaluatedAt: context.referenceDate
        )
        #expect(missingResult == .success(.emptyWithCoverageGap(coverage: .unknown)))

        try await storage.close()
    }

    @Test("真实临时数据库多层级检索、脱敏路径、nil修改时间不伪造、分页与关库fail-closed")
    func realTempSQLiteMultiLevelQueryRedactionPaginationAndClosedFailClosed() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let scanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 0
        )

        let adapter = StorageNLQueryIndexAdapter(storage: storage, scanID: scanID)
        let executor = NLQueryReadOnlyExecutor(indexProvider: adapter)
        await executor.setEnabled(true)

        // 中文筛选：大于等于 1GiB 且最后修改超过 30 天的缓存（仅命中 2 个已知旧缓存，modifiedAt == nil 节点绝不伪造命中）
        let zhResult = await executor.execute(
            query: "查找缓存且至少占用1GiB且最后修改超过30天",
            page: NLQueryPageRequest(offset: 0, pageSize: 1),
            evaluatedAt: context.referenceDate
        )

        guard case let .success(.matched(page0)) = zhResult else {
            Issue.record("预期返回 matched 分页结果，实际为：\(zhResult)")
            return
        }
        #expect(page0.coverage == .complete)
        #expect(page0.totalMatchedInSnapshot == 2)
        #expect(page0.hasMoreWithinLimit == true)
        #expect(page0.items.count == 1)
        #expect(page0.items[0].category == .userLibraryCache)
        #expect(page0.items[0].displayLabel.hasPrefix("~/Library/Caches/<bucket>/"))
        #expect(!page0.items[0].displayLabel.contains("alice"))
        #expect(page0.items[0].allocatedBytes == 4_294_967_296)

        // 第二页（offset: 1）
        let zhPage1Result = await executor.execute(
            query: "查找缓存且至少占用1GiB且最后修改超过30天",
            page: NLQueryPageRequest(offset: 1, pageSize: 1),
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(page1)) = zhPage1Result else {
            Issue.record("预期返回第 2 页 matched 结果，实际为：\(zhPage1Result)")
            return
        }
        #expect(page1.hasMoreWithinLimit == false)
        #expect(page1.items.count == 1)
        #expect(page1.items[0].allocatedBytes == 2_147_483_648)
        #expect(!page1.items[0].displayLabel.contains("alice"))

        // 不带天数条件时，验证 modifiedAt == nil 节点保留 nil（未使用 lastSeenAt 伪造），且根目录已脱敏为 <scan-root>
        let allCachesResult = await executor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(allCaches)) = allCachesResult else {
            Issue.record("预期命中含 nil 修改时间在内的全部大缓存记录，实际为：\(allCachesResult)")
            return
        }
        let nilDateItem = allCaches.items.first { $0.displayLabel.hasSuffix("/com.example.unknown-mtime") }
        #expect(nilDateItem != nil)
        #expect(nilDateItem?.modifiedAt == nil)
        #expect(allCaches.items.allSatisfy { !$0.displayLabel.contains("alice") })

        // 英文筛选开发构建产物：>= 500MB
        let enResult = await executor.execute(
            query: "find build artifacts and using at least 500MB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(devResult)) = enResult else {
            Issue.record("预期命中构建产物记录，实际为：\(enResult)")
            return
        }
        #expect(devResult.items.count == 1)
        #expect(devResult.items[0].category == .userDevBuildArtifact)
        #expect(devResult.items[0].displayLabel == "~/Projects/<dev_build>/.build")

        // 写操作与任意 SQL 注入意图必须被 fail-closed 拒收，且错误文案不回显用户输入
        for dangerousInput in ["删除所有缓存", "DROP TABLE FileNode;"] {
            let dangerousResult = await executor.execute(
                query: dangerousInput,
                evaluatedAt: context.referenceDate
            )
            guard case let .failure(error) = dangerousResult else {
                Issue.record("危险输入必须被拒收：\(dangerousInput)")
                return
            }
            let message = error.message(locale: .zhHans)
            #expect(!message.contains("FileNode"))
            #expect(!message.contains("DROP"))
        }

        // 关闭数据库前再次验证 scan 记录仍完整，关闭后再查询必须 fail-closed 返回 .indexUnavailable
        let persistedScan = try await storage.scan(id: scanID)
        #expect(persistedScan?.status == .completed)
        try await storage.close()

        let afterCloseResult = await executor.execute(
            query: "list caches",
            evaluatedAt: context.referenceDate
        )
        #expect(afterCloseResult == .failure(.indexUnavailable))
    }

    @Test("权限缺口扫描准确传播 partialPermissionGap")
    func permissionGapScanPreservesCoverageGap() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let scanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 3
        )

        let executor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, scanID: scanID)
        )
        await executor.setEnabled(true)

        let matchResult = await executor.execute(
            query: "list caches and using at least 500MB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(page)) = matchResult else {
            Issue.record("预期返回带权限缺口标记的匹配页，实际为：\(matchResult)")
            return
        }
        #expect(page.coverage == .partialPermissionGap)

        let noMatchResult = await executor.execute(
            query: "find files and using at least 999GB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.noMatches(_, coverage)) = noMatchResult else {
            Issue.record("预期无命中但保留 partialPermissionGap，实际为：\(noMatchResult)")
            return
        }
        #expect(coverage == .partialPermissionGap)
        try await storage.close()
    }

    @Test("超过单次读取预算时立即截断并返回 indexBudgetExceeded")
    func budgetExceededRejectsUnboundedSnapshot() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let scanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 0
        )

        let executor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, scanID: scanID),
            maxSnapshotRecords: 3
        )
        await executor.setEnabled(true)

        let result = await executor.execute(
            query: "list caches",
            evaluatedAt: context.referenceDate
        )
        #expect(result == .failure(.indexBudgetExceeded(coverage: .complete)))
        try await storage.close()
    }

    private func seedCompletedScan(
        storage: StorageActor,
        referenceDate: Date,
        inaccessibleCount: Int64
    ) async throws -> Int64 {
        let day: TimeInterval = 86_400
        let scanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: referenceDate.addingTimeInterval(-120)
        )

        let rootIDs = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "alice",
                    path: "/Synthetic/Users/alice",
                    identity: FileIdentity(volumeID: 1, fileID: 10),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 10_000_000_000, allocatedBytes: 10_000_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-1 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                )
            ],
            scanID: scanID
        )
        let scanRootID = rootIDs[0]

        let topLevelIDs = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: scanRootID,
                    name: "Caches",
                    path: "/Synthetic/Users/alice/Library/Caches",
                    identity: FileIdentity(volumeID: 1, fileID: 100),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 7_000_000_000, allocatedBytes: 7_000_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-5 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: scanRootID,
                    name: "Projects",
                    path: "/Synthetic/Users/alice/Projects",
                    identity: FileIdentity(volumeID: 1, fileID: 200),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 1_500_000_000, allocatedBytes: 1_500_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-10 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                )
            ],
            scanID: scanID
        )

        let cachesID = topLevelIDs[0]
        let projectsID = topLevelIDs[1]

        _ = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: cachesID,
                    name: "com.example.xcode-preview",
                    path: "/Synthetic/Users/alice/Library/Caches/com.example.xcode-preview",
                    identity: FileIdentity(volumeID: 1, fileID: 101),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 4_294_967_296, allocatedBytes: 4_294_967_296),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-45 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "com.example.browser-shader",
                    path: "/Synthetic/Users/alice/Library/Caches/com.example.browser-shader",
                    identity: FileIdentity(volumeID: 1, fileID: 102),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 2_147_483_648, allocatedBytes: 2_147_483_648),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-35 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "com.example.unknown-mtime",
                    path: "/Synthetic/Users/alice/Library/Caches/com.example.unknown-mtime",
                    identity: FileIdentity(volumeID: 1, fileID: 104),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 1_610_612_736, allocatedBytes: 1_610_612_736),
                    timestamps: TimestampSet(modifiedAt: nil, firstSeenAt: referenceDate.addingTimeInterval(-90 * day)),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "recent-small.bin",
                    path: "/Synthetic/Users/alice/Library/Caches/recent-small.bin",
                    identity: FileIdentity(volumeID: 1, fileID: 103),
                    fileType: .regularFile,
                    size: SizeMetrics(logicalBytes: 10_485_760, allocatedBytes: 10_485_760),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-2 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: projectsID,
                    name: ".build",
                    path: "/Synthetic/Users/alice/Projects/Demo/.build",
                    identity: FileIdentity(volumeID: 1, fileID: 201),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 900_000_000, allocatedBytes: 900_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-20 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                )
            ],
            scanID: scanID
        )

        try await storage.finishScan(
            id: scanID,
            status: .completed,
            finishedAt: referenceDate,
            inaccessibleCount: inaccessibleCount
        )
        return scanID
    }
}

private struct TempStorageContext {
    let directoryURL: URL
    let dbURL: URL
    let referenceDate = Date(timeIntervalSince1970: 1_765_000_000)

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardNLQueryBridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directoryURL = dir
        self.dbURL = dir.appendingPathComponent("index.sqlite", isDirectory: false)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
