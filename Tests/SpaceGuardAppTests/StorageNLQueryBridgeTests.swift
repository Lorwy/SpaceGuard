import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

@Suite("StorageActor 临时只读数据库 NLQuery 桥接集成测试")
struct StorageNLQueryBridgeTests {
    @Test("未选定扫描绝不伪装为已知空库，仅 verifiedEmptyStore 返回 emptyNoStoredData")
    func unselectedDiffersFromVerifiedEmptyStore() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)

        let unselectedExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .unselected)
        )
        let disabledResult = await unselectedExecutor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        #expect(disabledResult == .failure(.featureDisabled))

        await unselectedExecutor.setEnabled(true)
        let unselectedResult = await unselectedExecutor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        #expect(unselectedResult == .success(.emptyWithCoverageGap(coverage: .unknown)))

        let verifiedEmptyExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .verifiedEmptyStore)
        )
        await verifiedEmptyExecutor.setEnabled(true)
        let verifiedEmptyResult = await verifiedEmptyExecutor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        #expect(verifiedEmptyResult == .success(.emptyNoStoredData))

        try await storage.close()
    }

    @Test("运行中、缺失、零节点、仅目录以及部分普通文件扫描均绝不标为 complete")
    func scansWithoutStorageCoverageProofNeverClaimComplete() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)

        // 1. 运行中扫描
        let runningScanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: context.referenceDate.addingTimeInterval(-300)
        )
        let runningExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: runningScanID))
        )
        await runningExecutor.setEnabled(true)
        #expect(
            await runningExecutor.execute(query: "list caches", evaluatedAt: context.referenceDate)
                == .success(.emptyWithCoverageGap(coverage: .unknown))
        )

        // 2. 已完成但零节点
        let emptyCompletedScanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: context.referenceDate.addingTimeInterval(-200)
        )
        try await storage.finishScan(
            id: emptyCompletedScanID,
            status: .completed,
            finishedAt: context.referenceDate,
            inaccessibleCount: 0
        )
        let emptyCompletedExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: emptyCompletedScanID))
        )
        await emptyCompletedExecutor.setEnabled(true)
        #expect(
            await emptyCompletedExecutor.execute(query: "list caches", evaluatedAt: context.referenceDate)
                == .success(.emptyWithCoverageGap(coverage: .unknown))
        )

        // 3. 已完成但仅含目录节点
        let dirOnlyScanID = try await seedDirectoryOnlyCompletedScan(storage: storage, referenceDate: context.referenceDate)
        let dirOnlyExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: dirOnlyScanID))
        )
        await dirOnlyExecutor.setEnabled(true)
        let dirFileQueryResult = await dirOnlyExecutor.execute(
            query: "find files",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.noMatches(_, dirCoverage)) = dirFileQueryResult else {
            Issue.record("仅目录扫描查找普通文件应返回 noMatches 且不标 complete，实际：\(dirFileQueryResult)")
            return
        }
        #expect(dirCoverage == .unknown)

        // 4. 已完成但只保存了部分普通文件节点（有一条 regularFile 仍不能证明索引完整）
        let partialFilesScanID = try await seedPartialRegularFilesCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate
        )
        let partialFilesExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: partialFilesScanID))
        )
        await partialFilesExecutor.setEnabled(true)

        let partialMatched = await partialFilesExecutor.execute(
            query: "find files",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(partialPage)) = partialMatched else {
            Issue.record("部分普通文件扫描应保留可展示命中，实际：\(partialMatched)")
            return
        }
        #expect(partialPage.items.count == 1)
        #expect(partialPage.coverage == .unknown)

        let partialMissed = await partialFilesExecutor.execute(
            query: "find files and using at least 999GB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.noMatches(_, partialNoMatchCoverage)) = partialMissed else {
            Issue.record("部分普通文件扫描未命中时不得标为 complete，实际：\(partialMissed)")
            return
        }
        #expect(partialNoMatchCoverage == .unknown)

        // 5. 不存在的 scanID
        let missingExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: 99_999))
        )
        await missingExecutor.setEnabled(true)
        #expect(
            await missingExecutor.execute(query: "list caches", evaluatedAt: context.referenceDate)
                == .success(.emptyWithCoverageGap(coverage: .unknown))
        )

        try await storage.close()
    }

    @Test("真实临时数据库多层级检索、彻底脱敏合成标签、nil修改时间不伪造、分页与关库fail-closed")
    func realTempSQLiteMultiLevelQueryStrictRedactionPaginationAndClosedFailClosed() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let scanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 0
        )

        let adapter = StorageNLQueryIndexAdapter(
            storage: storage,
            source: .scan(scanID: scanID),
            homeDirectory: "/Synthetic/Users/alice"
        )
        let executor = NLQueryReadOnlyExecutor(indexProvider: adapter)
        await executor.setEnabled(true)

        // 中文筛选：大于等于 1GiB 且最后修改超过 30 天的缓存（命中 2 个已知旧缓存，modifiedAt == nil 节点绝不伪造命中）
        let zhResult = await executor.execute(
            query: "查找缓存且至少占用1GiB且最后修改超过30天",
            page: NLQueryPageRequest(offset: 0, pageSize: 1),
            evaluatedAt: context.referenceDate
        )

        guard case let .success(.matched(page0)) = zhResult else {
            Issue.record("预期返回 matched 分页结果，实际为：\(zhResult)")
            return
        }
        #expect(page0.coverage == .unknown)
        #expect(page0.totalMatchedInSnapshot == 2)
        #expect(page0.hasMoreWithinLimit == true)
        #expect(page0.items.count == 1)
        #expect(page0.items[0].category == .userLibraryCache)
        #expect(page0.items[0].displayLabel.hasPrefix("~/Library/Caches/<bucket> [dir #"))
        #expect(page0.items[0].allocatedBytes == 4_294_967_296)
        assertStrictlyRedacted(page0.items)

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
        assertStrictlyRedacted(page1.items)

        // 不带天数条件时，验证 modifiedAt == nil 节点保留 nil（未使用 lastSeenAt 伪造）且全部标签不含任何原始文件名/邮箱
        let allCachesResult = await executor.execute(
            query: "查找缓存且至少占用1GiB",
            evaluatedAt: context.referenceDate
        )
        guard case let .success(.matched(allCaches)) = allCachesResult else {
            Issue.record("预期命中含 nil 修改时间在内的全部大缓存记录，实际为：\(allCachesResult)")
            return
        }
        let nilDateItem = allCaches.items.first { $0.allocatedBytes == 1_610_612_736 }
        #expect(nilDateItem != nil)
        #expect(nilDateItem?.modifiedAt == nil)
        assertStrictlyRedacted(allCaches.items)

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
        #expect(devResult.items[0].displayLabel.hasPrefix("~/Projects/<dev_build> [dir #"))
        assertStrictlyRedacted(devResult.items)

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
            indexProvider: StorageNLQueryIndexAdapter(
                storage: storage,
                source: .scan(scanID: scanID),
                homeDirectory: "/Synthetic/Users/alice"
            )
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

    @Test("超过单次读取预算时立即截断且未遍历尾部不得标为 complete")
    func budgetExceededNeverMarksTruncatedTailAsComplete() async throws {
        let context = try TempStorageContext()
        defer { context.cleanup() }

        let storage = try StorageActor(databaseURL: context.dbURL)
        let scanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 0
        )

        let executor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: scanID)),
            maxSnapshotRecords: 3
        )
        await executor.setEnabled(true)
        #expect(
            await executor.execute(query: "list caches", evaluatedAt: context.referenceDate)
                == .failure(.indexBudgetExceeded(coverage: .unknown))
        )

        let gapScanID = try await seedCompletedScan(
            storage: storage,
            referenceDate: context.referenceDate,
            inaccessibleCount: 2
        )
        let gapExecutor = NLQueryReadOnlyExecutor(
            indexProvider: StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: gapScanID)),
            maxSnapshotRecords: 3
        )
        await gapExecutor.setEnabled(true)
        #expect(
            await gapExecutor.execute(query: "list caches", evaluatedAt: context.referenceDate)
                == .failure(.indexBudgetExceeded(coverage: .partialPermissionGap))
        )

        try await storage.close()
    }

    @Test("只读问答与 ProtocolV1Codec 对同一批路径按已知根目录和组件边界完全一致归类（#295）")
    func bridgeAndProtocolClassifyIdenticalPathMatrixConsistently() throws {
        let home = "/Users/alice"
        let matrix: [(path: String, expected: AIPathCategory)] = [
            ("/Users/alice/Library/Caches/com.example", .userLibraryCache),
            ("/Users/alice/Library/Logs/app.log", .userLibraryLogs),
            ("/Users/alice/Library/Containers/com.example/Data", .userLibraryContainer),
            ("/Library/Caches/com.apple.foo", .systemOrRootLocation),
            ("/System/Library/Caches/bar", .systemOrRootLocation),
            ("/Users/alice2/Library/Caches/x", .systemOrRootLocation),
            ("/Users/alice/Projects/demo/Library/Caches/item", .userSubdirectory),
            ("/Users/alice/Projects/demo/Library/Logs/item", .userSubdirectory),
            ("/Users/alice/Projects/demo/Library/Containers/item", .userSubdirectory),
            ("/Users/alice/.codex/sessions", .userAgentWorkspace),
            ("/Users/alice/.agent/run", .userAgentWorkspace),
            ("/Users/alice/.codex-notes/todo.md", .userSubdirectory),
            ("/Users/alice/Projects/my-app/README.md", .userSubdirectory),
            ("/Users/alice/Projects/my-app/docs/target-plan.md", .userSubdirectory),
            ("/Users/alice/Documents/deriveddata-notes.md", .userSubdirectory),
            ("/Users/alice/Projects/my-app/target/debug/bin", .userDevBuildArtifact),
            ("/Users/alice/Projects/Demo/.build/arm64", .userDevBuildArtifact),
            ("/Users/alice/Library/Developer/Xcode/DerivedData/App/Build", .userDevBuildArtifact),
            ("/Users/alice/Projects/web/node_modules/pkg", .userDevBuildArtifact),
            ("/Users/alice/Library/Caches/../../../Library/Caches/sys", .systemOrRootLocation)
        ]

        for entry in matrix {
            let protocolCategory = try ProtocolV1Codec.classifyAndMaskPath(entry.path, homeDirectory: home)
            let adapterCategory = StorageNLQueryIndexAdapter.classifyCategory(
                for: entry.path,
                knownHomeDirectory: home
            )
            #expect(protocolCategory == entry.expected)
            #expect(adapterCategory == protocolCategory)
        }
    }

    @Test("未提供显式可信用户根时保守归类为系统位置，绝不从扫描根反推（#295）")
    func unknownHomeRootClassifiesConservativelyAndExplicitHomePreservesExactBoundary() async throws {
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: nil) == nil)
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: "") == nil)
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: "/") == nil)
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: "relative/path") == nil)
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: "/Users/alice") == "/Users/alice")
        #expect(StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: "/Synthetic/Users/alice") == "/Synthetic/Users/alice")

        let context = try TempStorageContext()
        defer { context.cleanup() }
        let storage = try StorageActor(databaseURL: context.dbURL)

        // 1. 未知卷根目录扫描：即使内部存在 Library/Caches 与 target，也必须保守归类为 systemOrRootLocation
        let unknownScanID = try await storage.beginScan(
            rootPath: "/Volumes/ExternalDisk/Projects/Demo",
            volumeUUID: UUID(),
            startedAt: context.referenceDate.addingTimeInterval(-60)
        )
        _ = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "secret-cache",
                    path: "/Volumes/ExternalDisk/Projects/Demo/Library/Caches/secret-cache",
                    identity: FileIdentity(volumeID: 2, fileID: 1),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 1_000, allocatedBytes: 1_000),
                    timestamps: TimestampSet(modifiedAt: context.referenceDate, firstSeenAt: context.referenceDate),
                    lastSeenAt: context.referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: nil,
                    name: "secret-bin",
                    path: "/Volumes/ExternalDisk/Projects/Demo/target/secret-bin",
                    identity: FileIdentity(volumeID: 2, fileID: 2),
                    fileType: .regularFile,
                    size: SizeMetrics(logicalBytes: 2_000, allocatedBytes: 2_000),
                    timestamps: TimestampSet(modifiedAt: context.referenceDate, firstSeenAt: context.referenceDate),
                    lastSeenAt: context.referenceDate,
                    permissionState: .accessible
                )
            ],
            scanID: unknownScanID
        )
        try await storage.finishScan(id: unknownScanID, status: .completed, finishedAt: context.referenceDate, inaccessibleCount: 0)

        let unknownAdapter = StorageNLQueryIndexAdapter(storage: storage, source: .scan(scanID: unknownScanID))
        let unknownSnapshot = try await unknownAdapter.loadReadOnlySnapshot(maxRecords: 20)
        #expect(unknownSnapshot.records.count == 2)
        for record in unknownSnapshot.records {
            #expect(record.category == .systemOrRootLocation)
            #expect(!record.displayLabel.contains("ExternalDisk"))
            #expect(!record.displayLabel.contains("secret"))
        }

        // 2. 即使扫描根形似 /Synthetic/Users/alice/Projects/Demo，未显式传入 homeDirectory 时仍须保守归类为 systemOrRootLocation
        let explicitScanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice/Projects/Demo",
            volumeUUID: UUID(),
            startedAt: context.referenceDate.addingTimeInterval(-60)
        )
        _ = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "secret-nested-cache",
                    path: "/Synthetic/Users/alice/Projects/Demo/Library/Caches/secret-nested-cache",
                    identity: FileIdentity(volumeID: 3, fileID: 1),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 1_000, allocatedBytes: 1_000),
                    timestamps: TimestampSet(modifiedAt: context.referenceDate, firstSeenAt: context.referenceDate),
                    lastSeenAt: context.referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: nil,
                    name: "secret-build",
                    path: "/Synthetic/Users/alice/Projects/Demo/.build",
                    identity: FileIdentity(volumeID: 3, fileID: 2),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 2_000, allocatedBytes: 2_000),
                    timestamps: TimestampSet(modifiedAt: context.referenceDate, firstSeenAt: context.referenceDate),
                    lastSeenAt: context.referenceDate,
                    permissionState: .accessible
                )
            ],
            scanID: explicitScanID
        )
        try await storage.finishScan(id: explicitScanID, status: .completed, finishedAt: context.referenceDate, inaccessibleCount: 0)

        let implicitAdapter = StorageNLQueryIndexAdapter(
            storage: storage,
            source: .scan(scanID: explicitScanID)
        )
        let implicitSnapshot = try await implicitAdapter.loadReadOnlySnapshot(maxRecords: 20)
        #expect(implicitSnapshot.records.count == 2)
        #expect(implicitSnapshot.records.allSatisfy { $0.category == .systemOrRootLocation })
        assertStrictlyRedacted(implicitSnapshot.records)

        // 3. 显式传入 homeDirectory 时，深层目录按用户根精确区分同名 Library/Caches 与真实 .build
        let explicitAdapter = StorageNLQueryIndexAdapter(
            storage: storage,
            source: .scan(scanID: explicitScanID),
            homeDirectory: "/Synthetic/Users/alice"
        )
        let explicitSnapshot = try await explicitAdapter.loadReadOnlySnapshot(maxRecords: 20)
        #expect(explicitSnapshot.records.count == 2)
        let categories = Set(explicitSnapshot.records.map(\.category))
        #expect(categories == [.userSubdirectory, .userDevBuildArtifact])
        assertStrictlyRedacted(explicitSnapshot.records)

        try await storage.close()
    }

    private func assertStrictlyRedacted(_ records: [NLQueryIndexRecord]) {
        let forbiddenTokens = ["alice", "example.com", "secret", "xcode-preview", "browser-shader", "unknown-mtime", "Demo"]
        for record in records {
            for token in forbiddenTokens {
                #expect(!record.displayLabel.localizedCaseInsensitiveContains(token))
            }
        }
    }

    private func seedDirectoryOnlyCompletedScan(storage: StorageActor, referenceDate: Date) async throws -> Int64 {
        let scanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: referenceDate.addingTimeInterval(-90)
        )
        _ = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "Caches",
                    path: "/Synthetic/Users/alice/Library/Caches",
                    identity: FileIdentity(volumeID: 1, fileID: 300),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 2_000_000_000, allocatedBytes: 2_000_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-40 * 86_400), firstSeenAt: referenceDate),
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
            inaccessibleCount: 0
        )
        return scanID
    }

    private func seedPartialRegularFilesCompletedScan(storage: StorageActor, referenceDate: Date) async throws -> Int64 {
        let scanID = try await storage.beginScan(
            rootPath: "/Synthetic/Users/alice",
            volumeUUID: UUID(),
            startedAt: referenceDate.addingTimeInterval(-80)
        )
        _ = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "partial-sample.bin",
                    path: "/Synthetic/Users/alice/Documents/partial-sample.bin",
                    identity: FileIdentity(volumeID: 1, fileID: 400),
                    fileType: .regularFile,
                    size: SizeMetrics(logicalBytes: 64_000_000, allocatedBytes: 64_000_000),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-10 * 86_400), firstSeenAt: referenceDate),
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
            inaccessibleCount: 0
        )
        return scanID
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
                    name: "alice@example.com-xcode-preview",
                    path: "/Synthetic/Users/alice/Library/Caches/alice@example.com-xcode-preview",
                    identity: FileIdentity(volumeID: 1, fileID: 101),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 4_294_967_296, allocatedBytes: 4_294_967_296),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-45 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "alice-secret-browser-shader",
                    path: "/Synthetic/Users/alice/Library/Caches/alice-secret-browser-shader",
                    identity: FileIdentity(volumeID: 1, fileID: 102),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 2_147_483_648, allocatedBytes: 2_147_483_648),
                    timestamps: TimestampSet(modifiedAt: referenceDate.addingTimeInterval(-35 * day), firstSeenAt: referenceDate),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "secret-unknown-mtime",
                    path: "/Synthetic/Users/alice/Library/Caches/secret-unknown-mtime",
                    identity: FileIdentity(volumeID: 1, fileID: 104),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 1_610_612_736, allocatedBytes: 1_610_612_736),
                    timestamps: TimestampSet(modifiedAt: nil, firstSeenAt: referenceDate.addingTimeInterval(-90 * day)),
                    lastSeenAt: referenceDate,
                    permissionState: .accessible
                ),
                FileNode(
                    parentID: cachesID,
                    name: "alice-recent-small.bin",
                    path: "/Synthetic/Users/alice/Library/Caches/alice-recent-small.bin",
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
