import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardUninstaller

// MARK: - 纯内存注入读取器（绝不触碰本地磁盘 .app 或 /var/db/receipts）

private struct StubBundleInfoReader: BundleInfoReading {
    let entries: [String: Result<AppBundleInfoSignal, SpaceGuardError>]

    func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        guard let result = entries[key] else {
            throw SpaceGuardError.invalidPath(path: key, reason: "测试夹具未注册该 .app Info.plist")
        }
        return try result.get()
    }
}

private struct StubCodeSignatureReader: CodeSignatureReading {
    let entries: [String: AppCodeSignatureSignal]

    func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        return entries[key] ?? AppCodeSignatureSignal(signatureState: .unknown)
    }
}

private struct StubSandboxContainerReader: SandboxContainerReading {
    let entries: [String: Result<SandboxContainerSignal, SpaceGuardError>]

    func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(containerURL.path) ?? containerURL.path
        guard let result = entries[key] else {
            throw SpaceGuardError.invalidPath(path: key, reason: "测试夹具未注册该容器元数据")
        }
        return try result.get()
    }
}

private struct StubPackageReceiptReader: PackageReceiptReading {
    let receiptsByPath: [String: Result<PackageReceiptSignal, SpaceGuardError>]
    let batchesByDirectory: [String: PackageReceiptBatchResult]

    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(receiptURL.path) ?? receiptURL.path
        guard let result = receiptsByPath[key] else {
            throw SpaceGuardError.invalidPath(path: key, reason: "测试夹具未注册该收据")
        }
        return try result.get()
    }

    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(directoryURL.path) ?? directoryURL.path
        return batchesByDirectory[key] ?? PackageReceiptBatchResult(receipts: [], readFailures: [])
    }
}

struct OwnershipGraphTests {
    private let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
    private let virtualHome = "/VirtualUsers/tester"

    @Test func injectedSignalCollectorCollectsRecordsRetainsFailuresAndRejectsZeroIdentity() throws {
        let appPath = "/VirtualApps/Alpha.app"
        let validContainerPath = "\(virtualHome)/Library/Containers/com.example.alpha"
        let brokenContainerPath = "\(virtualHome)/Library/Containers/com.example.broken"
        let receiptsDir = "/VirtualReceipts"

        let collector = AppIdentitySignalCollector(
            bundleInfoReader: StubBundleInfoReader(entries: [
                appPath: .success(
                    AppBundleInfoSignal(
                        bundleID: "com.example.alpha",
                        displayName: "Alpha",
                        shortVersion: "2.1.0",
                        privilegedExecutables: ["com.example.alpha.helper": "anchor apple generic"]
                    )
                )
            ]),
            codeSignatureReader: StubCodeSignatureReader(entries: [
                appPath: AppCodeSignatureSignal(
                    teamID: "TEAMALPHA1",
                    signatureState: .signed,
                    applicationGroups: ["group.com.example.alpha"]
                )
            ]),
            containerReader: StubSandboxContainerReader(entries: [
                validContainerPath: .success(
                    SandboxContainerSignal(
                        metadataIdentifier: "com.example.alpha",
                        containerPath: validContainerPath,
                        isGroupContainer: false
                    )
                ),
                brokenContainerPath: .failure(
                    SpaceGuardError.invalidPath(path: brokenContainerPath, reason: "模拟容器元数据损坏")
                )
            ]),
            receiptReader: StubPackageReceiptReader(
                receiptsByPath: [:],
                batchesByDirectory: [
                    receiptsDir: PackageReceiptBatchResult(
                        receipts: [
                            PackageReceiptSignal(
                                packageID: "com.example.alpha",
                                installPrefixPath: "/",
                                ownedPaths: [appPath, "\(virtualHome)/Library/Caches/com.example.alpha"]
                            )
                        ],
                        readFailures: [
                            SignalReadFailure(
                                path: "\(receiptsDir)/corrupt.plist",
                                kind: .packageReceipt,
                                reason: "模拟损坏收据 plist"
                            )
                        ]
                    )
                ]
            )
        )

        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: URL(fileURLWithPath: receiptsDir))
        #expect(receiptBatch.receipts.count == 1)
        #expect(receiptBatch.readFailures.count == 1)

        let collection = try collector.collectAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 101),
            atAppURL: URL(fileURLWithPath: appPath),
            candidateContainerURLs: [
                URL(fileURLWithPath: validContainerPath),
                URL(fileURLWithPath: brokenContainerPath)
            ],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )

        #expect(collection.record.identity.bundleID == "com.example.alpha")
        #expect(collection.record.identity.teamID == "TEAMALPHA1")
        #expect(collection.record.containers.count == 1)
        #expect(collection.record.packageReceipts.count == 1)
        #expect(collection.readFailures.count == 1)
        #expect(collection.unverifiedRoots == [brokenContainerPath])

        // 零身份拒绝：volumeID == 0 或 fileID == 0 必须抛出错误
        #expect(throws: SpaceGuardError.self) {
            _ = try collector.collectAppRecord(
                installation: FileIdentity(volumeID: 0, fileID: 101),
                atAppURL: URL(fileURLWithPath: appPath)
            )
        }
        #expect(throws: SpaceGuardError.self) {
            _ = try collector.collectAppRecord(
                installation: FileIdentity(volumeID: 1, fileID: 0),
                atAppURL: URL(fileURLWithPath: appPath)
            )
        }
    }

    @Test func duplicateBundleCopyBlocksSharedServiceDirectories() throws {
        let copy1 = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 1001),
            bundlePath: "/VirtualApps/Copy1/Editor.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.editor", displayName: "Editor"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAM123", signatureState: .signed),
            observedAt: fixedDate
        )
        let copy2 = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 2, fileID: 2002),
            bundlePath: "/VirtualApps/Copy2/Editor.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.editor", displayName: "Editor"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAM123", signatureState: .signed),
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addApps([copy1, copy2])
        let graph = builder.build()

        #expect(graph.appsByKey.count == 2)
        #expect(graph.bundleIndex["com.example.editor"]?.count == 2)

        let cachePath = "\(virtualHome)/Library/Caches/com.example.editor"
        let assessment = graph.assess(
            target: CandidateTargetInput(
                path: cachePath,
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.editor",
                baseRisk: .r1
            ),
            at: fixedDate
        )

        #expect(assessment.conflictState == .duplicateBundleCopy)
        #expect(assessment.ownershipClassification == .shared)
        #expect(assessment.isBlockedFromSelection)
        #expect(!assessment.defaultSelected)
        #expect(assessment.effectiveRisk == .r4)
        #expect(assessment.referencingApps.count == 2)
    }

    @Test func sharedAppGroupBlocksGroupContainerCleanup() throws {
        let groupID = "group.com.example.shared"
        let groupContainerPath = "\(virtualHome)/Library/Group Containers/\(groupID)"
        let containerSignal = SandboxContainerSignal(
            metadataIdentifier: groupID,
            containerPath: groupContainerPath,
            isGroupContainer: true
        )

        let appA = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 3001),
            bundlePath: "/VirtualApps/SuiteWriter.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.writer", displayName: "Writer"),
            codeSignature: AppCodeSignatureSignal(
                teamID: "TEAMSHARED",
                signatureState: .signed,
                applicationGroups: [groupID]
            ),
            containers: [containerSignal],
            observedAt: fixedDate
        )
        let appB = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 3002),
            bundlePath: "/VirtualApps/SuiteReader.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.reader", displayName: "Reader"),
            codeSignature: AppCodeSignatureSignal(
                teamID: "TEAMSHARED",
                signatureState: .signed,
                applicationGroups: [groupID]
            ),
            containers: [containerSignal],
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addApps([appA, appB])
        let graph = builder.build()

        #expect(graph.appGroupIndex[groupID]?.count == 2)
        #expect(graph.teamIndex["TEAMSHARED"]?.count == 2)

        let assessment = graph.assess(
            target: CandidateTargetInput(
                path: groupContainerPath,
                isDirectory: true,
                kind: .groupContainer,
                associatedAppGroupID: groupID,
                baseRisk: .r2
            ),
            at: fixedDate
        )

        #expect(assessment.conflictState == .sharedAppGroup)
        #expect(assessment.ownershipClassification == .shared)
        #expect(assessment.isBlockedFromSelection)
        #expect(!assessment.defaultSelected)
        #expect(assessment.effectiveRisk == .r4)
    }

    @Test func receiptsCallerEdgesAndHintsRemainCluesNeverExclusiveOrDefaultSelected() throws {
        let receiptOwnedCachePath = "\(virtualHome)/Library/Caches/com.example.solo"
        let callerEdgeSupportPath = "\(virtualHome)/Library/Application Support/SoloExternal"
        let bundleHintOnlyPath = "\(virtualHome)/Library/Caches/com.example.solo.hint"

        let soloApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 4001),
            bundlePath: "/VirtualApps/Solo.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.solo", displayName: "Solo"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAMSOLO", signatureState: .signed),
            packageReceipts: [
                PackageReceiptSignal(
                    packageID: "com.example.solo",
                    installPrefixPath: "/",
                    ownedPaths: [receiptOwnedCachePath]
                )
            ],
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addApp(soloApp)
        builder.addEdge(
            OwnershipGraphEdge(
                targetPath: callerEdgeSupportPath,
                appInstallationKey: soloApp.installationKey,
                evidence: .ownedBy,
                confidence: 0.95,
                reason: "调用方传入的历史归属边",
                firstSeenAt: fixedDate,
                lastVerifiedAt: fixedDate
            )
        )
        let graph = builder.build()

        // 1. 收据记录的路径在本阶段仅作线索，绝不授予 .exclusive 或 defaultSelected
        let receiptAssessment = graph.assess(
            target: CandidateTargetInput(path: receiptOwnedCachePath, isDirectory: true, kind: .caches, baseRisk: .r1),
            at: fixedDate
        )
        #expect(receiptAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!receiptAssessment.defaultSelected)
        #expect(receiptAssessment.effectiveRisk >= .r2)

        // 2. 调用方传入的边在本阶段同样仅作线索，绝不授予 .exclusive 或 defaultSelected
        let callerEdgeAssessment = graph.assess(
            target: CandidateTargetInput(path: callerEdgeSupportPath, isDirectory: true, kind: .applicationSupport, baseRisk: .r1),
            at: fixedDate
        )
        #expect(callerEdgeAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!callerEdgeAssessment.defaultSelected)
        #expect(callerEdgeAssessment.effectiveRisk >= .r2)

        // 3. 仅有 associatedBundleID 线索时同样降级为 .weakOrUncertain 且禁止默认选中
        let hintAssessment = graph.assess(
            target: CandidateTargetInput(
                path: bundleHintOnlyPath,
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.solo",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(hintAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!hintAssessment.defaultSelected)
        #expect(hintAssessment.effectiveRisk >= .r2)
        #expect(hintAssessment.edges.allSatisfy { $0.evidence == .observedWith && $0.strength == .weak })
    }

    @Test func coverageGapDenylistAndLedgerPersistenceRoundTrip() async throws {
        let uniqueCachePath = "\(virtualHome)/Library/Caches/com.example.solo"
        let soloApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 5001),
            bundlePath: "/VirtualApps/Solo.app",
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.solo", displayName: "Solo"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAMSOLO", signatureState: .signed),
            packageReceipts: [
                PackageReceiptSignal(
                    packageID: "com.example.solo",
                    installPrefixPath: "/",
                    ownedPaths: [uniqueCachePath]
                )
            ],
            observedAt: fixedDate
        )

        // 1. 默认构建器为 .unknown，标记为 .uncertainDueToCoverageGap 且禁止默认选中
        var defaultBuilder = OwnershipGraphBuilder(
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        defaultBuilder.addApp(soloApp)
        let defaultGraph = defaultBuilder.build()
        #expect(defaultGraph.discoveryCoverage == .unknown)

        let unknownAssessment = defaultGraph.assess(
            target: CandidateTargetInput(path: uniqueCachePath, isDirectory: true, kind: .caches, baseRisk: .r1),
            at: fixedDate
        )
        #expect(unknownAssessment.ownershipClassification == .uncertainDueToCoverageGap)
        #expect(unknownAssessment.hasEvidenceGap)
        #expect(!unknownAssessment.defaultSelected)
        #expect(unknownAssessment.effectiveRisk >= .r2)

        // 2. 存在读取失败时自动降级为 .incomplete
        var failureBuilder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        failureBuilder.addApp(soloApp)
        failureBuilder.addReadFailure(
            SignalReadFailure(path: "/VirtualReceipts/bad.plist", kind: .packageReceipt, reason: "读取失败")
        )
        let failureGraph = failureBuilder.build()
        #expect(failureGraph.discoveryCoverage == .incomplete)
        #expect(failureGraph.hasCoverageGap)

        // 3. Denylist 路径永远 R4 阻断
        let sshPath = "\(virtualHome)/.ssh"
        let denylistAssessment = failureGraph.assess(
            target: CandidateTargetInput(path: sshPath, isDirectory: true, baseRisk: .r1),
            at: fixedDate
        )
        #expect(denylistAssessment.conflictState == .denylistProtected)
        #expect(denylistAssessment.ownershipClassification == .protected)
        #expect(denylistAssessment.isBlockedFromSelection)
        #expect(!denylistAssessment.defaultSelected)
        #expect(denylistAssessment.effectiveRisk == .r4)
        #expect(denylistAssessment.denylistMatch != nil)

        // 4. FeatureLedger 持久化往返验证（仅使用临时 SQLite 数据库文件）
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardLedgerTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("ledger.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        let scanID = try await storage.beginScan(rootPath: "/VirtualApps", startedAt: fixedDate)
        let nodeIDs = try await storage.appendFileNodes(
            [
                FileNode(
                    parentID: nil,
                    name: "com.example.solo",
                    path: uniqueCachePath,
                    identity: FileIdentity(volumeID: 1, fileID: 9001),
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: 4096, allocatedBytes: 4096),
                    timestamps: TimestampSet(createdAt: fixedDate, modifiedAt: fixedDate, firstSeenAt: fixedDate),
                    lastSeenAt: fixedDate
                )
            ],
            scanID: scanID
        )
        let storedNodeID = try #require(nodeIDs.first)
        try await storage.close()

        let ledger = try FeatureLedger(databaseURL: dbURL)
        let appIDs = try await defaultGraph.persist(
            to: ledger,
            fileNodeIDsByPath: [uniqueCachePath: storedNodeID]
        )
        #expect(appIDs[soloApp.installationKey] != nil)

        let persistedApps = try await ledger.appIdentities(bundleID: "com.example.solo")
        #expect(persistedApps.count == 1)
        #expect(persistedApps.first?.app == soloApp.identity)

        let persistedEdges = try await ledger.ownershipEdges(fileNodeID: storedNodeID)
        #expect(persistedEdges.count == 1)
        #expect(persistedEdges.first?.evidence == .references)
        try await ledger.close()
    }

    // MARK: - 隔离临时目录真实文件系统 -> 反向共享阻断图 -> 临时 SQLite 归属账本端到端验收

    @Test func scopedRealFileSystemDuplicateBundleAndSharedComponentsEndToEndLedgerVerification() async throws {
        let sandbox = try ScopedFixtureSandbox()
        defer { sandbox.cleanup() }

        let copy1URL = try sandbox.createMockApp(
            relativePath: "Apps/Copy1/Editor.app",
            bundleID: "com.example.editor",
            displayName: "Editor",
            shortVersion: "1.0.0"
        )
        let copy2URL = try sandbox.createMockApp(
            relativePath: "Apps/Copy2/Editor.app",
            bundleID: "com.example.editor",
            displayName: "Editor",
            shortVersion: "1.0.1"
        )
        let toolAURL = try sandbox.createMockApp(
            relativePath: "Apps/ToolA.app",
            bundleID: "com.example.toola",
            displayName: "ToolA",
            shortVersion: "2.0.0"
        )
        let toolBURL = try sandbox.createMockApp(
            relativePath: "Apps/ToolB.app",
            bundleID: "com.example.toolb",
            displayName: "ToolB",
            shortVersion: "2.0.0"
        )

        let toolAContainerURL = try sandbox.createContainer(
            relativePath: "Library/Containers/com.example.toola",
            metadataIdentifier: "com.example.toola",
            isGroup: false
        )
        let sharedComponentURL = try sandbox.createDirectory(
            relativePath: "Library/Application Support/SharedSuite/Core.bundle"
        )

        let receiptsDir = try sandbox.createDirectory(relativePath: "Receipts")
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.toola",
                "InstallPrefixPath": sandbox.root.canonicalPath,
                "OwnedPaths": ["Library/Application Support/SharedSuite/Core.bundle"]
            ],
            to: receiptsDir.appendingPathComponent("com.example.toola.plist")
        )
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.toolb",
                "InstallPrefixPath": sandbox.root.canonicalPath,
                "OwnedPaths": ["Library/Application Support/SharedSuite/Core.bundle"]
            ],
            to: receiptsDir.appendingPathComponent("com.example.toolb.plist")
        )

        let collector = sandbox.makeScopedCollector()
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 2)
        #expect(receiptBatch.readFailures.isEmpty)

        let copy1Result = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: copy1URL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let copy2Result = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: copy2URL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let toolAResult = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: toolAURL,
            candidateContainerURLs: [toolAContainerURL],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let toolBResult = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: toolBURL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )

        #expect(copy1Result.record.identity.signatureState == .unsigned)
        #expect(copy1Result.record.identity.installation.volumeID != 0)
        #expect(copy1Result.record.identity.installation.fileID != copy2Result.record.identity.installation.fileID)
        #expect(toolAResult.record.containers.count == 1)
        #expect(toolAResult.record.containers.first?.isGroupContainer == false)

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addReceiptBatchFailures(receiptBatch)
        for result in [copy1Result, copy2Result, toolAResult, toolBResult] {
            builder.addCollectionResult(result)
        }
        let graph = builder.build()

        // 1. 同 Bundle ID 第二副本强制阻断关联服务目录
        let editorCacheAssessment = graph.assess(
            target: CandidateTargetInput(
                path: "\(virtualHome)/Library/Caches/com.example.editor",
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.editor",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(editorCacheAssessment.conflictState == .duplicateBundleCopy)
        #expect(editorCacheAssessment.isBlockedFromSelection)
        #expect(!editorCacheAssessment.defaultSelected)
        #expect(editorCacheAssessment.effectiveRisk == .r4)

        // 2. 双应用收据共同指向的共享组件触发 .sharedComponent + R4 阻断
        let canonicalSharedPath = try sandbox.root.resolveRelativeComponents(for: sharedComponentURL).canonicalTargetPath
        let sharedAssessment = graph.assess(
            target: CandidateTargetInput(
                path: canonicalSharedPath,
                isDirectory: true,
                kind: .applicationSupport,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(sharedAssessment.conflictState == .sharedComponent)
        #expect(sharedAssessment.ownershipClassification == .shared)
        #expect(sharedAssessment.isBlockedFromSelection)
        #expect(!sharedAssessment.defaultSelected)
        #expect(sharedAssessment.effectiveRisk == .r4)
        #expect(sharedAssessment.referencingApps.count == 2)

        // 3. 单应用容器保持保守：不授予默认选中；Denylist 依然 R4 阻断
        let canonicalToolAContainerPath = try sandbox.root.resolveRelativeComponents(for: toolAContainerURL).canonicalTargetPath
        let containerAssessment = graph.assess(
            target: CandidateTargetInput(
                path: canonicalToolAContainerPath,
                isDirectory: true,
                kind: .sandboxContainer,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(!containerAssessment.isBlockedFromSelection)
        #expect(!containerAssessment.defaultSelected)
        #expect(graph.assess(
            target: CandidateTargetInput(path: "\(virtualHome)/.ssh", isDirectory: true, baseRisk: .r1),
            at: fixedDate
        ).conflictState == .denylistProtected)

        // 4. 临时 SQLite FileNode -> persist -> 关闭重开跨连接复核
        let canonicalCopy1Path = copy1Result.record.bundlePath
        let canonicalCopy2Path = copy2Result.record.bundlePath
        let canonicalToolAPath = toolAResult.record.bundlePath
        let sharedIdentity = try sandbox.root.inspectDirectoryIdentity(at: sharedComponentURL)
        let containerIdentity = try sandbox.root.inspectDirectoryIdentity(at: toolAContainerURL)

        let pathToNodeID = try await sandbox.seedFileNodes([
            (canonicalCopy1Path, "Editor.app", copy1Result.record.identity.installation),
            (canonicalCopy2Path, "Editor.app", copy2Result.record.identity.installation),
            (canonicalToolAPath, "ToolA.app", toolAResult.record.identity.installation),
            (canonicalToolAContainerPath, "com.example.toola", containerIdentity),
            (canonicalSharedPath, "Core.bundle", sharedIdentity)
        ], observedAt: fixedDate)

        let ledger1 = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let appIDs1 = try await graph.persist(to: ledger1, fileNodeIDsByPath: pathToNodeID)
        let appIDs2 = try await graph.persist(to: ledger1, fileNodeIDsByPath: pathToNodeID)
        #expect(appIDs1 == appIDs2)
        try await ledger1.close()

        let ledger2 = try FeatureLedger(databaseURL: sandbox.databaseURL)
        defer { Task { try? await ledger2.close() } }

        let persistedEditors = try await ledger2.appIdentities(bundleID: "com.example.editor")
        #expect(persistedEditors.count == 2)
        let persistedFileIDs = Set(persistedEditors.map(\.app.installation.fileID))
        #expect(persistedFileIDs == Set([
            copy1Result.record.identity.installation.fileID,
            copy2Result.record.identity.installation.fileID
        ]))

        let sharedNodeID = try #require(pathToNodeID[canonicalSharedPath])
        let sharedEdges = try await ledger2.ownershipEdges(fileNodeID: sharedNodeID)
        #expect(sharedEdges.count == 2)
        #expect(sharedEdges.allSatisfy { $0.evidence == .references })

        let containerNodeID = try #require(pathToNodeID[canonicalToolAContainerPath])
        let containerEdges = try await ledger2.ownershipEdges(fileNodeID: containerNodeID)
        #expect(containerEdges.count == 1)
        #expect(containerEdges.first?.evidence == .ownedBy)

        let copy1NodeID = try #require(pathToNodeID[canonicalCopy1Path])
        let copy1Edges = try await ledger2.ownershipEdges(fileNodeID: copy1NodeID)
        #expect(copy1Edges.count == 1)
        #expect(copy1Edges.first?.evidence == .ownedBy)
    }

    @Test func scopedRealFileSystemSharedAppGroupBlocksGroupContainerAndSubpathWithLedger() async throws {
        let sandbox = try ScopedFixtureSandbox()
        defer { sandbox.cleanup() }

        let groupID = "group.com.example.suite"
        let writerURL = try sandbox.createMockApp(
            relativePath: "Apps/SuiteWriter.app",
            bundleID: "com.example.suitewriter",
            displayName: "SuiteWriter",
            shortVersion: "1.0.0"
        )
        let readerURL = try sandbox.createMockApp(
            relativePath: "Apps/SuiteReader.app",
            bundleID: "com.example.suitereader",
            displayName: "SuiteReader",
            shortVersion: "1.0.0"
        )
        let groupContainerURL = try sandbox.createContainer(
            relativePath: "Library/Group Containers/\(groupID)",
            metadataIdentifier: groupID,
            isGroup: true
        )
        let subpathURL = groupContainerURL.appendingPathComponent("Shared.sqlite", isDirectory: false)
        try Data("sqlite-stub".utf8).write(to: subpathURL)

        let canonicalWriterPath = try sandbox.root.resolveRelativeComponents(for: writerURL).canonicalTargetPath
        let canonicalReaderPath = try sandbox.root.resolveRelativeComponents(for: readerURL).canonicalTargetPath
        let canonicalGroupPath = try sandbox.root.resolveRelativeComponents(for: groupContainerURL).canonicalTargetPath
        let canonicalSubpath = try sandbox.root.resolveRelativeComponents(for: subpathURL).canonicalTargetPath

        let collector = sandbox.makeScopedCollector(
            codeSignatureReader: StubCodeSignatureReader(entries: [
                canonicalWriterPath: AppCodeSignatureSignal(
                    teamID: "TEAMSUITE1",
                    signatureState: .signed,
                    applicationGroups: [groupID]
                ),
                canonicalReaderPath: AppCodeSignatureSignal(
                    teamID: "TEAMSUITE1",
                    signatureState: .signed,
                    applicationGroups: [groupID]
                )
            ])
        )

        let writerResult = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: writerURL,
            candidateContainerURLs: [groupContainerURL],
            observedAt: fixedDate
        )
        let readerResult = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: readerURL,
            candidateContainerURLs: [groupContainerURL],
            observedAt: fixedDate
        )

        #expect(writerResult.record.containers.first?.isGroupContainer == true)
        #expect(readerResult.record.containers.first?.isGroupContainer == true)

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addCollectionResult(writerResult)
        builder.addCollectionResult(readerResult)
        let graph = builder.build()

        #expect(graph.appGroupIndex[groupID]?.count == 2)
        #expect(graph.teamIndex["TEAMSUITE1"]?.count == 2)

        for targetPath in [canonicalGroupPath, canonicalSubpath] {
            let assessment = graph.assess(
                target: CandidateTargetInput(
                    path: targetPath,
                    isDirectory: targetPath == canonicalGroupPath,
                    kind: .groupContainer,
                    baseRisk: .r2
                ),
                at: fixedDate
            )
            #expect(assessment.conflictState == .sharedAppGroup)
            #expect(assessment.ownershipClassification == .shared)
            #expect(assessment.isBlockedFromSelection)
            #expect(!assessment.defaultSelected)
            #expect(assessment.effectiveRisk == .r4)
        }

        let groupIdentity = try sandbox.root.inspectDirectoryIdentity(at: groupContainerURL)
        let pathToNodeID = try await sandbox.seedFileNodes(
            [(canonicalGroupPath, groupID, groupIdentity)],
            observedAt: fixedDate
        )
        let ledger = try FeatureLedger(databaseURL: sandbox.databaseURL)
        defer { Task { try? await ledger.close() } }

        _ = try await graph.persist(to: ledger, fileNodeIDsByPath: pathToNodeID)
        let groupNodeID = try #require(pathToNodeID[canonicalGroupPath])
        let edges = try await ledger.ownershipEdges(fileNodeID: groupNodeID)
        #expect(edges.count == 2)
        #expect(edges.allSatisfy { $0.evidence == .sharedBy })
    }

    @Test func scopedReadersEnforceRootBoundaryRejectSymlinkEscapeAndRecordPartialReadFailures() throws {
        #expect(throws: SpaceGuardError.self) {
            _ = try VerifiedSignalRoot(rootURL: URL(fileURLWithPath: "/"))
        }

        let sandbox = try ScopedFixtureSandbox()
        defer { sandbox.cleanup() }
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsideAppURL = outsideDir.appendingPathComponent("Outside.app", isDirectory: true)
        let outsideContentsURL = outsideAppURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideContentsURL, withIntermediateDirectories: true)
        let outsidePlistURL = outsideContentsURL.appendingPathComponent("Info.plist")
        try sandbox.writePlist(["CFBundleIdentifier": "com.example.outside"], to: outsidePlistURL)

        let appsDir = try sandbox.createDirectory(relativePath: "Apps")
        let symlinkAppURL = appsDir.appendingPathComponent("LinkedOutside.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkAppURL, withDestinationURL: outsideAppURL)

        let innerEscapeAppURL = try sandbox.createDirectory(relativePath: "Apps/InnerEscape.app")
        let innerContentsURL = innerEscapeAppURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: innerContentsURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: innerContentsURL.appendingPathComponent("Info.plist"),
            withDestinationURL: outsidePlistURL
        )

        let validAppURL = try sandbox.createMockApp(
            relativePath: "Apps/Valid.app",
            bundleID: "com.example.valid",
            displayName: "Valid"
        )
        let brokenContainerURL = try sandbox.createDirectory(relativePath: "Library/Containers/com.example.broken")
        try Data("not-a-plist".utf8).write(
            to: brokenContainerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
        )

        let receiptsDir = try sandbox.createDirectory(relativePath: "Receipts")
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.valid",
                "InstallPrefixPath": sandbox.root.canonicalPath,
                "OwnedPaths": ["Library/Caches/com.example.valid"]
            ],
            to: receiptsDir.appendingPathComponent("valid.plist")
        )
        try Data("corrupt-plist".utf8).write(to: receiptsDir.appendingPathComponent("corrupt.plist"))
        try FileManager.default.createSymbolicLink(
            at: receiptsDir.appendingPathComponent("escape.plist"),
            withDestinationURL: outsidePlistURL
        )

        let bundleReader = ScopedBundleInfoReader(root: sandbox.root)
        let signatureReader = ScopedCodeSignatureReader(root: sandbox.root)
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: outsideAppURL)
        }
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: symlinkAppURL)
        }
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: innerEscapeAppURL)
        }
        #expect(signatureReader.readCodeSignature(atAppURL: outsideAppURL).signatureState == .unknown)
        #expect(signatureReader.readCodeSignature(atAppURL: symlinkAppURL).signatureState == .unknown)

        let collector = sandbox.makeScopedCollector()
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 1)
        #expect(receiptBatch.readFailures.count == 2)

        let validResult = try collector.collectScopedAppRecord(
            in: sandbox.root,
            atAppURL: validAppURL,
            candidateContainerURLs: [brokenContainerURL],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        #expect(validResult.readFailures.count == 1)
        #expect(validResult.unverifiedRoots.count == 1)

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addReceiptBatchFailures(receiptBatch)
        builder.addCollectionResult(validResult)
        let graph = builder.build()

        #expect(graph.discoveryCoverage == .incomplete)
        #expect(graph.hasCoverageGap)
        let assessment = graph.assess(
            target: CandidateTargetInput(
                path: "\(sandbox.root.canonicalPath)/Library/Caches/com.example.valid",
                isDirectory: true,
                kind: .caches,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(assessment.ownershipClassification == .uncertainDueToCoverageGap)
        #expect(!assessment.defaultSelected)
    }
}

// MARK: - 隔离临时目录验收沙盒辅助

private struct ScopedFixtureSandbox {
    let baseURL: URL
    let root: VerifiedSignalRoot
    let databaseURL: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardScopedGraph-\(UUID().uuidString)", isDirectory: true)
        let rootDir = base.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        self.baseURL = base
        self.root = try VerifiedSignalRoot(rootURL: rootDir)
        self.databaseURL = base.appendingPathComponent("ledger.sqlite", isDirectory: false)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: baseURL)
    }

    func createDirectory(relativePath: String) throws -> URL {
        let dir = URL(fileURLWithPath: root.canonicalPath, isDirectory: true)
            .appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func writePlist(_ dictionary: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    func createMockApp(
        relativePath: String,
        bundleID: String,
        displayName: String,
        shortVersion: String = "1.0.0"
    ) throws -> URL {
        let appURL = try createDirectory(relativePath: relativePath)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        try writePlist(
            [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": displayName,
                "CFBundleShortVersionString": shortVersion
            ],
            to: contentsURL.appendingPathComponent("Info.plist")
        )
        return appURL
    }

    func createContainer(relativePath: String, metadataIdentifier: String, isGroup: Bool) throws -> URL {
        let containerURL = try createDirectory(relativePath: relativePath)
        var plist: [String: Any] = ["MCMMetadataIdentifier": metadataIdentifier]
        if isGroup {
            plist["MCMMetadataContentClass"] = 7
        }
        try writePlist(
            plist,
            to: containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
        )
        return containerURL
    }

    func makeScopedCollector(
        codeSignatureReader: (any CodeSignatureReading)? = nil
    ) -> AppIdentitySignalCollector {
        AppIdentitySignalCollector(
            bundleInfoReader: ScopedBundleInfoReader(root: root),
            codeSignatureReader: codeSignatureReader ?? ScopedCodeSignatureReader(root: root),
            containerReader: ScopedSandboxContainerReader(root: root),
            receiptReader: ScopedPackageReceiptReader(root: root)
        )
    }

    func seedFileNodes(
        _ entries: [(path: String, name: String, identity: FileIdentity)],
        observedAt: Date
    ) async throws -> [String: Int64] {
        let storage = try StorageActor(databaseURL: databaseURL)
        let scanID = try await storage.beginScan(rootPath: root.canonicalPath, startedAt: observedAt)
        let nodes = entries.map { entry in
            FileNode(
                parentID: nil,
                name: entry.name,
                path: entry.path,
                identity: entry.identity,
                fileType: .directory,
                size: SizeMetrics(logicalBytes: 4096, allocatedBytes: 4096),
                timestamps: TimestampSet(createdAt: observedAt, modifiedAt: observedAt, firstSeenAt: observedAt),
                lastSeenAt: observedAt
            )
        }
        let ids = try await storage.appendFileNodes(nodes, scanID: scanID)
        try await storage.close()
        var mapping: [String: Int64] = [:]
        for (entry, id) in zip(entries, ids) {
            mapping[entry.path] = id
        }
        return mapping
    }
}
