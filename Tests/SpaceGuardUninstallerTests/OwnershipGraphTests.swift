import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardUninstaller

/// 可注入静态代码签名探针（仅用于合成夹具测试，不触碰真实系统应用）。
private struct StubCodeSignatureReader: CodeSignatureReading {
    let signalsByBundlePath: [String: AppCodeSignatureSignal]

    func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        return signalsByBundlePath[normalized] ?? AppCodeSignatureSignal(signatureState: .unknown)
    }
}

/// 临时合成夹具工作区，测试结束时自动清理。
private struct SyntheticAppFixtureWorkspace {
    let rootURL: URL
    let homeURL: URL
    let receiptsURL: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardUninstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.rootURL = base
        self.homeURL = base.appendingPathComponent("Home", isDirectory: true)
        self.receiptsURL = base.appendingPathComponent("Receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: receiptsURL, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func createAppBundle(
        relativePath: String,
        bundleID: String,
        displayName: String,
        version: String = "1.0.0",
        privilegedExecutables: [String: String] = [:]
    ) throws -> URL {
        let appURL = rootURL.appendingPathComponent(relativePath, isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        var plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleDisplayName": displayName,
            "CFBundleName": displayName,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "100",
            "CFBundleExecutable": displayName
        ]
        if !privilegedExecutables.isEmpty {
            plist["SMPrivilegedExecutables"] = privilegedExecutables
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist", isDirectory: false))
        return appURL
    }

    func createSandboxContainer(relativePath: String, metadataIdentifier: String) throws -> URL {
        let containerURL = rootURL.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
        let plist: [String: Any] = ["MCMMetadataIdentifier": metadataIdentifier]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(
            to: containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
        )
        return containerURL
    }

    func createReceipt(
        fileName: String,
        packageID: String,
        installPrefixPath: String,
        ownedPaths: [String]
    ) throws -> URL {
        let receiptURL = receiptsURL.appendingPathComponent(fileName, isDirectory: false)
        let plist: [String: Any] = [
            "PackageIdentifier": packageID,
            "InstallPrefixPath": installPrefixPath,
            "Paths": ownedPaths
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: receiptURL)
        return receiptURL
    }

    func makeCollector(signatures: [String: AppCodeSignatureSignal]) -> AppIdentitySignalCollector {
        let roots = [rootURL.path]
        return AppIdentitySignalCollector(
            allowedRootPaths: roots,
            bundleInfoReader: LocalBundleInfoReader(allowedRootPaths: roots),
            codeSignatureReader: StubCodeSignatureReader(signalsByBundlePath: signatures),
            containerReader: LocalSandboxContainerReader(allowedRootPaths: roots),
            receiptReader: LocalPackageReceiptReader(allowedRootPaths: roots)
        )
    }
}

struct OwnershipGraphTests {
    private let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)

    @Test func readonlySignalReadersEnforceAllowedRootsRejectSymlinksAndZeroIdentity() throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let appURL = try fixture.createAppBundle(
            relativePath: "Apps/Alpha.app",
            bundleID: "com.example.alpha",
            displayName: "Alpha",
            version: "2.1.0",
            privilegedExecutables: ["com.example.alpha.helper": "anchor apple generic"]
        )
        let containerURL = try fixture.createSandboxContainer(
            relativePath: "Home/Library/Containers/com.example.alpha",
            metadataIdentifier: "com.example.alpha"
        )
        _ = try fixture.createReceipt(
            fileName: "com.example.alpha.plist",
            packageID: "com.example.alpha",
            installPrefixPath: fixture.rootURL.path,
            ownedPaths: ["Apps/Alpha.app", "Home/Library/Application Support/Alpha/shared.dat"]
        )

        // 未配置已验证扫描根时必须拒绝本地读取
        let unverifiedReader = LocalBundleInfoReader()
        #expect(throws: SpaceGuardError.self) {
            _ = try unverifiedReader.readBundleInfo(atAppURL: appURL)
        }

        let collector = fixture.makeCollector(signatures: [
            appURL.path: AppCodeSignatureSignal(
                teamID: "TEAMALPHA1",
                signatureState: .signed,
                applicationGroups: ["group.com.example.alpha"]
            )
        ])
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: fixture.receiptsURL)
        #expect(receiptBatch.readFailures.isEmpty)

        let collection = try collector.collectAppRecord(
            atAppURL: appURL,
            candidateContainerURLs: [containerURL],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        let record = collection.record

        #expect(collection.readFailures.isEmpty)
        #expect(record.identity.bundleID == "com.example.alpha")
        #expect(record.identity.teamID == "TEAMALPHA1")
        #expect(record.identity.name == "Alpha")
        #expect(record.identity.version == "2.1.0")
        #expect(record.identity.signatureState == .signed)
        #expect(record.installationKey.isValid)
        #expect(record.bundleInfo.privilegedExecutables["com.example.alpha.helper"] == "anchor apple generic")
        #expect(record.containers.count == 1)
        #expect(record.containers.first?.metadataIdentifier == "com.example.alpha")
        #expect(record.packageReceipts.count == 1)

        // 符号链接拦截：指向合法 .app 的符号链接必须被拒绝
        let symlinkAppURL = fixture.rootURL.appendingPathComponent("Apps/AlphaAlias.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkAppURL, withDestinationURL: appURL)
        #expect(throws: SpaceGuardError.self) {
            _ = try collector.collectAppRecord(atAppURL: symlinkAppURL)
        }

        // 零身份拒绝：volumeID == 0 或 fileID == 0 必须抛出错误
        #expect(throws: SpaceGuardError.self) {
            _ = try InstalledAppRecord(
                installation: FileIdentity(volumeID: 0, fileID: 123),
                bundlePath: appURL.path,
                bundleInfo: AppBundleInfoSignal(bundleID: "com.example.alpha"),
                codeSignature: AppCodeSignatureSignal(signatureState: .signed)
            )
        }
        #expect(throws: SpaceGuardError.self) {
            _ = try InstalledAppRecord(
                installation: FileIdentity(volumeID: 1, fileID: 0),
                bundlePath: appURL.path,
                bundleInfo: AppBundleInfoSignal(bundleID: "com.example.alpha"),
                codeSignature: AppCodeSignatureSignal(signatureState: .signed)
            )
        }
    }

    @Test func partialReadFailuresAreRetainedAndPreventExclusiveClassification() throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let appURL = try fixture.createAppBundle(
            relativePath: "Apps/Beta.app",
            bundleID: "com.example.beta",
            displayName: "Beta"
        )
        let validContainerURL = try fixture.createSandboxContainer(
            relativePath: "Home/Library/Containers/com.example.beta",
            metadataIdentifier: "com.example.beta"
        )
        // 制造一个缺少 metadata.plist 的损坏容器目录，以及一个损坏的收据 plist
        let brokenContainerURL = fixture.homeURL.appendingPathComponent("Library/Containers/com.example.broken", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenContainerURL, withIntermediateDirectories: true)
        let brokenReceiptURL = fixture.receiptsURL.appendingPathComponent("broken.plist", isDirectory: false)
        try Data("not a valid plist".utf8).write(to: brokenReceiptURL)

        let collector = fixture.makeCollector(signatures: [
            appURL.path: AppCodeSignatureSignal(teamID: "TEAMBETA", signatureState: .signed)
        ])
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: fixture.receiptsURL)
        #expect(receiptBatch.readFailures.count == 1)

        let collection = try collector.collectAppRecord(
            atAppURL: appURL,
            candidateContainerURLs: [validContainerURL, brokenContainerURL],
            receipts: receiptBatch.receipts,
            observedAt: fixedDate
        )
        #expect(collection.readFailures.count == 1)
        #expect(collection.unverifiedRoots == [brokenContainerURL.path])

        // 即使构建器显式传入 .complete，只要存在读取失败或未验证根，也必须降级并禁止判独占
        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        builder.addCollectionResult(collection)
        builder.addReceiptBatchFailures(receiptBatch)
        let graph = builder.build()

        #expect(graph.hasCoverageGap)
        #expect(graph.discoveryCoverage == .incomplete)
        #expect(graph.readFailures.count == 2)

        let assessment = graph.assess(
            target: CandidateTargetInput(
                path: validContainerURL.path,
                isDirectory: true,
                kind: .sandboxContainer,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(assessment.ownershipClassification == .uncertainDueToCoverageGap)
        #expect(assessment.hasEvidenceGap)
        #expect(!assessment.defaultSelected)
        #expect(assessment.effectiveRisk >= .r2)
    }

    @Test func duplicateBundleCopyBlocksSharedServiceDirectories() throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let copy1 = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 1001),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/Copy1/Editor.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.editor", displayName: "Editor"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAM123", signatureState: .signed),
            observedAt: fixedDate
        )
        let copy2 = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 2, fileID: 2002),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/Copy2/Editor.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.editor", displayName: "Editor"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAM123", signatureState: .signed),
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        builder.addApps([copy1, copy2])
        let graph = builder.build()

        #expect(graph.appsByKey.count == 2)
        #expect(graph.bundleIndex["com.example.editor"]?.count == 2)

        let cachePath = fixture.homeURL.appendingPathComponent("Library/Caches/com.example.editor").path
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
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let groupID = "group.com.example.shared"
        let groupContainerURL = try fixture.createSandboxContainer(
            relativePath: "Home/Library/Group Containers/\(groupID)",
            metadataIdentifier: groupID
        )
        let containerSignal = try LocalSandboxContainerReader(allowedRootPaths: [fixture.rootURL.path])
            .readContainerMetadata(atContainerURL: groupContainerURL)

        let appA = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 3001),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/SuiteWriter.app").path,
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
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/SuiteReader.app").path,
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
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        builder.addApps([appA, appB])
        let graph = builder.build()

        #expect(graph.appGroupIndex[groupID]?.count == 2)
        #expect(graph.teamIndex["TEAMSHARED"]?.count == 2)

        let assessment = graph.assess(
            target: CandidateTargetInput(
                path: groupContainerURL.path,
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

    @Test func bundleIDHintWithoutObjectBindingAndUntrustedSignaturesAreWeakOrUncertain() throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let signedApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 4001),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/NoteStudio.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.notestudio", displayName: "NoteStudio"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAMNOTE", signatureState: .signed),
            observedAt: fixedDate
        )
        let unsignedContainerPath = fixture.homeURL.appendingPathComponent("Library/Containers/com.example.adhoctool").path
        let unsignedApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 4002),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/AdhocTool.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.adhoctool", displayName: "AdhocTool"),
            codeSignature: AppCodeSignatureSignal(teamID: nil, signatureState: .unsigned),
            containers: [
                SandboxContainerSignal(
                    metadataIdentifier: "com.example.adhoctool",
                    containerPath: unsignedContainerPath,
                    isGroupContainer: false
                )
            ],
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        builder.addApps([signedApp, unsignedApp])
        let graph = builder.build()

        // 1. 仅有 associatedBundleID 线索、无容器/收据等对象绑定数据时，必须降级为弱关联线索
        let unverifiedCachePath = fixture.homeURL.appendingPathComponent("Library/Caches/com.example.notestudio").path
        let hintOnlyAssessment = graph.assess(
            target: CandidateTargetInput(
                path: unverifiedCachePath,
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.notestudio",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(hintOnlyAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!hintOnlyAssessment.defaultSelected)
        #expect(hintOnlyAssessment.effectiveRisk >= .r2)
        #expect(hintOnlyAssessment.edges.allSatisfy { $0.evidence == .observedWith && $0.strength == .weak })

        // 2. 仅目录名模糊匹配同样不得判为独占或默认选中
        let fuzzySupportPath = fixture.homeURL.appendingPathComponent("Library/Application Support/Note").path
        let weakAssessment = graph.assess(
            target: CandidateTargetInput(
                path: fuzzySupportPath,
                isDirectory: true,
                kind: .applicationSupport,
                weakNameMatchHint: "Note",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(weakAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!weakAssessment.defaultSelected)
        #expect(weakAssessment.effectiveRisk >= .r2)

        // 3. 未签名应用即使有容器对象绑定，也不得判为独占或默认选中
        let unsignedAssessment = graph.assess(
            target: CandidateTargetInput(
                path: unsignedContainerPath,
                isDirectory: true,
                kind: .sandboxContainer,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(unsignedAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!unsignedAssessment.defaultSelected)
        #expect(unsignedAssessment.effectiveRisk >= .r2)
    }

    @Test func defaultUnknownCoverageBlocksExclusiveAndLedgerPersistenceRoundTrip() async throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let uniqueCachePath = fixture.homeURL.appendingPathComponent("Library/Caches/com.example.solo").path
        let soloApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 5001),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/Solo.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.solo", displayName: "Solo"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAMSOLO", signatureState: .signed),
            packageReceipts: [
                PackageReceiptSignal(
                    packageID: "com.example.solo",
                    installPrefixPath: fixture.rootURL.path,
                    ownedPaths: [uniqueCachePath]
                )
            ],
            observedAt: fixedDate
        )

        // 1. 默认构造器为 .unknown，即使有强收据路径绑定也绝不允许判独占
        var defaultBuilder = OwnershipGraphBuilder(
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        defaultBuilder.addApp(soloApp)
        let defaultGraph = defaultBuilder.build()
        #expect(defaultGraph.discoveryCoverage == .unknown)

        let unknownAssessment = defaultGraph.assess(
            target: CandidateTargetInput(
                path: uniqueCachePath,
                isDirectory: true,
                kind: .caches,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(unknownAssessment.ownershipClassification == .uncertainDueToCoverageGap)
        #expect(unknownAssessment.hasEvidenceGap)
        #expect(!unknownAssessment.defaultSelected)
        #expect(unknownAssessment.effectiveRisk >= .r2)

        // 2. 显式提供 .complete 覆盖证明 + 强收据路径绑定，才允许判为独占；Denylist 永远 R4 阻断
        var completeBuilder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        completeBuilder.addApp(soloApp)
        let completeGraph = completeBuilder.build()

        let exclusiveAssessment = completeGraph.assess(
            target: CandidateTargetInput(
                path: uniqueCachePath,
                isDirectory: true,
                kind: .caches,
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(exclusiveAssessment.ownershipClassification == .exclusive)
        #expect(exclusiveAssessment.defaultSelected)
        #expect(exclusiveAssessment.effectiveRisk == .r1)

        let sshPath = fixture.homeURL.appendingPathComponent(".ssh").path
        let denylistAssessment = completeGraph.assess(
            target: CandidateTargetInput(path: sshPath, isDirectory: true, baseRisk: .r1),
            at: fixedDate
        )
        #expect(denylistAssessment.conflictState == .denylistProtected)
        #expect(denylistAssessment.ownershipClassification == .protected)
        #expect(denylistAssessment.isBlockedFromSelection)
        #expect(!denylistAssessment.defaultSelected)
        #expect(denylistAssessment.effectiveRisk == .r4)
        #expect(denylistAssessment.denylistMatch != nil)

        // 3. 可选 FeatureLedger 持久化往返验证
        let dbURL = fixture.rootURL.appendingPathComponent("ledger.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        let scanID = try await storage.beginScan(rootPath: fixture.rootURL.path, startedAt: fixedDate)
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
        let appIDs = try await completeGraph.persist(
            to: ledger,
            fileNodeIDsByPath: [uniqueCachePath: storedNodeID]
        )
        #expect(appIDs[soloApp.installationKey] != nil)

        let persistedApps = try await ledger.appIdentities(bundleID: "com.example.solo")
        #expect(persistedApps.count == 1)
        #expect(persistedApps.first?.app == soloApp.identity)

        let persistedEdges = try await ledger.ownershipEdges(fileNodeID: storedNodeID)
        #expect(persistedEdges.count == 1)
        #expect(persistedEdges.first?.evidence == .installedBy)
        try await ledger.close()
    }
}
