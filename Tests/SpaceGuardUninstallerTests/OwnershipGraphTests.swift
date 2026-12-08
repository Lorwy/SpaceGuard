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
}

struct OwnershipGraphTests {
    private let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)

    @Test func readonlySignalReadersParseSyntheticFixturesAndRejectSymlinksAndZeroIdentity() throws {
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

        let signatureStub = StubCodeSignatureReader(signalsByBundlePath: [
            appURL.path: AppCodeSignatureSignal(
                teamID: "TEAMALPHA1",
                signatureState: .signed,
                applicationGroups: ["group.com.example.alpha"]
            )
        ])
        let collector = AppIdentitySignalCollector(codeSignatureReader: signatureStub)
        let receipts = try collector.loadReceipts(fromDirectoryURL: fixture.receiptsURL)
        let record = try collector.collectAppRecord(
            atAppURL: appURL,
            candidateContainerURLs: [containerURL],
            receipts: receipts,
            observedAt: fixedDate
        )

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

        // 验证符号链接拦截：指向合法 .app 的符号链接必须被拒绝
        let symlinkAppURL = fixture.rootURL.appendingPathComponent("Apps/AlphaAlias.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkAppURL, withDestinationURL: appURL)
        #expect(throws: SpaceGuardError.self) {
            _ = try collector.collectAppRecord(atAppURL: symlinkAppURL)
        }

        // 验证零身份拒绝：volumeID == 0 或 fileID == 0 必须抛出错误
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

        // 绝不合并同 Bundle ID 的第二副本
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
        let containerSignal = try LocalSandboxContainerReader().readContainerMetadata(atContainerURL: groupContainerURL)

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

    @Test func weakSignalsAndUntrustedSignaturesAreNeverExclusiveOrDefaultSelected() throws {
        let fixture = try SyntheticAppFixtureWorkspace()
        defer { fixture.cleanup() }

        let signedApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 4001),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/NoteStudio.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.notestudio", displayName: "NoteStudio"),
            codeSignature: AppCodeSignatureSignal(teamID: "TEAMNOTE", signatureState: .signed),
            observedAt: fixedDate
        )
        let unsignedApp = try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: 4002),
            bundlePath: fixture.rootURL.appendingPathComponent("Apps/AdhocTool.app").path,
            bundleInfo: AppBundleInfoSignal(bundleID: "com.example.adhoctool", displayName: "AdhocTool"),
            codeSignature: AppCodeSignatureSignal(teamID: nil, signatureState: .unsigned),
            observedAt: fixedDate
        )

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        builder.addApps([signedApp, unsignedApp])
        let graph = builder.build()

        // 仅目录名模糊匹配：不得判为独占，不得默认选中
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

        // 未签名应用即使关联了 Bundle ID，也不得判为独占或默认选中
        let adhocCachePath = fixture.homeURL.appendingPathComponent("Library/Caches/com.example.adhoctool").path
        let unsignedAssessment = graph.assess(
            target: CandidateTargetInput(
                path: adhocCachePath,
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.adhoctool",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(unsignedAssessment.ownershipClassification == .weakOrUncertain)
        #expect(!unsignedAssessment.defaultSelected)
        #expect(unsignedAssessment.effectiveRisk >= .r2)
    }

    @Test func evidenceGapDenylistAndLedgerPersistenceRoundTrip() async throws {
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

        // 1. 证据缺口（partialVolumes）禁止默认选中
        var incompleteBuilder = OwnershipGraphBuilder(
            discoveryCoverage: .partialVolumes,
            denylist: HardcodedDenylist(homeDirectory: fixture.homeURL.path)
        )
        incompleteBuilder.addApp(soloApp)
        let incompleteGraph = incompleteBuilder.build()
        let gapAssessment = incompleteGraph.assess(
            target: CandidateTargetInput(
                path: uniqueCachePath,
                isDirectory: true,
                kind: .caches,
                associatedBundleID: "com.example.solo",
                baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(gapAssessment.hasEvidenceGap)
        #expect(!gapAssessment.defaultSelected)
        #expect(gapAssessment.effectiveRisk >= .r2)

        // 2. 完整覆盖下独占 R1 缓存允许默认选中，而 Denylist 路径永远 R4 阻断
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
                associatedBundleID: "com.example.solo",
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
