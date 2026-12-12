import Darwin
import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardUninstaller

// MARK: - 纯内存注入读取器（绝不触碰本地磁盘 .app 或 /var/db/receipts）

private struct StubBundleInfoReader: InstallationBoundBundleInfoReading {
    let entries: [String: Result<AppBundleInfoSignal, SpaceGuardError>]
    let identities: [String: FileIdentity]

    func readBundleInfo(atAppURL appURL: URL, expectedIdentity: FileIdentity) throws -> AppBundleInfoSignal {
        let key = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        guard identities[key] == expectedIdentity else {
            throw SpaceGuardError.toctouMismatch(path: key, reason: "内存夹具的安装身份不匹配")
        }
        return try readBundleInfo(atAppURL: appURL)
    }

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

/// 不具备核验能力；若触发任何读取就让用例失败。
private struct UnexpectedOwnershipReads: BundleInfoReading, CodeSignatureReading, SandboxContainerReading, PackageReceiptReading {
    var withBinding: any InstallationBoundBundleInfoReading { Bound() }

    private struct Bound: InstallationBoundBundleInfoReading {
        func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
            try UnexpectedOwnershipReads().readBundleInfo(atAppURL: appURL)
        }

        func readBundleInfo(atAppURL appURL: URL, expectedIdentity: FileIdentity) throws -> AppBundleInfoSignal {
            try UnexpectedOwnershipReads().readBundleInfo(atAppURL: appURL)
        }
    }

    func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        Issue.record("拒绝前不应读取 Bundle Info")
        throw SpaceGuardError.invalidPath(path: appURL.path, reason: "非预期测试读取")
    }

    func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        Issue.record("拒绝前不应读取签名信号")
        return AppCodeSignatureSignal(signatureState: .unknown)
    }

    func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        Issue.record("拒绝前不应读取容器")
        throw SpaceGuardError.invalidPath(path: containerURL.path, reason: "非预期测试读取")
    }

    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        Issue.record("拒绝前不应读取收据")
        throw SpaceGuardError.invalidPath(path: receiptURL.path, reason: "非预期测试读取")
    }

    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        Issue.record("拒绝前不应读取收据目录")
        throw SpaceGuardError.invalidPath(path: directoryURL.path, reason: "非预期测试读取")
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
            ], identities: [appPath: .init(volumeID: 1, fileID: 101)]),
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

    @Test func collectorDoesNotReadSignalsWithoutInstallationBinding() throws {
        let readers = UnexpectedOwnershipReads()
        let url = URL(fileURLWithPath: "/VirtualFixture/Offline.app")
        let collector = AppIdentitySignalCollector(
            bundleInfoReader: readers, codeSignatureReader: readers, containerReader: readers, receiptReader: readers
        )
        let identity = FileIdentity(volumeID: 1, fileID: 10)
        #expect(throws: SpaceGuardError.toctouMismatch(path: url.path, reason: "Bundle Info 读取器无法核验上游安装身份")) {
            _ = try collector.collectAppRecord(installation: identity, atAppURL: url, candidateContainerURLs: [url])
        }

        let bound = AppIdentitySignalCollector(
            bundleInfoReader: readers.withBinding, codeSignatureReader: readers, containerReader: readers, receiptReader: readers
        )
        #expect(throws: SpaceGuardError.toctouMismatch(path: url.path, reason: "拒绝零值上游安装身份")) {
            _ = try bound.collectAppRecord(installation: .init(volumeID: 0, fileID: 10), atAppURL: url)
        }
        #expect(throws: SpaceGuardError.toctouMismatch(path: url.path, reason: "拒绝零值上游安装身份")) {
            _ = try bound.collectAppRecord(installation: .init(volumeID: 1, fileID: 0), atAppURL: url)
        }
    }

    @Test func collectorPreservesPlainFixtureBindingAndUnknownSignature() throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }
        let appURL = try sandbox.createMockApp(
            relativePath: "Apps/Plain.app", bundleID: "com.example.plain", displayName: "Plain"
        )
        let identity = try sandbox.root.inspectDirectoryIdentity(at: appURL).identity
        let collector = sandbox.makeFixtureCollector()
        let collection = try collector.collectAppRecord(installation: identity, atAppURL: appURL, observedAt: fixedDate)

        #expect(collection.record.installationKey == AppInstallationKey(installation: identity, bundleID: "com.example.plain"))
        #expect(collection.record.identity.bundleID == "com.example.plain")
        #expect(collection.record.identity.teamID == nil)
        #expect(collection.record.containers.isEmpty)
        #expect(collection.readFailures.isEmpty && collection.unverifiedRoots.isEmpty)
    }

    @Test func memoryReaderChecksSameInstallationBeforeCollectingOtherSignals() throws {
        let readers = UnexpectedOwnershipReads()
        let url = URL(fileURLWithPath: "/VirtualFixture/Ordinary.app")
        let identity = FileIdentity(volumeID: 1, fileID: 10)
        let collector = AppIdentitySignalCollector(
            bundleInfoReader: StubBundleInfoReader(
                entries: [url.path: .success(AppBundleInfoSignal(bundleID: "com.example.ordinary"))],
                identities: [url.path: identity]
            ),
            codeSignatureReader: readers, containerReader: readers, receiptReader: readers
        )

        #expect(throws: SpaceGuardError.toctouMismatch(path: url.path, reason: "内存夹具的安装身份不匹配")) {
            _ = try collector.collectAppRecord(installation: .init(volumeID: 1, fileID: 11), atAppURL: url)
        }
    }

    @Test func updatedOwnershipKeepsSharedDescendantProtectionOutsideCurrentFacts() throws {
        let sharedID = "group.com.example.history"
        let sharedRoot = "\(virtualHome)/Library/Group Containers/\(sharedID)"
        let old = try observation("com.example.first", id: 71, version: "1", at: 0, group: sharedID, root: sharedRoot)
        let current = try observation("com.example.first", id: 71, version: "2", at: 1)
        let peer = try observation("com.example.peer", id: 72, version: "1", at: 1, group: sharedID)
        let target = CandidateTargetInput(path: sharedRoot + "/Library/example.db", isDirectory: false)

        var prior = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: virtualHome))
        prior.addApps([old, peer])
        #expect(prior.build().assess(target: target, at: fixedDate).conflictState == .sharedAppGroup)

        for ordered in [[old, peer, current], [current, peer, old]] {
            var builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: virtualHome))
            builder.addApps(ordered)
            let graph = builder.build()
            #expect(graph.appsByKey[old.installationKey] == current)
            #expect(graph.appGroupIndex[sharedID]?.map(\.installationKey) == [peer.installationKey])
            #expect(graph.edges.allSatisfy { $0.targetPath != sharedRoot })
            let result = graph.assess(target: target, at: fixedDate)
            #expect(result.conflictState == .sharedAppGroup && result.isBlockedFromSelection)
            #expect(result.hasEvidenceGap && !result.defaultSelected)
            #expect(result.edges.isEmpty && result.referencingApps.isEmpty)
        }
    }

    @Test func olderTeamAndReceiptSignalsBlockWithoutReappearingAsCurrentEvidence() throws {
        let targetPath = "\(virtualHome)/Library/Caches/shared-data"
        let prior = try observation("com.example.historical", id: 76, version: "1", at: 0, team: "EXAMPLETEAM", receiptPath: targetPath)
        let current = try observation("com.example.historical", id: 76, version: "2", at: 1)
        let peer = try observation("com.example.peer", id: 77, version: "1", at: 1, team: "EXAMPLETEAM", receiptPath: targetPath)
        var builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: virtualHome))
        builder.addApps([current, peer, prior])
        let graph = builder.build()
        #expect(graph.teamIndex["EXAMPLETEAM"]?.map(\.installationKey) == [peer.installationKey])
        #expect(graph.edgesByTargetPath[targetPath]?.map(\.appInstallationKey) == [peer.installationKey])
        let byPath = graph.assess(target: .init(path: targetPath), at: fixedDate)
        let byTeam = graph.assess(target: .init(path: targetPath + "/other", associatedTeamID: "EXAMPLETEAM"), at: fixedDate)
        for result in [byPath, byTeam] {
            #expect(result.conflictState == .sharedComponent && result.isBlockedFromSelection)
            #expect(result.referencingApps == [peer.installationKey])
            #expect(result.edges.allSatisfy { $0.appInstallationKey == peer.installationKey })
        }
    }

    @Test func tiedConflictingOwnershipHasNoCurrentWinnerAndKeepsRecordedGaps() throws {
        let first = try observation("com.example.equal", id: 73, version: "1", at: 0)
        let second = try observation("com.example.equal", id: 73, version: "2", at: 0)
        let otherInstall = try observation("com.example.equal", id: 74, version: "1", at: 1)
        let failure = SignalReadFailure(path: "/VirtualFixture/unavailable", kind: .sandboxContainer, reason: "覆盖未确认")
        let unknownTarget = CandidateTargetInput(path: "\(virtualHome)/Library/Caches/unconfirmed")

        var baselineResult: TargetOwnershipAssessment?
        for ordered in [[first, second, otherInstall], [otherInstall, second, first]] {
            var builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: virtualHome))
            builder.addCollectionResult(.init(record: ordered[0], readFailures: [failure], unverifiedRoots: [failure.path]))
            builder.addApps(Array(ordered.dropFirst()))
            let graph = builder.build()
            #expect(graph.appsByKey[first.installationKey] == nil)
            #expect(graph.appsByKey[otherInstall.installationKey] == otherInstall)
            #expect(graph.edges.allSatisfy { $0.appInstallationKey != first.installationKey })
            #expect(graph.discoveryCoverage == .incomplete)
            #expect(graph.readFailures.contains(failure) && graph.readFailures.count == 2)
            #expect(graph.unverifiedRoots == [failure.path])

            let result = graph.assess(target: unknownTarget, at: fixedDate)
            #expect(result.ownershipClassification == .uncertainDueToCoverageGap && result.isBlockedFromSelection)
            #expect(!result.defaultSelected)
            if let baselineResult { #expect(baselineResult == result) } else { baselineResult = result }
            let duplicate = graph.assess(target: .init(path: unknownTarget.path, associatedBundleID: "com.example.equal"))
            #expect(duplicate.conflictState == .duplicateBundleCopy && duplicate.isBlockedFromSelection)
            #expect(!duplicate.referencingApps.contains(first.installationKey))
        }
    }

    @Test func identicalObservationsAreIdempotentAndLaterSuccessDoesNotEraseReadFailure() throws {
        let first = try observation("com.example.idempotent", id: 75, version: "1", at: 0)
        let newer = try observation("com.example.idempotent", id: 75, version: "2", at: 1)
        let failure = SignalReadFailure(path: "/VirtualFixture/missing", kind: .packageReceipt, reason: "未确认")
        var builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: .init(homeDirectory: virtualHome))
        builder.addApps([first, first])
        #expect(builder.build().appsByKey[first.installationKey] == first)
        #expect(builder.build().edges.count == 1)
        #expect(!builder.build().hasCoverageGap)
        builder.addCollectionResult(.init(record: first, readFailures: [failure]))
        builder.addApp(newer)
        let graph = builder.build()
        #expect(graph.appsByKey[first.installationKey] == newer)
        #expect(graph.discoveryCoverage == .incomplete && graph.readFailures == [failure])
    }

    private func observation(
        _ bundle: String, id: UInt64, version: String, at seconds: TimeInterval,
        group: String? = nil, root: String? = nil, team: String? = nil, receiptPath: String? = nil
    ) throws -> InstalledAppRecord {
        let containers: [SandboxContainerSignal]
        if let group, let root {
            containers = [.init(metadataIdentifier: group, containerPath: root, isGroupContainer: true)]
        } else {
            containers = []
        }
        return try InstalledAppRecord(
            installation: FileIdentity(volumeID: 1, fileID: id), bundlePath: "/VirtualApps/App-\(id).app",
            bundleInfo: .init(bundleID: bundle, shortVersion: version),
            codeSignature: .init(teamID: team, signatureState: group == nil && team == nil ? .unknown : .signed,
                                 applicationGroups: group.map { [$0] } ?? []),
            containers: containers,
            packageReceipts: receiptPath.map { [.init(packageID: bundle, installPrefixPath: "/", ownedPaths: [$0])] } ?? [],
            observedAt: fixedDate.addingTimeInterval(seconds)
        )
    }

    private func graphForPersistence(_ records: [InstalledAppRecord]) -> OwnershipGraph {
        var builder = OwnershipGraphBuilder(denylist: HardcodedDenylist(homeDirectory: virtualHome))
        builder.addApps(records)
        return builder.build()
    }

    @Test func lateAppObservationsAreOrderIndependentAcrossConnectionsAndReopen() async throws {
        let bundle = "com.example.ordered-identity"
        let old = try observation(bundle, id: 604, version: "1", at: -1, team: "TEAMOLD")
        let newer = try observation(bundle, id: 604, version: "2", at: 1, team: "TEAMNEW")
        let secondCopy = try observation(bundle, id: 605, version: "3", at: 0, team: "TEAMCOPY")
        for pair in [[old, newer], [newer, old]] {
            let sandbox = try TempFixtureSandbox()
            defer { sandbox.cleanup() }
            let first = try FeatureLedger(databaseURL: sandbox.databaseURL)
            let second = try FeatureLedger(databaseURL: sandbox.databaseURL)
            // 无归属边时仍须判定出正确更新顺序。
            let ids = try await graphForPersistence([pair[0], secondCopy]).persist(to: first, fileNodeIDsByPath: [:])
            let otherIDs = try await graphForPersistence([pair[1]]).persist(to: second, fileNodeIDsByPath: [:])
            #expect(ids[old.installationKey] == otherIDs[old.installationKey])
            try await first.close()
            try await second.close()

            let reopened = try FeatureLedger(databaseURL: sandbox.databaseURL)
            _ = try await graphForPersistence([old]).persist(to: reopened, fileNodeIDsByPath: [:])
            let rows = try await reopened.appIdentities(bundleID: bundle)
            #expect(rows.count == 2)
            #expect(rows.first { $0.app.installation == newer.identity.installation }?.app == newer.identity)
            #expect(rows.first { $0.app.installation == secondCopy.identity.installation }?.app == secondCopy.identity)
            try await reopened.close()
        }
    }

    @Test func concurrentOwnershipWritersKeepLatestObservation() async throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }
        let bundle = "com.example.concurrent-identity"
        let old = try observation(bundle, id: 607, version: "1", at: -1, team: "TEAMOLD")
        let newer = try observation(bundle, id: 607, version: "2", at: 1, team: "TEAMNEW")
        let writerA = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let writerB = try FeatureLedger(databaseURL: sandbox.databaseURL)
        async let oldIDs = graphForPersistence([old]).persist(to: writerA, fileNodeIDsByPath: [:])
        async let newIDs = graphForPersistence([newer]).persist(to: writerB, fileNodeIDsByPath: [:])
        let (first, second) = try await (oldIDs, newIDs)
        #expect(first == second)
        #expect(try await writerA.appIdentities(bundleID: bundle).first?.app == newer.identity)
        try await writerA.close()
        try await writerB.close()
    }

    @Test func sameTimeConflictRemainsUnknownAcrossBatchesUntilNewerObservation() async throws {
        let bundle = "com.example.conflicted-identity"
        let first = try observation(bundle, id: 606, version: "1", at: 1, team: "TEAMA")
        let second = try observation(bundle, id: 606, version: "2", at: 1, team: "TEAMB")
        let resolved = try observation(bundle, id: 606, version: "3", at: 2, team: "TEAMC")
        for batches in [[[first], [second]], [[second], [first]], [[first, second]]] {
            let sandbox = try TempFixtureSandbox()
            defer { sandbox.cleanup() }
            let writer = try FeatureLedger(databaseURL: sandbox.databaseURL)
            for batch in batches {
                _ = try await graphForPersistence(batch).persist(to: writer, fileNodeIDsByPath: [:])
            }
            try await writer.close()

            let reopened = try FeatureLedger(databaseURL: sandbox.databaseURL)
            let conflicted = try #require(await reopened.appIdentities(bundleID: bundle).first)
            #expect(conflicted.app.name == bundle)
            #expect(conflicted.app.teamID == nil && conflicted.app.version == nil)
            #expect(conflicted.app.signatureState == .unknown)
            _ = try await graphForPersistence([first]).persist(to: reopened, fileNodeIDsByPath: [:])
            #expect(try await reopened.appIdentities(bundleID: bundle).first?.app == conflicted.app)

            let ids = try await graphForPersistence([resolved]).persist(to: reopened, fileNodeIDsByPath: [:])
            #expect(ids[resolved.installationKey] == conflicted.id)
            #expect(try await reopened.appIdentities(bundleID: bundle).first?.app == resolved.identity)
            try await reopened.close()
        }
    }

    @Test func persistRollsBackWholeOwnershipBatchWhenMappedNodeIsMissing() async throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }
        let bundle = "com.example.atomic"
        let original = try observation(bundle, id: 501, version: "1", at: 0)
        let updated = try observation(bundle, id: 501, version: "2", at: 1)
        let otherCopy = try observation(bundle, id: 502, version: "2", at: 1)
        let mapping = try await sandbox.seedFileNodes([
            (original.bundlePath, "App-501.app", original.identity.installation),
            (otherCopy.bundlePath, "App-502.app", otherCopy.identity.installation)
        ], observedAt: fixedDate)
        let originalNodeID = try #require(mapping[original.bundlePath])
        let otherNodeID = try #require(mapping[otherCopy.bundlePath])

        var originalBuilder = OwnershipGraphBuilder(denylist: HardcodedDenylist(homeDirectory: virtualHome))
        originalBuilder.addApp(original)
        var updatedBuilder = OwnershipGraphBuilder(denylist: HardcodedDenylist(homeDirectory: virtualHome))
        updatedBuilder.addApps([updated, otherCopy])
        let updatedGraph = updatedBuilder.build()

        let writer = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let firstIDs = try await originalBuilder.build().persist(to: writer, fileNodeIDsByPath: mapping)
        let reader = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let firstEdges = try await reader.ownershipEdges(fileNodeID: originalNodeID)
        try #require(firstEdges.count == 1)
        let originalID = try #require(firstIDs[original.installationKey])
        #expect(firstEdges[0].appIdentityID == originalID)

        let staleMapping = mapping.merging([otherCopy.bundlePath: Int64.max]) { _, new in new }
        await #expect(throws: SpaceGuardError.self) {
            try await updatedGraph.persist(to: writer, fileNodeIDsByPath: staleMapping)
        }
        let afterFailure = try await reader.appIdentities(bundleID: bundle)
        #expect(afterFailure.count == 1)
        #expect(afterFailure.first?.id == originalID)
        #expect(afterFailure.first?.app.version == "1")
        #expect(try await reader.ownershipEdges(fileNodeID: originalNodeID) == firstEdges)
        #expect(try await reader.ownershipEdges(fileNodeID: otherNodeID).isEmpty)

        let successIDs = try await updatedGraph.persist(to: writer, fileNodeIDsByPath: mapping)
        #expect(successIDs[original.installationKey] == originalID)
        #expect(successIDs.count == 2)
        let afterSuccess = try await reader.appIdentities(bundleID: bundle)
        #expect(afterSuccess.count == 2 && afterSuccess.allSatisfy { $0.app.version == "2" })
        let otherEdges = try await reader.ownershipEdges(fileNodeID: otherNodeID)
        #expect(otherEdges.count == 1)
        #expect(otherEdges.first?.appIdentityID == successIDs[otherCopy.installationKey])
        #expect(try await updatedGraph.persist(to: writer, fileNodeIDsByPath: mapping) == successIDs)
        try await reader.close()
        try await writer.close()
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

        var identities = Dictionary(uniqueKeysWithValues: states.map { _, bundleID, fileID in
            ("/VirtualApps/\(bundleID).app", FileIdentity(volumeID: 1, fileID: fileID))
        })
        identities[signedAppPath] = FileIdentity(volumeID: 1, fileID: 6004)
        let collector = AppIdentitySignalCollector(
            bundleInfoReader: StubBundleInfoReader(entries: bundleEntries, identities: identities),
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

        let copy1ID = try sandbox.root.inspectDirectoryIdentity(at: copy1URL).identity
        let copy2ID = try sandbox.root.inspectDirectoryIdentity(at: copy2URL).identity
        let toolAID = try sandbox.root.inspectDirectoryIdentity(at: toolAURL).identity
        let toolBID = try sandbox.root.inspectDirectoryIdentity(at: toolBURL).identity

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
        let sharedIdentity = try sandbox.root.inspectDirectoryIdentity(at: sharedComponentURL).identity
        let containerIdentity = try sandbox.root.inspectDirectoryIdentity(at: toolAContainerURL).identity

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
        do {
            let persistedEditors = try await ledger2.appIdentities(bundleID: "com.example.editor")
            #expect(persistedEditors.count == 2)
            let persistedFileIDs = Set(persistedEditors.map(\.app.installation.fileID))
            #expect(persistedFileIDs == Set([copy1ID.fileID, copy2ID.fileID]))

            let sharedNodeID = try #require(pathToNodeID[canonicalSharedPath])
            let sharedEdges = try await ledger2.ownershipEdges(fileNodeID: sharedNodeID)
            let persistedToolA = try await ledger2.appIdentities(bundleID: "com.example.toola")
            let persistedToolB = try await ledger2.appIdentities(bundleID: "com.example.toolb")
            let toolAAppID = try #require(persistedToolA.first?.id)
            let toolBAppID = try #require(persistedToolB.first?.id)
            #expect(sharedEdges.count == 2)
            #expect(sharedEdges.allSatisfy { $0.evidence == .references })
            #expect(Set(sharedEdges.map(\.appIdentityID)) == Set([toolAAppID, toolBAppID]))

            let containerNodeID = try #require(pathToNodeID[canonicalToolAContainerPath])
            let containerEdges = try await ledger2.ownershipEdges(fileNodeID: containerNodeID)
            #expect(containerEdges.count == 1)
            #expect(containerEdges.first?.evidence == .ownedBy)
            #expect(containerEdges.map(\.appIdentityID) == [toolAAppID])

            let copy1AppID = try #require(persistedEditors.first { $0.app.installation.fileID == copy1ID.fileID }?.id)
            let copy1NodeID = try #require(pathToNodeID[copy1Result.record.bundlePath])
            let copy1Edges = try await ledger2.ownershipEdges(fileNodeID: copy1NodeID)
            #expect(copy1Edges.count == 1)
            #expect(copy1Edges.first?.evidence == .ownedBy)
            #expect(copy1Edges.map(\.appIdentityID) == [copy1AppID])
            try await ledger2.close()
        } catch {
            try? await ledger2.close()
            throw error
        }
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

        let writerID = try sandbox.root.inspectDirectoryIdentity(at: writerURL).identity
        let readerID = try sandbox.root.inspectDirectoryIdentity(at: readerURL).identity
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

        let groupIdentity = try sandbox.root.inspectDirectoryIdentity(at: groupContainerURL).identity
        let pathToNodeID = try await sandbox.seedFileNodes(
            [(canonicalGroupPath, groupID, groupIdentity)],
            observedAt: fixedDate
        )
        let ledger = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let groupNodeID = try #require(pathToNodeID[canonicalGroupPath])
        let persistedAppIDs: [AppInstallationKey: Int64]
        do {
            persistedAppIDs = try await graph.persist(to: ledger, fileNodeIDsByPath: pathToNodeID)
            try await ledger.close()
        } catch {
            try? await ledger.close()
            throw error
        }

        let reopenedLedger = try FeatureLedger(databaseURL: sandbox.databaseURL)
        do {
            let persistedWriters = try await reopenedLedger.appIdentities(bundleID: "com.example.suitewriter")
            let persistedReaders = try await reopenedLedger.appIdentities(bundleID: "com.example.suitereader")
            #expect(persistedWriters.count == 1)
            #expect(persistedReaders.count == 1)
            let writerAppID = try #require(persistedWriters.first?.id)
            let readerAppID = try #require(persistedReaders.first?.id)
            #expect(persistedWriters.first?.app.teamID == "TEAMSUITE1")
            #expect(persistedReaders.first?.app.teamID == "TEAMSUITE1")
            #expect(writerAppID == persistedAppIDs[AppInstallationKey(installation: writerID, bundleID: "com.example.suitewriter")])
            #expect(readerAppID == persistedAppIDs[AppInstallationKey(installation: readerID, bundleID: "com.example.suitereader")])

            let edges = try await reopenedLedger.ownershipEdges(fileNodeID: groupNodeID)
            #expect(edges.count == 2)
            #expect(edges.allSatisfy { $0.evidence == .sharedBy })
            #expect(Set(edges.map(\.appIdentityID)) == Set([writerAppID, readerAppID]))
            try await reopenedLedger.close()
        } catch {
            try? await reopenedLedger.close()
            throw error
        }
    }

    @Test("生产作用域只读信号读取器到反向共享阻断图及跨连接 SQLite 账本正常端到端闭环（#69）")
    func tempDirectoryProductionScopedReadersFullEndToEndBlockingAndLedgerReopen() async throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }

        // 1. 纯正常隔离临时夹具：模拟 App 副本、独立 App、沙盒容器、共享组件目录与合法收据
        let copy1URL = try sandbox.createMockApp(
            relativePath: "Apps/Copy1/NotesPro.app",
            bundleID: "com.example.notespro",
            displayName: "NotesPro",
            shortVersion: "1.0.0"
        )
        let copy2URL = try sandbox.createMockApp(
            relativePath: "Apps/Copy2/NotesPro.app",
            bundleID: "com.example.notespro",
            displayName: "NotesPro",
            shortVersion: "1.0.2"
        )
        let alphaURL = try sandbox.createMockApp(
            relativePath: "Apps/Alpha.app",
            bundleID: "com.example.alpha",
            displayName: "Alpha",
            shortVersion: "2.1.0"
        )
        let betaURL = try sandbox.createMockApp(
            relativePath: "Apps/Beta.app",
            bundleID: "com.example.beta",
            displayName: "Beta",
            shortVersion: "3.0.0"
        )
        let alphaContainerURL = try sandbox.createContainer(
            relativePath: "Library/Containers/com.example.alpha",
            metadataIdentifier: "com.example.alpha",
            isGroup: false
        )
        let sharedComponentURL = try sandbox.createDirectory(
            relativePath: "Library/Application Support/SharedCore/Engine.framework"
        )

        let receiptsDir = try sandbox.createDirectory(relativePath: "Receipts")
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.alpha",
                "InstallPrefixPath": sandbox.root.canonicalPath,
                "OwnedPaths": ["Library/Application Support/SharedCore/Engine.framework"]
            ],
            to: receiptsDir.appendingPathComponent("com.example.alpha.plist")
        )
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.beta",
                "InstallPrefixPath": sandbox.root.canonicalPath,
                "OwnedPaths": ["Library/Application Support/SharedCore/Engine.framework"]
            ],
            to: receiptsDir.appendingPathComponent("com.example.beta.plist")
        )

        // 2. 显式组合全部 4 个生产只读作用域信号读取器
        let collector = AppIdentitySignalCollector(
            bundleInfoReader: PosixScopedBundleInfoReader(scope: sandbox.root),
            codeSignatureReader: ConservativeUnknownCodeSignatureReader(),
            containerReader: PosixScopedSandboxContainerReader(scope: sandbox.root),
            receiptReader: PosixScopedPackageReceiptReader(scope: sandbox.root)
        )
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 2)
        #expect(receiptBatch.readFailures.isEmpty)

        let copy1ID = try sandbox.root.inspectDirectoryIdentity(at: copy1URL).identity
        let copy2ID = try sandbox.root.inspectDirectoryIdentity(at: copy2URL).identity
        let alphaID = try sandbox.root.inspectDirectoryIdentity(at: alphaURL).identity
        let betaID = try sandbox.root.inspectDirectoryIdentity(at: betaURL).identity

        let copy1Result = try collector.collectAppRecord(
            installation: copy1ID, atAppURL: copy1URL, receipts: receiptBatch.receipts, observedAt: fixedDate
        )
        let copy2Result = try collector.collectAppRecord(
            installation: copy2ID, atAppURL: copy2URL, receipts: receiptBatch.receipts, observedAt: fixedDate
        )
        let alphaResult = try collector.collectAppRecord(
            installation: alphaID, atAppURL: alphaURL, candidateContainerURLs: [alphaContainerURL],
            receipts: receiptBatch.receipts, observedAt: fixedDate
        )
        let betaResult = try collector.collectAppRecord(
            installation: betaID, atAppURL: betaURL, receipts: receiptBatch.receipts, observedAt: fixedDate
        )

        #expect(copy1Result.record.identity.signatureState == .unknown)
        #expect(copy1Result.record.identity.teamID == nil)
        #expect(alphaResult.record.containers.count == 1)

        // 3. 构建反向共享冲突阻断图（正常完整覆盖）
        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addReceiptBatchFailures(receiptBatch)
        for result in [copy1Result, copy2Result, alphaResult, betaResult] {
            builder.addCollectionResult(result)
        }
        let graph = builder.build()
        #expect(graph.discoveryCoverage == .complete)
        #expect(!graph.hasCoverageGap)

        let duplicateAssessment = graph.assess(
            target: CandidateTargetInput(
                path: "\(virtualHome)/Library/Caches/com.example.notespro",
                isDirectory: true, kind: .caches, associatedBundleID: "com.example.notespro", baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(duplicateAssessment.conflictState == .duplicateBundleCopy)
        #expect(duplicateAssessment.isBlockedFromSelection)
        #expect(!duplicateAssessment.defaultSelected)
        #expect(duplicateAssessment.effectiveRisk == .r4)

        let canonicalSharedPath = try sandbox.root.resolveRelativeComponents(for: sharedComponentURL).canonicalTargetPath
        let sharedAssessment = graph.assess(
            target: CandidateTargetInput(
                path: canonicalSharedPath, isDirectory: true, kind: .applicationSupport, baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(sharedAssessment.conflictState == .sharedComponent)
        #expect(sharedAssessment.ownershipClassification == .shared)
        #expect(sharedAssessment.isBlockedFromSelection)
        #expect(!sharedAssessment.defaultSelected)
        #expect(sharedAssessment.effectiveRisk == .r4)
        #expect(sharedAssessment.referencingApps.count == 2)

        // 单应用沙盒容器绝不授予默认选中
        let canonicalAlphaContainerPath = try sandbox.root.resolveRelativeComponents(for: alphaContainerURL).canonicalTargetPath
        let containerAssessment = graph.assess(
            target: CandidateTargetInput(
                path: canonicalAlphaContainerPath, isDirectory: true, kind: .sandboxContainer, baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(!containerAssessment.defaultSelected)

        // 4. 临时 SQLite 幂等双写落库并显式关闭后跨连接重开复核精确 appIdentityID 归属
        let sharedIdentity = try sandbox.root.inspectDirectoryIdentity(at: sharedComponentURL).identity
        let containerIdentity = try sandbox.root.inspectDirectoryIdentity(at: alphaContainerURL).identity
        let pathToNodeID = try await sandbox.seedFileNodes([
            (copy1Result.record.bundlePath, "NotesPro.app", copy1ID),
            (copy2Result.record.bundlePath, "NotesPro.app", copy2ID),
            (alphaResult.record.bundlePath, "Alpha.app", alphaID),
            (betaResult.record.bundlePath, "Beta.app", betaID),
            (canonicalAlphaContainerPath, "com.example.alpha", containerIdentity),
            (canonicalSharedPath, "Engine.framework", sharedIdentity)
        ], observedAt: fixedDate)

        let ledger1 = try FeatureLedger(databaseURL: sandbox.databaseURL)
        let firstIDs: [AppInstallationKey: Int64]
        do {
            firstIDs = try await graph.persist(to: ledger1, fileNodeIDsByPath: pathToNodeID)
            let secondIDs = try await graph.persist(to: ledger1, fileNodeIDsByPath: pathToNodeID)
            #expect(firstIDs == secondIDs)
            try await ledger1.close()
        } catch {
            try? await ledger1.close()
            throw error
        }

        let ledger2 = try FeatureLedger(databaseURL: sandbox.databaseURL)
        do {
            let persistedCopies = try await ledger2.appIdentities(bundleID: "com.example.notespro")
            #expect(persistedCopies.count == 2)
            #expect(Set(persistedCopies.map(\.app.installation.fileID)) == Set([copy1ID.fileID, copy2ID.fileID]))

            let alphaAppID = try #require(firstIDs[AppInstallationKey(installation: alphaID, bundleID: "com.example.alpha")])
            let betaAppID = try #require(firstIDs[AppInstallationKey(installation: betaID, bundleID: "com.example.beta")])
            #expect(try await ledger2.appIdentities(bundleID: "com.example.alpha").first?.id == alphaAppID)
            #expect(try await ledger2.appIdentities(bundleID: "com.example.beta").first?.id == betaAppID)

            let sharedNodeID = try #require(pathToNodeID[canonicalSharedPath])
            let sharedEdges = try await ledger2.ownershipEdges(fileNodeID: sharedNodeID)
            #expect(sharedEdges.count == 2)
            #expect(sharedEdges.allSatisfy { $0.evidence == .references })
            #expect(Set(sharedEdges.map(\.appIdentityID)) == Set([alphaAppID, betaAppID]))

            let containerNodeID = try #require(pathToNodeID[canonicalAlphaContainerPath])
            let containerEdges = try await ledger2.ownershipEdges(fileNodeID: containerNodeID)
            #expect(containerEdges.count == 1)
            #expect(containerEdges.first?.evidence == .ownedBy)
            #expect(containerEdges.map(\.appIdentityID) == [alphaAppID])
            try await ledger2.close()
        } catch {
            try? await ledger2.close()
            throw error
        }
    }

    @Test("收据路径清单缺失或不合法时标覆盖不足，明确空清单维持原语义（#291）")
    func packageReceiptCoverageDistinguishesUnavailableAndExplicitEmptyPathLists() throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }
        let directory = try sandbox.createDirectory(relativePath: "Receipts")
        let fixtures: [(String, [String: Any])] = [
            ("missing", [:]),
            ("malformed", ["OwnedPaths": "Library/Caches/not-a-list"]),
            ("empty", ["OwnedPaths": [String]()]),
            ("legacy", ["Paths": ["Library/Caches/legacy"]]),
            ("fallback", ["OwnedPaths": 1, "Paths": ["Library/Caches/fallback"]])
        ]
        for (name, fields) in fixtures {
            var plist = fields
            plist["PackageIdentifier"] = "com.example.\(name)"
            plist["InstallPrefixPath"] = sandbox.root.canonicalPath
            try sandbox.writePlist(plist, to: directory.appendingPathComponent("\(name).plist"))
        }

        let batch = try sandbox.makeFixtureCollector().loadReceipts(fromDirectoryURL: directory)
        #expect(Set(batch.receipts.map(\.packageID)) == Set(fixtures.map { "com.example.\($0.0)" }))
        #expect(Set(batch.readFailures.map { URL(fileURLWithPath: $0.path).lastPathComponent }) == [
            "missing.plist", "malformed.plist", "fallback.plist"
        ])
        #expect(batch.receipts.first { $0.packageID == "com.example.empty" }?.ownedPaths == [])
        let reader = PosixScopedPackageReceiptReader(scope: sandbox.root)
        let singleEmpty = try reader.readReceipt(atURL: directory.appendingPathComponent("empty.plist"))
        #expect(singleEmpty.ownedPaths.isEmpty)
        #expect(throws: SpaceGuardError.self) {
            _ = try reader.readReceipt(atURL: directory.appendingPathComponent("missing.plist"))
        }
        for name in ["legacy", "fallback"] {
            let signal = try #require(batch.receipts.first { $0.packageID == "com.example.\(name)" })
            #expect(signal.ownedPaths == ["\(sandbox.root.canonicalPath)/Library/Caches/\(name)"])
        }

        var builder = OwnershipGraphBuilder(discoveryCoverage: .complete, denylist: HardcodedDenylist(homeDirectory: virtualHome))
        builder.addReceiptBatchFailures(batch)
        let graph = builder.build()
        #expect(graph.discoveryCoverage == .incomplete)
        #expect(graph.hasCoverageGap)
    }

    @Test("异常收据导致的覆盖缺失降级绝不削弱共享组件与副本的 R4 强制阻断（#69）")
    func tempDirectoryProductionScopedReadersDegradeCoverageWithoutWeakeningBlocking() throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }

        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardE2EOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outsidePlistURL = outsideDir.appendingPathComponent("outside-receipt.plist")
        try sandbox.writePlist(
            [
                "PackageIdentifier": "com.example.outside",
                "InstallPrefixPath": outsideDir.path,
                "OwnedPaths": ["Library/Caches/com.example.outside"]
            ],
            to: outsidePlistURL
        )

        let copy1URL = try sandbox.createMockApp(relativePath: "Apps/Copy1/NotesPro.app", bundleID: "com.example.notespro", displayName: "NotesPro")
        let copy2URL = try sandbox.createMockApp(relativePath: "Apps/Copy2/NotesPro.app", bundleID: "com.example.notespro", displayName: "NotesPro")
        let alphaURL = try sandbox.createMockApp(relativePath: "Apps/Alpha.app", bundleID: "com.example.alpha", displayName: "Alpha")
        let betaURL = try sandbox.createMockApp(relativePath: "Apps/Beta.app", bundleID: "com.example.beta", displayName: "Beta")
        let sharedComponentURL = try sandbox.createDirectory(relativePath: "Library/Application Support/SharedCore/Engine.framework")

        let receiptsDir = try sandbox.createDirectory(relativePath: "Receipts")
        for pkg in ["com.example.alpha", "com.example.beta"] {
            try sandbox.writePlist(
                [
                    "PackageIdentifier": pkg,
                    "InstallPrefixPath": sandbox.root.canonicalPath,
                    "OwnedPaths": ["Library/Application Support/SharedCore/Engine.framework"]
                ],
                to: receiptsDir.appendingPathComponent("\(pkg).plist")
            )
        }
        try Data("invalid-plist-body".utf8).write(to: receiptsDir.appendingPathComponent("corrupt.plist"))
        try FileManager.default.createSymbolicLink(
            at: receiptsDir.appendingPathComponent("escape.plist"),
            withDestinationURL: outsidePlistURL
        )

        let collector = sandbox.makeFixtureCollector()
        let receiptBatch = try collector.loadReceipts(fromDirectoryURL: receiptsDir)
        #expect(receiptBatch.receipts.count == 2)
        #expect(receiptBatch.readFailures.count == 2)

        var builder = OwnershipGraphBuilder(
            discoveryCoverage: .complete,
            denylist: HardcodedDenylist(homeDirectory: virtualHome)
        )
        builder.addReceiptBatchFailures(receiptBatch)
        for appURL in [copy1URL, copy2URL, alphaURL, betaURL] {
            let appID = try sandbox.root.inspectDirectoryIdentity(at: appURL).identity
            builder.addCollectionResult(
                try collector.collectAppRecord(
                    installation: appID, atAppURL: appURL, receipts: receiptBatch.receipts, observedAt: fixedDate
                )
            )
        }
        let graph = builder.build()

        #expect(graph.discoveryCoverage == .incomplete)
        #expect(graph.hasCoverageGap)
        let unknownAssessment = graph.assess(
            target: CandidateTargetInput(
                path: "\(sandbox.root.canonicalPath)/Library/Caches/com.example.unknown",
                isDirectory: true, kind: .caches, baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(unknownAssessment.ownershipClassification == .uncertainDueToCoverageGap)
        #expect(!unknownAssessment.defaultSelected)

        let duplicateAssessment = graph.assess(
            target: CandidateTargetInput(
                path: "\(virtualHome)/Library/Caches/com.example.notespro",
                isDirectory: true, kind: .caches, associatedBundleID: "com.example.notespro", baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(duplicateAssessment.conflictState == .duplicateBundleCopy)
        #expect(duplicateAssessment.effectiveRisk == .r4)
        #expect(duplicateAssessment.isBlockedFromSelection)

        let canonicalSharedPath = try sandbox.root.resolveRelativeComponents(for: sharedComponentURL).canonicalTargetPath
        let sharedAssessment = graph.assess(
            target: CandidateTargetInput(
                path: canonicalSharedPath, isDirectory: true, kind: .applicationSupport, baseRisk: .r1
            ),
            at: fixedDate
        )
        #expect(sharedAssessment.conflictState == .sharedComponent)
        #expect(sharedAssessment.effectiveRisk == .r4)
        #expect(sharedAssessment.isBlockedFromSelection)
        #expect(sharedAssessment.referencingApps.count == 2)
    }

    @Test func tempDirectoryCorruptAndEscapingFixturesDegradeCoverageToIncomplete() throws {
        #expect(throws: SpaceGuardError.self) {
            _ = try PosixScopedSignalRoot(rootURL: URL(fileURLWithPath: "/"))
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

        let validID = try sandbox.root.inspectDirectoryIdentity(at: validAppURL).identity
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

    @Test func posixScopedSignalReadersRejectRootSwapOversizedPlistSymlinkAndDirectoryCap() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardScopedReaders-\(UUID().uuidString)", isDirectory: true)
        let scopedRootURL = base.appendingPathComponent("ScopeRoot", isDirectory: true)
        let outsideDirURL = base.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: scopedRootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDirURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // 1. ConservativeUnknownCodeSignatureReader 始终保守返回 .unknown 且可信字段为空
        let conservativeSig = ConservativeUnknownCodeSignatureReader().readCodeSignature(atAppURL: scopedRootURL)
        #expect(conservativeSig.signatureState == .unknown)
        #expect(conservativeSig.trustedTeamID == nil)
        #expect(conservativeSig.trustedApplicationGroups.isEmpty)

        // 2. 超过 maxPlistBytes (1024) 的 Info.plist 必须被 FD 有界读取熔断拒绝
        let boundedScope = try PosixScopedSignalRoot(rootURL: scopedRootURL, maxPlistBytes: 1024, maxDirectoryEntries: 2)
        let oversizedAppURL = scopedRootURL.appendingPathComponent("Apps/Huge.app", isDirectory: true)
        let oversizedContentsURL = oversizedAppURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: oversizedContentsURL, withIntermediateDirectories: true)
        let oversizedPlistData = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.example.huge",
                "CFBundleDisplayName": String(repeating: "A", count: 2048)
            ],
            format: .xml,
            options: 0
        )
        try oversizedPlistData.write(to: oversizedContentsURL.appendingPathComponent("Info.plist"))
        let bundleReader = PosixScopedBundleInfoReader(scope: boundedScope)
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: oversizedAppURL)
        }

        // 3. 中间目录符号链接逃逸与 .. 越界必须被 O_NOFOLLOW 拒绝
        let outsideAppURL = outsideDirURL.appendingPathComponent("Secret.app", isDirectory: true)
        let outsideContents = outsideAppURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideContents, withIntermediateDirectories: true)
        let validInfoData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.secret"],
            format: .xml,
            options: 0
        )
        try validInfoData.write(to: outsideContents.appendingPathComponent("Info.plist"))
        let symlinkParent = scopedRootURL.appendingPathComponent("EscapeApps")
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: outsideDirURL)
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: symlinkParent.appendingPathComponent("Secret.app"))
        }
        #expect(throws: SpaceGuardError.self) {
            _ = try bundleReader.readBundleInfo(atAppURL: scopedRootURL.appendingPathComponent("../Outside/Secret.app"))
        }

        // 4. 收据目录条目超过 maxDirectoryEntries (2) 时必须截断并显式记入 readFailures
        let receiptsDir = scopedRootURL.appendingPathComponent("Receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: receiptsDir, withIntermediateDirectories: true)
        for index in 1...3 {
            let receiptData = try PropertyListSerialization.data(
                fromPropertyList: [
                    "PackageIdentifier": "com.example.pkg.\(index)",
                    "InstallPrefixPath": scopedRootURL.path,
                    "OwnedPaths": ["Library/Caches/pkg\(index)"]
                ],
                format: .xml,
                options: 0
            )
            try receiptData.write(to: receiptsDir.appendingPathComponent("pkg-\(index).plist"))
        }
        let receiptReader = PosixScopedPackageReceiptReader(scope: boundedScope)
        let batch = try receiptReader.readReceipts(fromDirectoryURL: receiptsDir)
        #expect(batch.receipts.count == 2)
        #expect(batch.readFailures.count == 1)

        // 5. 锚定根目录被重命名替换为同路径新目录（新 inode）时，读取器必须以 toctouMismatch 拦截
        let validAppURL = scopedRootURL.appendingPathComponent("Apps/Small.app", isDirectory: true)
        let validContents = validAppURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: validContents, withIntermediateDirectories: true)
        try validInfoData.write(to: validContents.appendingPathComponent("Info.plist"))
        let beforeSwap = try bundleReader.readBundleInfo(atAppURL: validAppURL)
        #expect(beforeSwap.bundleID == "com.example.secret")

        let swappedAsideURL = base.appendingPathComponent("ScopeRootOld", isDirectory: true)
        try FileManager.default.moveItem(at: scopedRootURL, to: swappedAsideURL)
        try FileManager.default.createDirectory(at: validContents, withIntermediateDirectories: true)
        try validInfoData.write(to: validContents.appendingPathComponent("Info.plist"))

        do {
            _ = try bundleReader.readBundleInfo(atAppURL: validAppURL)
            Issue.record("根目录被替换后必须抛 toctouMismatch")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                Issue.record("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }

        // 6. 上游身份 expectedIdentity 不一致时拒绝读取；readdir 枚举失败必须作为覆盖缺口暴露
        let freshScope = try PosixScopedSignalRoot(rootURL: scopedRootURL)
        let freshBundleReader = PosixScopedBundleInfoReader(scope: freshScope)
        let wrongIdentity = FileIdentity(volumeID: 999_999, fileID: 888_888)
        do {
            _ = try freshBundleReader.readBundleInfo(atAppURL: validAppURL, expectedIdentity: wrongIdentity)
            Issue.record("Bundle 上游身份不匹配必须抛 toctouMismatch")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                Issue.record("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }

        let freshReceiptReader = PosixScopedPackageReceiptReader(scope: freshScope)
        let listing = try freshScope.openAndListDirectory(at: scopedRootURL)
        defer { _ = Darwin.close(listing.dirFD) }
        let errorBatch = freshReceiptReader.processReceiptListing(
            dirFD: listing.dirFD,
            names: [],
            canonicalPath: listing.canonicalPath,
            wasTruncated: false,
            enumerationError: EIO
        )
        #expect(errorBatch.receipts.isEmpty)
        #expect(errorBatch.readFailures.count == 1)
    }

    @Test("PosixScopedBundleInfoReader 校验上游安装身份并拒绝失配与零身份")
    func posixScopedBundleInfoReaderVerifiesExpectedIdentityAndRejectsMismatch() throws {
        let sandbox = try TempFixtureSandbox()
        defer { sandbox.cleanup() }

        let appURL = try sandbox.createMockApp(
            relativePath: "Apps/Verified.app",
            bundleID: "com.example.verified",
            displayName: "VerifiedApp"
        )
        let realIdentity = try sandbox.root.inspectDirectoryIdentity(at: appURL).identity
        let reader = PosixScopedBundleInfoReader(scope: sandbox.root)

        let matched = try reader.readBundleInfo(atAppURL: appURL, expectedIdentity: realIdentity)
        #expect(matched.bundleID == "com.example.verified")

        let wrongIdentity = FileIdentity(volumeID: realIdentity.volumeID, fileID: realIdentity.fileID &+ 1)
        do {
            _ = try reader.readBundleInfo(atAppURL: appURL, expectedIdentity: wrongIdentity)
            Issue.record("传入失配 expectedIdentity 时必须抛 toctouMismatch")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                Issue.record("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }

        let zeroIdentity = FileIdentity(volumeID: 0, fileID: 0)
        do {
            _ = try reader.readBundleInfo(atAppURL: appURL, expectedIdentity: zeroIdentity)
            Issue.record("传入零值 expectedIdentity 时必须抛 toctouMismatch")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                Issue.record("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }
    }
}

// MARK: - 隔离临时目录测试沙盒辅助（直接复用生产级 PosixScopedSignalRoot 与信号读取器）

private struct TempFixtureSandbox {
    let baseURL: URL
    let root: PosixScopedSignalRoot
    let databaseURL: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardTempGraph-\(UUID().uuidString)", isDirectory: true)
        let rootDir = base.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        self.baseURL = base
        self.root = try PosixScopedSignalRoot(rootURL: rootDir)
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
            bundleInfoReader: PosixScopedBundleInfoReader(scope: root),
            codeSignatureReader: codeSignatureReader ?? ConservativeUnknownCodeSignatureReader(),
            containerReader: PosixScopedSandboxContainerReader(scope: root),
            receiptReader: PosixScopedPackageReceiptReader(scope: root)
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
