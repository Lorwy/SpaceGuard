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
}
