import Foundation
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardUninstaller
import Testing

struct LeftoverTests {
    private let home = "/VirtualUsers/tester"
    private let bundle = "com.example.editor"
    private let date = Date(timeIntervalSince1970: 1_765_000_000)
    private var targetPath: String { home + "/Library/Caches/" + bundle }

    @Test func verifiedBindingOnlySuggestsPreviewAndWeakClueNeverSelects() throws {
        let (history, candidate) = try verifiedInput()
        let classifier = LeftoverClassifier(graph: graph())
        let verified = classifier.classify(candidate, against: history)
        #expect(verified == LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner))
        #expect(verified.suggestsPreview)
        #expect(!verified.defaultSelected)

        var weak = candidate
        weak.ownership = .nameOrPath
        let possible = classifier.classify(weak, against: history)
        #expect(possible == LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly))
        #expect(!possible.suggestsPreview)
        #expect(!possible.defaultSelected)

        weak.ownership = .none
        #expect(classifier.classify(weak, against: history).confidence == .l3)
    }

    @Test func installedCopyAndKnownReferencesOverrideVerifiedHistoryAndGaps() throws {
        let (history, candidate) = try verifiedInput()
        var installed = builder(coverage: .partialVolumes)
        installed.addApp(try app(fileID: 44))
        #expect(LeftoverClassifier(graph: installed.build()).classify(candidate, against: history)
            == LeftoverDecision(confidence: .l4, reason: .installedApp))

        let classifier = LeftoverClassifier(graph: builder(coverage: .partialVolumes).build())
        var running = candidate
        running.references.runningProcess = .present
        #expect(classifier.classify(running, against: history).reason == .activeReference)

        var startup = candidate
        startup.references.startupItem = .present
        #expect(classifier.classify(startup, against: history).confidence == .l4)

        var referenced = candidate
        referenced.references.otherProductReference = .present
        #expect(classifier.classify(referenced, against: history).confidence == .l4)
    }

    @Test func graphSharedGroupAndCurrentDescendantOwnershipLockCandidate() throws {
        let (history, candidate) = try verifiedInput()
        var installed = builder()
        let alpha = try app(fileID: 44, bundleID: "com.example.alpha", groups: ["group.example.editors"])
        let beta = try app(fileID: 45, bundleID: "com.example.beta", groups: ["group.example.editors"])
        installed.addApps([alpha, beta])

        let group = LeftoverCandidate(
            target: CandidateTargetInput(
                path: home + "/Library/Group Containers/group.example.editors",
                kind: .groupContainer,
                associatedAppGroupID: "group.example.editors"
            ),
            current: candidate.current,
            observedAt: candidate.observedAt,
            ownership: candidate.ownership,
            references: candidate.references
        )
        let decision = LeftoverClassifier(graph: installed.build()).classify(group, against: history)
        #expect(decision == LeftoverDecision(confidence: .l4, reason: .sharingConflict))

        installed.addEdge(OwnershipGraphEdge(
            targetPath: targetPath + "/current-addon",
            appInstallationKey: alpha.installationKey,
            evidence: .ownedBy,
            confidence: 1,
            reason: "合成已安装组件",
            firstSeenAt: date,
            lastVerifiedAt: date
        ))
        #expect(LeftoverClassifier(graph: installed.build()).classify(candidate, against: history)
            == LeftoverDecision(confidence: .l4, reason: .activeReference))
    }

    @Test func incompleteGraphAndUnknownRuntimeNeverConfirmOrRecommend() throws {
        let (history, candidate) = try verifiedInput()
        let incomplete = LeftoverClassifier(graph: builder(coverage: .partialPermissions).build())
        #expect(incomplete.classify(candidate, against: history)
            == LeftoverDecision(confidence: .l3, reason: .incompleteCoverage))
        var partial = builder()
        partial.addReadFailure(SignalReadFailure(path: "/VirtualApps/Beta.app", kind: .bundleInfo, reason: "未读取"))
        #expect(LeftoverClassifier(graph: partial.build()).classify(candidate, against: history).confidence == .l3)

        var unknown = candidate
        unknown.references.startupItem = .unknown
        let decision = LeftoverClassifier(graph: graph()).classify(unknown, against: history)
        #expect(decision == LeftoverDecision(confidence: .l3, reason: .incompleteCoverage))
        #expect(!decision.suggestsPreview)
    }

    @Test func missingUntrustedOrReplacedObjectDoesNotInheritOwnership() throws {
        let (history, candidate) = try verifiedInput()
        let classifier = LeftoverClassifier(graph: graph())
        #expect(classifier.classify(candidate, against: LeftoverTrashHistory()).confidence == .l3)

        var unsignedHistory = LeftoverTrashHistory()
        unsignedHistory.reportCoverage(.verified, for: eventID.sourceGeneration)
        let unsigned = LeftoverTrashEvent(id: eventID, installation: try app(signature: .unsigned), observedAt: date)
        #expect(unsignedHistory.ingest(unsigned) == .recorded)
        #expect(classifier.classify(candidate, against: unsignedHistory).confidence == .l3)

        let replacementObjects = [
            object(fileID: 903), object(volume: 1_937), object(generation: UUID()),
            object(createdAt: date.addingTimeInterval(-3)),
            object(type: .unknown), object(isDataless: true)
        ]
        for snapshot in replacementObjects {
            var changed = candidate
            changed.current = snapshot
            #expect(classifier.classify(changed, against: history).confidence == .l3)
        }

        let decomposed = home + "/Library/Caches/cafe\u{301}"
        let composed = home + "/Library/Caches/caf\u{E9}"
        let (_, variant) = try verifiedInput(path: decomposed, boundPath: composed)
        #expect(classifier.classify(variant, against: history).confidence == .l3)
    }

    @Test func staleObservationAndUnrelatedEventCannotConfirmTheCandidate() throws {
        let (history, candidate) = try verifiedInput()
        let classifier = LeftoverClassifier(graph: graph())

        var stale = candidate
        stale.observedAt = date.addingTimeInterval(-1)
        #expect(classifier.classify(stale, against: history).confidence == .l3)

        var unrelated = LeftoverTrashHistory()
        unrelated.reportCoverage(.verified, for: eventID.sourceGeneration)
        let other = LeftoverTrashEvent(id: eventID, installation: try app(fileID: 54), observedAt: date)
        #expect(unrelated.ingest(other) == .recorded)
        #expect(classifier.classify(candidate, against: unrelated).confidence == .l3)

        let selfRecord = try app()
        let outOfOrder = LeftoverTrashEvent(id: eventID, installation: selfRecord, observedAt: date.addingTimeInterval(-1))
        var invalid = LeftoverTrashHistory()
        #expect(invalid.ingest(outOfOrder) == .invalid)
        #expect(invalid.event(for: eventID) == nil)
    }

    @Test func regularToolBinaryNameProtectsWhenExplicitExecutableNameIsUnavailable() throws {
        let path = home + "/Library/Caches/SyntheticTools/node"
        let candidate = LeftoverCandidate(
            target: CandidateTargetInput(path: path, isDirectory: false, kind: .caches),
            current: object(type: .regularFile),
            ownership: .nameOrPath
        )
        #expect(LeftoverClassifier(graph: graph()).classify(candidate, against: LeftoverTrashHistory())
            == LeftoverDecision(confidence: .l4, reason: .cliToolchain))
    }

    @Test(arguments: [
        "~/.cargo/registry", "~/.rustup/toolchains", "~/.pyenv/versions", "~/.nvm", "~/.npm",
        "~/Library/Caches/Homebrew/downloads", "~/Library/Application Support/Volta", "/opt/homebrew/Cellar",
        "/Library/Developer/CommandLineTools", "/usr/bin/xcode-select"
    ])
    func knownToolchainRootsAreNeverResidual(path: String) throws {
        let (history, candidate) = try verifiedInput(path: path)
        let decision = LeftoverClassifier(graph: graph()).classify(candidate, against: history)
        #expect(decision.confidence == .l4)
        #expect(!decision.suggestsPreview && !decision.defaultSelected)
    }

    @Test(arguments: ["git", "brew", "xcode-select", "python", "python3.13", "node", "rustup"])
    func knownExecutableNamesAreHardProtectedInScope(name: String) throws {
        let (history, original) = try verifiedInput()
        var candidate = original
        candidate.executableName = name
        #expect(LeftoverClassifier(graph: graph()).classify(candidate, against: history)
            == LeftoverDecision(confidence: .l4, reason: .cliToolchain))
    }

    @Test func historicalToolExecutableDoesNotBecomeAResidualWhenCurrentNameIsMissing() throws {
        let (_, candidate) = try verifiedInput()
        let historicalTool = try app(executableName: "node")
        var history = LeftoverTrashHistory()
        let event = LeftoverTrashEvent(id: eventID, installation: historicalTool, observedAt: date)
        #expect(history.ingest(event) == .recorded)
        #expect(LeftoverClassifier(graph: graph()).classify(candidate, against: history)
            == LeftoverDecision(confidence: .l4, reason: .cliToolchain))
    }

    @Test func appDataScopeIsNotInferredFromExecutableFragmentsOrGeneralFileLocation() throws {
        let (history, original) = try verifiedInput(path: home + "/Library/Caches/python-notebook")
        let classifier = LeftoverClassifier(graph: graph())
        var lookalike = original
        lookalike.executableName = "python-notebook"
        #expect(classifier.classify(lookalike, against: history).confidence == .l1)
        let (_, similarRoot) = try verifiedInput(path: home + "/Library/Caches/HomebrewExtras/helper")
        #expect(classifier.classify(similarRoot, against: history).confidence == .l1)
        let (_, documents) = try verifiedInput(path: home + "/Documents/Tutorial")
        #expect(classifier.classify(documents, against: history)
            == LeftoverDecision(confidence: .l3, reason: .outsideAppDataScope))
        let (_, secret) = try verifiedInput(path: home + "/.ssh")
        #expect(classifier.classify(secret, against: history).confidence == .l4)
    }

    @Test func duplicateEventsAndConflictingRedeliveryDoNotDoubleCountOrProvideProof() throws {
        let trash = LeftoverTrashEvent(id: eventID, installation: try app(), observedAt: date)
        let (_, candidate) = try verifiedInput()
        let classifier = LeftoverClassifier(graph: graph())
        var history = LeftoverTrashHistory(limit: 2)
        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        #expect(history.ingest(trash) == .recorded)
        #expect(history.ingest(trash) == .duplicate)
        #expect(classifier.classify(candidate, against: history).confidence == .l1)

        let differentStream = LeftoverTrashEvent(
            id: .init(sourceGeneration: UUID(), sequence: eventID.sequence),
            installation: trash.installation,
            observedAt: date
        )
        #expect(history.ingest(differentStream) == .recorded)
        #expect(history.ingest(trash) == .duplicate)

        let inconsistent = LeftoverTrashEvent(id: eventID, installation: try app(fileID: 42), observedAt: date)
        #expect(history.ingest(inconsistent) == .conflict)
        #expect(history.event(for: eventID) == nil)
        #expect(history.ingest(trash) == .conflict)
        #expect(history.event(for: differentStream.id) == differentStream)
        #expect(classifier.classify(candidate, against: history).confidence == .l3)
    }

    @Test func eventHistoryCapacityFailsClosedWithoutEvictingKnownEvents() throws {
        var history = LeftoverTrashHistory(limit: 1)
        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        let (_, candidate) = try verifiedInput()
        let trash = LeftoverTrashEvent(id: eventID, installation: try app(), observedAt: date)
        #expect(history.ingest(trash) == .recorded)
        let later = LeftoverTrashEvent(
            id: .init(sourceGeneration: eventID.sourceGeneration, sequence: 2),
            installation: trash.installation,
            observedAt: date
        )
        #expect(history.ingest(later) == .capacityExceeded)
        #expect(history.ingest(trash) == .duplicate)
        #expect(history.event(for: trash.id) == trash)
        #expect(LeftoverClassifier(graph: graph()).classify(candidate, against: history)
            == LeftoverDecision(confidence: .l3, reason: .incompleteCoverage))
    }

    @Test func historicalPreviewRequiresCoverageOfItsOwnGeneration() throws {
        let classifier = LeftoverClassifier(graph: graph())
        let (_, candidate) = try verifiedInput()
        let event = LeftoverTrashEvent(id: eventID, installation: try app(), observedAt: date)
        var history = LeftoverTrashHistory()
        history.reportCoverage(.verified, for: UUID())
        #expect(history.ingest(event) == .recorded)
        let unknown = classifier.classify(candidate, against: history)
        #expect(unknown == LeftoverDecision(confidence: .l3, reason: .incompleteCoverage))
        #expect(!unknown.suggestsPreview && !unknown.defaultSelected)

        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        #expect(classifier.classify(candidate, against: history).suggestsPreview)
        history.reportCoverage(.interrupted, for: eventID.sourceGeneration)
        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        #expect(history.ingest(event) == .duplicate)
        #expect(classifier.classify(candidate, against: history) == unknown)

        let nextID = LeftoverTrashEvent.ID(sourceGeneration: UUID(), sequence: 1)
        let nextEvent = LeftoverTrashEvent(id: nextID, installation: event.installation, observedAt: date)
        let (_, nextCandidate) = try verifiedInput(id: nextID)
        history.reportCoverage(.verified, for: nextID.sourceGeneration)
        #expect(history.ingest(nextEvent) == .recorded)
        #expect(classifier.classify(nextCandidate, against: history).suggestsPreview)
        #expect(classifier.classify(candidate, against: history) == unknown)
    }

    @Test func coverageDowngradeStaysUnknownAndProtectionKeepsPriority() throws {
        var (history, candidate) = try verifiedInput()
        let classifier = LeftoverClassifier(graph: graph())
        history.reportCoverage(.unknown, for: eventID.sourceGeneration)
        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        #expect(classifier.classify(candidate, against: history)
            == LeftoverDecision(confidence: .l3, reason: .incompleteCoverage))
        candidate.references.runningProcess = .present
        let protected = classifier.classify(candidate, against: history)
        #expect(protected == LeftoverDecision(confidence: .l4, reason: .activeReference))
        #expect(!protected.suggestsPreview && !protected.defaultSelected)
    }

    @Test func coverageCapacityDoesNotDiscardEarlierInvalidation() throws {
        var history = LeftoverTrashHistory(limit: 1)
        history.reportCoverage(.interrupted, for: eventID.sourceGeneration)
        history.reportCoverage(.verified, for: UUID())
        #expect(history.hasOverflow)
        history.reportCoverage(.verified, for: eventID.sourceGeneration)
        #expect(!history.hasVerifiedCoverage(for: eventID))
    }

    private var eventID: LeftoverTrashEvent.ID {
        .init(sourceGeneration: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)), sequence: 1)
    }

    private func verifiedInput(
        path: String? = nil,
        boundPath: String? = nil,
        id: LeftoverTrashEvent.ID? = nil
    ) throws -> (LeftoverTrashHistory, LeftoverCandidate) {
        let path = path ?? targetPath
        let application = try app()
        var history = LeftoverTrashHistory()
        let id = id ?? eventID
        history.reportCoverage(.verified, for: id.sourceGeneration)
        _ = history.ingest(LeftoverTrashEvent(id: id, installation: application, observedAt: date))
        let snapshot = object()
        let candidate = LeftoverCandidate(
            target: CandidateTargetInput(path: path, kind: .caches, associatedBundleID: bundle),
            current: snapshot,
            observedAt: date.addingTimeInterval(1),
            ownership: .verified(LeftoverHistoricalBinding(
                trashEventID: id, owner: application.installationKey,
                exactPath: boundPath ?? path, object: snapshot
            )),
            references: .init(runningProcess: .absent, startupItem: .absent, otherProductReference: .absent)
        )
        return (history, candidate)
    }

    private func object(
        fileID: UInt64 = 902,
        volume: UInt64 = 17,
        generation: UUID = UUID(uuid: (2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17)),
        createdAt: Date? = nil,
        type: FileEntryType = .directory,
        isDataless: Bool = false
    ) -> LeftoverObjectSnapshot {
        LeftoverObjectSnapshot(
            identity: FileIdentity(volumeID: volume, fileID: fileID), volumeGeneration: generation,
            createdAt: createdAt ?? date.addingTimeInterval(-2), entryType: type, isDataless: isDataless
        )
    }

    private func builder(coverage: AppDiscoveryCoverage = .complete) -> OwnershipGraphBuilder {
        OwnershipGraphBuilder(discoveryCoverage: coverage, denylist: HardcodedDenylist(homeDirectory: home))
    }

    private func graph() -> OwnershipGraph {
        builder().build()
    }

    private func app(
        fileID: UInt64 = 41,
        bundleID: String? = nil,
        groups: [String] = [],
        signature: AppSignatureState = .signed,
        executableName: String? = nil
    ) throws -> InstalledAppRecord {
        let id = bundleID ?? bundle
        return try InstalledAppRecord(
            installation: FileIdentity(volumeID: 17, fileID: fileID),
            bundlePath: "/VirtualApps/\(id).app",
            bundleInfo: AppBundleInfoSignal(bundleID: id, displayName: "Synthetic Editor", executableName: executableName),
            codeSignature: AppCodeSignatureSignal(
                teamID: "TEAMSYNTH1", signatureState: signature, applicationGroups: groups
            ),
            observedAt: date
        )
    }
}
