import Darwin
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

    // MARK: - 无效/未验证签名隔离回归（纯内存替身）

    @Test func invalidAndUnverifiedSignaturesNeverPopulateTrustedOwnershipIndexes() throws {
        let fakeTeam = "FAKE_TEAM"
        let fakeGroup = "group.com.example.fake"
        let signedTeam = "REAL_TEAM"
        let signedGroup = "group.com.example.real"
        let fakeGroupPath = "\(virtualHome)/Library/Group Containers/\(fakeGroup)"
        let signedGroupPath = "\(virtualHome)/Library/Group Containers/\(signedGroup)"

        let states: [(AppSignatureState, String, UInt64)] = [
            (.invalid, "com.example.invalidapp", 6001),
            (.unsigned, "com.example.unsignedapp", 6002),
            (.unknown, "com.example.unknownapp", 6003)
        ]

        var bundleEntries: [String: Result<AppBundleInfoSignal, SpaceGuardError>] = [:]
        var sigEntries: [String: AppCodeSignatureSignal] = [:]
        let containerEntries: [String: Result<SandboxContainerSignal, SpaceGuardError>] = [
            fakeGroupPath: .success(
                SandboxContainerSignal(metadataIdentifier: fakeGroup, containerPath: fakeGroupPath, isGroupContainer: true)
            ),
            signedGroupPath: .success(
                SandboxContainerSignal(metadataIdentifier: signedGroup, containerPath: signedGroupPath, isGroupContainer: true)
            )
        ]

        for (_, bundleID, _) in states {
            let appPath = "/VirtualApps/\(bundleID).app"
            bundleEntries[appPath] = .success(AppBundleInfoSignal(bundleID: bundleID, displayName: bundleID))
        }
        for (state, bundleID, _) in states {
            let appPath = "/VirtualApps/\(bundleID).app"
            sigEntries[appPath] = AppCodeSignatureSignal(
                teamID: fakeTeam,
                signatureState: state,
                applicationGroups: [fakeGroup]
            )
        }

        let signedAppPath = "/VirtualApps/com.example.signedapp.app"
        bundleEntries[signedAppPath] = .success(AppBundleInfoSignal(bundleID: "com.example.signedapp", displayName: "SignedApp"))
        sigEntries[signedAppPath] = AppCodeSignatureSignal(
            teamID: signedTeam,
            signatureState: .signed,
            applicationGroups: [signedGroup]
        )

        let collector = AppIdentitySignalCollector(
            bundleInfoReader: StubBundleInfoReader(entries: bundleEntries),
            codeSignatureReader: StubCodeSignatureReader(entries: sigEntries),
            containerReader: StubSandboxContainerReader(entries: containerEntries),
            receiptReader: StubPackageReceiptReader(receiptsByPath: [:], batchesByDirectory: [:])
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )

        for (state, bundleID, fileID) in states {
            let signal = sigEntries["/VirtualApps/\(bundleID).app"]
            #expect(signal?.signatureState == state)
            #expect(signal?.trustedTeamID == nil)
            #expect(signal?.trustedApplicationGroups.isEmpty == true)

            let result = try collector.collectAppRecord(
                installation: FileIdentity(volumeID: 1, fileID: fileID),
                atAppURL: URL(fileURLWithPath: "/VirtualApps/\(bundleID).app"),
                candidateContainerURLs: [URL(fileURLWithPath: fakeGroupPath)],
                observedAt: fixedDate
            )
            #expect(result.record.identity.teamID == nil)
            #expect(result.record.containers.isEmpty)
            builder.addCollectionResult(result)
        }

        let signedResult = try collector.collectAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 6004),
            atAppURL: URL(fileURLWithPath: signedAppPath),
            candidateContainerURLs: [URL(fileURLWithPath: signedGroupPath)],
            observedAt: fixedDate
        )
        #expect(signedResult.record.identity.teamID == signedTeam)
        #expect(signedResult.record.containers.count == 1)
        builder.addCollectionResult(signedResult)

        let graph = builder.build()
        #expect(graph.teamIndex[fakeTeam] == nil)
        #expect(graph.appGroupIndex[fakeGroup] == nil)
        #expect(graph.teamIndex[signedTeam]?.count == 1)
        #expect(graph.appGroupIndex[signedGroup]?.count == 1)
    }

    // MARK: - 隔离临时目录 Plist 夹具 -> 反向共享阻断图 -> 临时 SQLite 归属账本端到端回归

    @Test func tempDirectoryMockBundlesContainersReceiptsAndLedgerEndToEnd() async throws {
        let sandbox = try TempFixtureSandbox()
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

        // 本测试不调 Security 系统签名 API，统一使用保守 .unknown 注入替身
        let collector = sandbox.makeFixtureCollector()
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 2)
        #expect(receiptBatch.readFailures.isEmpty)

        let copy1ID = try sandbox.root.inspectDirectoryIdentity(at: copy1URL)
        let copy2ID = try sandbox.root.inspectDirectoryIdentity(at: copy2URL)
        let toolAID = try sandbox.root.inspectDirectoryIdentity(at: toolAURL)
        let toolBID = try sandbox.root.inspectDirectoryIdentity(at: toolBURL)

        let copy1Result = try collector.collectAppRecord(
            installation: copy1ID,
            atAppURL: copy1URL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let copy2Result = try collector.collectAppRecord(
            installation: copy2ID,
            atAppURL: copy2URL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let toolAResult = try collector.collectAppRecord(
            installation: toolAID,
            atAppURL: toolAURL,
            candidateContainerURLs: [toolAContainerURL],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let toolBResult = try collector.collectAppRecord(
            installation: toolBID,
            atAppURL: toolBURL,
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )

        #expect(copy1Result.record.identity.signatureState == .unknown)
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
        let sharedIdentity = try sandbox.root.inspectDirectoryIdentity(at: sharedComponentURL)
        let containerIdentity = try sandbox.root.inspectDirectoryIdentity(at: toolAContainerURL)

        let pathToNodeID = try await sandbox.seedFileNodes([
            (copy1Result.record.bundlePath, "Editor.app", copy1ID),
            (copy2Result.record.bundlePath, "Editor.app", copy2ID),
            (toolAResult.record.bundlePath, "ToolA.app", toolAID),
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
        #expect(persistedFileIDs == Set([copy1ID.fileID, copy2ID.fileID]))

        let sharedNodeID = try #require(pathToNodeID[canonicalSharedPath])
        let sharedEdges = try await ledger2.ownershipEdges(fileNodeID: sharedNodeID)
        #expect(sharedEdges.count == 2)
        #expect(sharedEdges.allSatisfy { $0.evidence == .references })

        let containerNodeID = try #require(pathToNodeID[canonicalToolAContainerPath])
        let containerEdges = try await ledger2.ownershipEdges(fileNodeID: containerNodeID)
        #expect(containerEdges.count == 1)
        #expect(containerEdges.first?.evidence == .ownedBy)

        let copy1NodeID = try #require(pathToNodeID[copy1Result.record.bundlePath])
        let copy1Edges = try await ledger2.ownershipEdges(fileNodeID: copy1NodeID)
        #expect(copy1Edges.count == 1)
        #expect(copy1Edges.first?.evidence == .ownedBy)
    }

    @Test func tempDirectorySharedAppGroupBlocksContainerAndSubpathWithLedger() async throws {
        let sandbox = try TempFixtureSandbox()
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

        let collector = sandbox.makeFixtureCollector(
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

        let writerID = try sandbox.root.inspectDirectoryIdentity(at: writerURL)
        let readerID = try sandbox.root.inspectDirectoryIdentity(at: readerURL)
        let writerResult = try collector.collectAppRecord(
            installation: writerID,
            atAppURL: URL(fileURLWithPath: canonicalWriterPath),
            candidateContainerURLs: [groupContainerURL],
            observedAt: fixedDate
        )
        let readerResult = try collector.collectAppRecord(
            installation: readerID,
            atAppURL: URL(fileURLWithPath: canonicalReaderPath),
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

    @Test func tempDirectoryCorruptAndEscapingFixturesDegradeCoverageToIncomplete() throws {
        #expect(throws: SpaceGuardError.self) {
            _ = try FixtureTempRoot(rootURL: URL(fileURLWithPath: "/"))
        }

        let sandbox = try TempFixtureSandbox()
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

        let collector = sandbox.makeFixtureCollector()
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 1)
        #expect(receiptBatch.readFailures.count == 2)

        let validID = try sandbox.root.inspectDirectoryIdentity(at: validAppURL)
        let validResult = try collector.collectAppRecord(
            installation: validID,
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

// MARK: - 测试文件私有：隔离临时目录 Plist 读取器与沙盒辅助（绝不调 Security 或扫描系统目录）

private struct FixtureTempRoot {
    let canonicalPath: String
    let declaredPath: String
    let identity: FileIdentity

    init(rootURL: URL) throws {
        let rawPath = Self.trimTrailingSlash(rootURL.path)
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0), rawPath != "/" else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "测试临时根路径非法或拒绝 '/'")
        }
        guard let resolvedPtr = Darwin.realpath(rawPath, nil) else {
            throw SpaceGuardError.systemCallFailed(operation: "realpath", path: rawPath, errnoCode: errno)
        }
        defer { free(resolvedPtr) }
        let resolvedPath = Self.trimTrailingSlash(String(cString: resolvedPtr))
        guard resolvedPath != "/" else {
            throw SpaceGuardError.invalidPath(path: resolvedPath, reason: "测试临时根不允许解析为 '/'")
        }

        let fd = Darwin.open(resolvedPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            throw SpaceGuardError.systemCallFailed(operation: "open", path: resolvedPath, errnoCode: errno)
        }
        defer { _ = Darwin.close(fd) }

        self.canonicalPath = resolvedPath
        self.declaredPath = rawPath
        self.identity = try Self.statIdentity(fd: fd, path: resolvedPath, expectDirectory: true)
    }

    func resolveRelativeComponents(for targetURL: URL) throws -> (canonicalTargetPath: String, components: [String]) {
        let rawPath = Self.trimTrailingSlash(targetURL.path)
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0), !parts.contains("."), !parts.contains("..") else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "测试目标路径非法")
        }

        let suffix: String?
        if rawPath == canonicalPath || rawPath == declaredPath {
            suffix = ""
        } else if rawPath.hasPrefix(canonicalPath + "/") {
            suffix = String(rawPath.dropFirst(canonicalPath.count + 1))
        } else if rawPath.hasPrefix(declaredPath + "/") {
            suffix = String(rawPath.dropFirst(declaredPath.count + 1))
        } else {
            suffix = nil
        }

        guard let suffix else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "目标不在测试临时根内")
        }
        let components = suffix.isEmpty ? [] : suffix.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let canonical = components.isEmpty ? canonicalPath : canonicalPath + "/" + components.joined(separator: "/")
        return (canonical, components)
    }

    func canonicalizePathIfInside(_ rawPath: String) -> String {
        guard let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(rawPath) else { return rawPath }
        if normalized == declaredPath { return canonicalPath }
        if normalized.hasPrefix(declaredPath + "/") {
            return canonicalPath + String(normalized.dropFirst(declaredPath.count))
        }
        return normalized
    }

    func inspectDirectoryIdentity(at directoryURL: URL) throws -> FileIdentity {
        let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
        _ = Darwin.close(opened.fd)
        return opened.identity
    }

    func readPlistDictionary(at fileURL: URL) throws -> (dictionary: [String: Any], canonicalPath: String) {
        let opened = try openAnchoredDescriptor(for: fileURL, expectDirectory: false)
        defer { _ = Darwin.close(opened.fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(opened.fd, base, raw.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw SpaceGuardError.systemCallFailed(operation: "read", path: opened.canonicalPath, errnoCode: errno)
            }
            data.append(buffer, count: count)
        }

        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw SpaceGuardError.invalidPath(path: opened.canonicalPath, reason: "plist 根节点必须为字典")
        }
        return (dict, opened.canonicalPath)
    }

    func listDirectoryEntryNames(at directoryURL: URL) throws -> (names: [String], canonicalPath: String) {
        let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
        guard let dirPtr = Darwin.fdopendir(opened.fd) else {
            let code = errno
            _ = Darwin.close(opened.fd)
            throw SpaceGuardError.systemCallFailed(operation: "fdopendir", path: opened.canonicalPath, errnoCode: code)
        }
        defer { _ = Darwin.closedir(dirPtr) }

        var names: [String] = []
        while let entry = Darwin.readdir(dirPtr) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return (names.sorted(), opened.canonicalPath)
    }

    private func openAnchoredDescriptor(
        for targetURL: URL,
        expectDirectory: Bool
    ) throws -> (fd: Int32, identity: FileIdentity, canonicalPath: String) {
        let resolved = try resolveRelativeComponents(for: targetURL)
        var currentFD = Darwin.open(canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if currentFD < 0 {
            throw SpaceGuardError.systemCallFailed(operation: "open", path: canonicalPath, errnoCode: errno)
        }

        do {
            let rootStat = try Self.statIdentity(fd: currentFD, path: canonicalPath, expectDirectory: true)
            if resolved.components.isEmpty {
                guard expectDirectory else {
                    throw SpaceGuardError.invalidPath(path: canonicalPath, reason: "期望文件但目标是根目录")
                }
                return (currentFD, rootStat, resolved.canonicalTargetPath)
            }

            var currentPath = canonicalPath
            for (index, part) in resolved.components.enumerated() {
                let isLast = (index == resolved.components.count - 1)
                let dirFlag = isLast ? expectDirectory : true
                let flags: Int32 = dirFlag ? (O_RDONLY | O_DIRECTORY | O_NOFOLLOW) : (O_RDONLY | O_NOFOLLOW)
                currentPath += "/" + part
                let nextFD = Darwin.openat(currentFD, part, flags)
                if nextFD < 0 {
                    throw SpaceGuardError.systemCallFailed(operation: "openat", path: currentPath, errnoCode: errno)
                }
                _ = Darwin.close(currentFD)
                currentFD = nextFD
                let id = try Self.statIdentity(fd: currentFD, path: currentPath, expectDirectory: dirFlag)
                if isLast {
                    return (currentFD, id, resolved.canonicalTargetPath)
                }
            }
            throw SpaceGuardError.invalidPath(path: resolved.canonicalTargetPath, reason: "空遍历状态")
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    private static func statIdentity(fd: Int32, path: String, expectDirectory: Bool) throws -> FileIdentity {
        var st = stat()
        if Darwin.fstat(fd, &st) != 0 {
            throw SpaceGuardError.systemCallFailed(operation: "fstat", path: path, errnoCode: errno)
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK || (expectDirectory && kind != S_IFDIR) || (!expectDirectory && kind != S_IFREG) {
            throw SpaceGuardError.invalidPath(path: path, reason: "文件类型不符合预期或命中符号链接")
        }
        return FileIdentity(volumeID: UInt64(UInt32(bitPattern: st.st_dev)), fileID: UInt64(st.st_ino))
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

private struct FixtureTempBundleInfoReader: BundleInfoReading {
    let root: FixtureTempRoot

    func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        _ = try root.inspectDirectoryIdentity(at: appURL)
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        let parsed = try root.readPlistDictionary(at: infoURL)
        guard let bundleID = parsed.dictionary["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: "缺少 CFBundleIdentifier")
        }
        return AppBundleInfoSignal(
            bundleID: bundleID,
            displayName: parsed.dictionary["CFBundleDisplayName"] as? String,
            shortVersion: parsed.dictionary["CFBundleShortVersionString"] as? String
        )
    }
}

private struct FixtureTempSandboxContainerReader: SandboxContainerReading {
    let root: FixtureTempRoot

    func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        _ = try root.inspectDirectoryIdentity(at: containerURL)
        let canonicalContainer = try root.resolveRelativeComponents(for: containerURL).canonicalTargetPath
        let metaURL = containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
        let parsed = try root.readPlistDictionary(at: metaURL)
        guard let metadataID = parsed.dictionary["MCMMetadataIdentifier"] as? String, !metadataID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: "缺少 MCMMetadataIdentifier")
        }
        let contentClass = (parsed.dictionary["MCMMetadataContentClass"] as? NSNumber)?.intValue
        let isGroup = (contentClass == 7)
            || URL(fileURLWithPath: canonicalContainer).deletingLastPathComponent().lastPathComponent == "Group Containers"
        return SandboxContainerSignal(
            metadataIdentifier: metadataID,
            containerPath: canonicalContainer,
            isGroupContainer: isGroup
        )
    }
}

private struct FixtureTempPackageReceiptReader: PackageReceiptReading {
    let root: FixtureTempRoot

    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let parsed = try root.readPlistDictionary(at: receiptURL)
        guard let packageID = parsed.dictionary["PackageIdentifier"] as? String, !packageID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: "缺少 PackageIdentifier")
        }
        let prefix = root.canonicalizePathIfInside((parsed.dictionary["InstallPrefixPath"] as? String) ?? "/")
        let rawPaths = (parsed.dictionary["OwnedPaths"] as? [String]) ?? []
        let owned = rawPaths.compactMap { entry -> String? in
            let full = entry.hasPrefix("/") ? entry : (prefix == "/" ? "/\(entry)" : "\(prefix)/\(entry)")
            return InstalledAppRecord.normalizeLexicalAbsolutePath(root.canonicalizePathIfInside(full))
        }
        return PackageReceiptSignal(
            packageID: packageID,
            installPrefixPath: prefix,
            ownedPaths: owned,
            receiptPath: parsed.canonicalPath
        )
    }

    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let listing = try root.listDirectoryEntryNames(at: directoryURL)
        var receipts: [PackageReceiptSignal] = []
        var failures: [SignalReadFailure] = []
        for name in listing.names where name.hasSuffix(".plist") {
            let entryURL = URL(fileURLWithPath: listing.canonicalPath, isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            do {
                receipts.append(try readReceipt(atURL: entryURL))
            } catch {
                failures.append(SignalReadFailure(path: entryURL.path, kind: .packageReceipt, reason: error.localizedDescription))
            }
        }
        return PackageReceiptBatchResult(receipts: receipts, readFailures: failures)
    }
}

private struct TempFixtureSandbox {
    let baseURL: URL
    let root: FixtureTempRoot
    let databaseURL: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardTempGraph-\(UUID().uuidString)", isDirectory: true)
        let rootDir = base.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        self.baseURL = base
        self.root = try FixtureTempRoot(rootURL: rootDir)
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

    func makeFixtureCollector(
        codeSignatureReader: (any CodeSignatureReading)? = nil
    ) -> AppIdentitySignalCollector {
        AppIdentitySignalCollector(
            bundleInfoReader: FixtureTempBundleInfoReader(root: root),
            codeSignatureReader: codeSignatureReader ?? StubCodeSignatureReader(entries: [:]),
            containerReader: FixtureTempSandboxContainerReader(root: root),
            receiptReader: FixtureTempPackageReceiptReader(root: root)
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
