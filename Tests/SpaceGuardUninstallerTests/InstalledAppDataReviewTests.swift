import Foundation
import SpaceGuardCore
import Testing
@testable import SpaceGuardUninstaller

/// 仅使用合成的安装、签名和目标观察。所有路径均为字符串，不读写磁盘。
struct InstalledAppDataReviewTests {
    private typealias Review = InstalledAppDataReview
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private let generation = UUID()
    private let volume = UUID()
    private let appID = "org.example.demo"
    private let cache = "/Virtual/Library/Caches/org.example.demo"

    private func app(
        _ id: UInt64 = 1, bundle: String? = nil, signed: Bool = true,
        groups: [String] = [], containers: [SandboxContainerSignal] = []
    ) throws -> InstalledAppRecord {
        try InstalledAppRecord(
            installation: .init(volumeID: 2, fileID: id), bundlePath: "/VirtualApps/App\(id).app",
            bundleInfo: .init(bundleID: bundle ?? appID),
            codeSignature: .init(signatureState: signed ? .signed : .unknown, applicationGroups: groups),
            containers: containers, observedAt: now
        )
    }

    private func graph(
        _ apps: [InstalledAppRecord], _ coverage: AppDiscoveryCoverage = .complete,
        incompleteRoot: Bool = false
    ) -> OwnershipGraph {
        var builder = OwnershipGraphBuilder(
            discoveryCoverage: coverage, denylist: .init(homeDirectory: "/Virtual")
        )
        builder.addApps(apps)
        if incompleteRoot { builder.addUnverifiedRoot("/VirtualOther") }
        return builder.build()
    }

    private var selected: Review.Selection {
        .init(installation: .init(volumeID: 2, fileID: 1, bundleID: appID),
              generation: generation, observedAt: now)
    }

    private func object(_ path: String, id: UInt64 = 100, volumeUUID: UUID? = nil) -> Review.Object {
        .init(path: path, identity: .init(volumeID: 2, fileID: id),
              volumeUUID: volumeUUID ?? volume, isDirectory: true)
    }

    private func input(
        _ item: Review.Object, purpose: Review.Purpose = .rebuildableCache, size: Int64? = 250,
        risk: RiskLevel = .r2, association: Review.Association? = nil
    ) -> Review.Input {
        .init(target: .init(path: item.path, kind: purpose == .rebuildableCache ? .caches : .applicationSupport,
                           associatedBundleID: appID, baseRisk: risk),
              observation: item, association: association ?? .verifiedExclusive(selection: selected, object: item),
              purpose: purpose, allocatedBytes: size)
    }

    @Test func independentPurposeAndOwnershipPreserveKnownZeroAndUnknownSize() throws {
        let settings = object("/Virtual/Library/Preferences/demo", id: 101)
        let other = object("/Virtual/Library/Application Support/demo", id: 102)
        let review = Review(selection: selected, graph: graph([try app()]), inputs: [
            input(object(cache)), input(settings, purpose: .settingsAndHistory, size: 0, risk: .r3),
            input(other, purpose: .otherOrUnknown, size: nil, association: .unknown)
        ])
        #expect(review.selection == selected)
        #expect(review.rows.map(\.path) == [cache, settings.path, other.path])
        #expect(review.rows.map(\.ownership) == [.exclusive, .exclusive, .unverified])
        #expect(review.rows.map(\.purpose) == [.rebuildableCache, .settingsAndHistory, .otherOrUnknown])
        #expect(review.rows.map(\.allocatedBytes) == [250, 0, nil])
        #expect(review.rows.allSatisfy { !$0.reason.isEmpty })
    }

    @Test func caseOnlyConflictVetoesExclusiveEvenOnSamePhysicalObject() throws {
        for id: UInt64 in [1, 2] {
            let snapshot = graph([try app(id, bundle: "ORG.Example.dEMo"), try app()])
            #expect(snapshot.appsByKey.count == 2)
            #expect(snapshot.bundleIndex[appID]?.count == 1)
            let report = Review(selection: selected, graph: snapshot, inputs: [
                input(object(cache)), input(object("/Virtual/Protected", id: 101), risk: .r4)
            ])
            #expect(report.rows.map(\.ownership) == [.unverified, .protected])
            #expect(report.rows.first?.reason.contains("大小写") == true)
            #expect(report.rows.first?.allocatedBytes == 250)
        }
    }

    @Test func unrelatedAndInvalidIdentifiersDoNotManufactureCaseConflicts() throws {
        for other in ["org.example.other", "ORG..example.demo", "org.example.dＥmo", "org.example.demo."] {
            let snapshot = graph([try app(), try app(2, bundle: other)])
            let report = Review(selection: selected, graph: snapshot, inputs: [input(object(cache))])
            #expect(report.rows.first?.ownership == .exclusive)
        }
    }

    @Test func foldOnlyAppliesToWellFormedASCIIOnBothSides() throws {
        let longID = String(repeating: "a", count: 256)
        for (original, other) in [("org.k", "org.K"), ("org..app", "ORG..APP"),
                                  ("org.bad_id", "org.BAD_ID"), (longID, longID.uppercased())] {
            let current = try app(bundle: original)
            let selection = Review.Selection(installation: current.installationKey,
                                             generation: generation, observedAt: now)
            let item = object(cache)
            let entry = Review.Input(
                target: .init(path: cache, kind: .caches, associatedBundleID: original, baseRisk: .r2),
                observation: item, association: .verifiedExclusive(selection: selection, object: item),
                purpose: .rebuildableCache, allocatedBytes: 250
            )
            let snapshot = graph([current, try app(2, bundle: other)])
            let baseline = Review(selection: selection, graph: graph([current]), inputs: [entry])
            let result = Review(selection: selection, graph: snapshot, inputs: [entry])
            #expect(result.rows == baseline.rows)
        }
    }

    @Test func nameHistoryAndBundleAssociationAreNeverProof() throws {
        let current = graph([try app()])
        for association in [Review.Association.nameOnly, .historical, .unknown] {
            let entry = input(object(cache), size: -1, association: association)
            let report = Review(selection: selected, graph: current, inputs: [entry])
            #expect(report.rows.first?.ownership == .unverified)
            #expect(report.rows.first?.allocatedBytes == nil)
        }
    }

    @Test func currentCopyAndCompleteDiscoveryAreRequired() throws {
        let signed = try app()
        let incomplete = [
            graph([]), graph([try app(signed: false)]), graph([signed], .partialVolumes),
            graph([signed], .partialPermissions), graph([signed], incompleteRoot: true),
            graph([try app(2)])
        ]
        for snapshot in incomplete {
            let report = Review(selection: selected, graph: snapshot, inputs: [input(object(cache))])
            #expect(report.rows.first?.ownership == .unverified)
        }
    }

    @Test func sharedGroupAndAdditionalCopyOverrideClaimEvenWithGaps() throws {
        let group = "group.org.example"
        let installed = try app(groups: [group])
        let both = graph([installed, try app(2), try app(3, bundle: "Org.Example.Demo")], .partialVolumes)
        let duplicate = Review(selection: selected, graph: both, inputs: [input(object(cache))])
        #expect(duplicate.rows.first?.ownership == .shared)

        let shared = graph([installed, try app(2, bundle: "org.example.DEMO", groups: [group])])
        let folder = object("/Virtual/Library/Group Containers/shared")
        let entry = Review.Input(
            target: .init(path: folder.path, kind: .groupContainer, associatedAppGroupID: group),
            observation: folder, association: .verifiedExclusive(selection: selected, object: folder),
            purpose: .settingsAndHistory, allocatedBytes: nil
        )
        let report = Review(selection: selected, graph: shared, inputs: [entry])
        #expect(report.rows.first?.ownership == .shared)
        #expect(report.rows.first?.purpose == .settingsAndHistory)
    }

    @Test func protectedItemsStayProtectedEvenWhenEvidenceIsIncomplete() throws {
        let report = Review(selection: selected, graph: graph([], .unknown), inputs: [
            input(object("/System/Library/Example")), input(object(cache, id: 101), risk: .r0),
            input(object("/Virtual/Accounts", id: 102), purpose: .settingsAndHistory, risk: .r4)
        ])
        #expect(report.rows.map(\.ownership) == [.protected, .protected, .protected])
    }

    @Test func changedCopyGenerationTimeVolumeIdentifierOrSpellingInvalidatesProof() throws {
        let current = graph([try app()])
        let observed = object(cache)
        let other = try app(2).installationKey
        let old = [
            Review.Selection(installation: other, generation: generation, observedAt: now),
            .init(installation: selected.installation, generation: UUID(), observedAt: now),
            .init(installation: selected.installation, generation: generation, observedAt: now.addingTimeInterval(-1))
        ]
        var proofs = old.map { Review.Association.verifiedExclusive(selection: $0, object: observed) }
        for obj in [object(cache, volumeUUID: UUID()), object(cache, id: 101), object(cache + ".other")] {
            proofs.append(.verifiedExclusive(selection: selected, object: obj))
        }
        for proof in proofs {
            let report = Review(selection: selected, graph: current, inputs: [input(observed, association: proof)])
            #expect(report.rows.first?.ownership == .unverified)
        }
    }

    @Test func absentIdentityDuplicatePathAndAliasedObjectCannotSupplyEvidenceOrSize() throws {
        let current = graph([try app()])
        let missing = Review.Input(
            target: .init(path: cache), observation: nil, association: .unknown,
            purpose: .otherOrUnknown, allocatedBytes: 100
        )
        let report = Review(selection: selected, graph: current, inputs: [
            missing, input(object("/Virtual/Zero", id: 0)),
            input(object("/Virtual/Repeat", id: 3)), input(object("/Virtual/Repeat", id: 4)),
            input(object("/Virtual/First", id: 5)), input(object("/Virtual/Second", id: 5))
        ])
        #expect(report.rows.count == 6)
        #expect(report.rows.allSatisfy { $0.ownership == .unverified && $0.allocatedBytes == nil })
    }

    @Test func staleGraphAndConflictingNameOrBundleLoseExclusivity() throws {
        let current = graph([try app()])
        let old = Review.Selection(installation: selected.installation, generation: generation,
                                   observedAt: now.addingTimeInterval(-1))
        let item = object(cache)
        let oldInput = input(item, association: .verifiedExclusive(selection: old, object: item))
        let stale = Review(selection: old, graph: current, inputs: [oldInput])
        #expect(stale.rows.first?.ownership == .unverified)
        for hint in [
            CandidateTargetInput(path: cache, weakNameMatchHint: appID),
            CandidateTargetInput(path: cache, associatedBundleID: "org.example.other")
        ] {
            let entry = Review.Input(
                target: hint, observation: item, association: .verifiedExclusive(selection: selected, object: item),
                purpose: .otherOrUnknown, allocatedBytes: nil
            )
            let report = Review(selection: selected, graph: current, inputs: [entry])
            #expect(report.rows.first?.ownership == .unverified)
        }
    }

    private func sharedEntry(_ item: Review.Object) -> Review.Input {
        .init(target: .init(path: item.path, kind: .groupContainer, associatedAppGroupID: "group.example"),
              observation: item, association: .unknown, purpose: .settingsAndHistory, allocatedBytes: 17)
    }

    @Test func batchDescendantVetoPreservesChildEvidenceInEitherOrder() throws {
        let snapshot = graph([try app()])
        let parent = input(object(cache), purpose: .settingsAndHistory, size: 0)
        let child = object(cache + "/nested/records", id: 101)
        let missing = Review.Input(target: .init(path: cache + "/missing"), observation: nil,
                                   association: .unknown, purpose: .otherOrUnknown, allocatedBytes: 0)
        for (entry, state) in [(input(child, risk: .r4), Review.Ownership.protected),
                               (sharedEntry(child), .shared), (input(child, association: .historical), .unverified),
                               (missing, .unverified)] {
            let alone = Review(selection: selected, graph: snapshot, inputs: [entry])
            #expect(alone.rows.first?.ownership == state)
            for batch in [[parent, entry], [entry, parent]] {
                let rows = Review(selection: selected, graph: snapshot, inputs: batch).rows
                #expect(rows.map(\.path) == batch.map(\.target.path))
                #expect(rows.filter { $0.path != cache } == alone.rows)
                let folder = try #require(rows.first { $0.path == cache })
                #expect(folder.ownership == .unverified)
                #expect(folder.reason.contains("同批"))
                #expect(folder.purpose == .settingsAndHistory)
                #expect(folder.allocatedBytes == 0)
            }
        }
    }

    @Test func batchContainmentHonorsComponentsAndPreservesStrongerDenials() throws {
        let snapshot = graph([try app()])
        let parent = object(cache)
        let nested = object(cache + "/nested", id: 101)
        let sibling = input(object(cache + ".bak/log", id: 102), association: .unknown)
        func review(_ batch: [Review.Input]) -> [Review.Row] {
            Review(selection: selected, graph: snapshot, inputs: batch).rows
        }
        let positive = [input(parent), input(nested)]
        #expect(review(positive + [sibling]).map(\.ownership) == [.exclusive, .exclusive, .unverified])
        let bad = input(object(nested.path + "/deep", id: 103), association: .unknown)
        #expect(review(positive + [bad]).map(\.ownership) == [.unverified, .unverified, .unverified])
        for blocked in [input(parent, risk: .r0), sharedEntry(parent), input(parent, association: .nameOnly)] {
            #expect(review([blocked, bad]).first == review([blocked]).first)
        }
        let outside = input(object(cache + "/../other/file", id: 104))
        let inside = input(object(cache + "//nested/./file", id: 105))
        #expect(review([input(parent), outside]).first?.ownership == .exclusive)
        let ambiguous = input(object(cache + "/./", id: 106))
        #expect(review([input(parent), ambiguous]).first?.ownership == .unverified)
        let uncertain = review([input(parent), inside])
        #expect(uncertain.first?.ownership == .unverified)
        #expect(uncertain.last?.ownership != .exclusive)
    }

    @Test func otherApplicationsDescendantPreventsExclusiveParent() throws {
        let child = SandboxContainerSignal(
            metadataIdentifier: "org.example.other", containerPath: cache + "/child", isGroupContainer: false
        )
        let snapshot = graph([try app(), try app(2, bundle: "org.example.other", containers: [child])])
        let report = Review(selection: selected, graph: snapshot, inputs: [input(object(cache))])
        #expect(report.rows.first?.ownership == .unverified)
    }
}
