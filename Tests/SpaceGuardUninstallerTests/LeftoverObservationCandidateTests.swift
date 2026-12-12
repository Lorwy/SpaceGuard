import Foundation
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardUninstaller
import Testing

struct LeftoverObservationCandidateTests {
    private typealias Extractor = LeftoverObservationCandidateExtractor
    private let home = "/Synthetic/Users/tester"
    private let bundleID = "com.example.editor"
    private let volume = UUID()
    private let generation = UUID()
    private var root: String { home + "/Library/Caches" }

    @Test func exactDirectCacheDirectoryIsOnlyAPathClue() {
        #expect(run([observation(bundleID)]) == .observed([.init(path: root + "/" + bundleID)]))
        #expect(run([observation("com.example.editor.beta"), observation("Com.example.editor")]) == .observed([]))
        #expect(run([]) == .observed([]))
    }

    @Test func excludedAndUnknownObservationsAreNotReportedAsMatches() {
        #expect(run([observation(bundleID, eligibility: .excluded)]) == .observed([]))
        #expect(run([observation(bundleID, eligibility: .unknown)]) == .incomplete)
        #expect(run([observation(bundleID, permission: .unknown)]) == .incomplete)
        #expect(run([observation(bundleID, type: .regularFile)]) == .observed([]))
    }

    @Test func missingAndUnfinishedSnapshotAreNotValidEmptyResults() {
        #expect(extract(nil) == .unavailable)
        #expect(extract(.init(scope: scope(), status: .running, hasCompleteDirectListing: false, observations: []))
            == .unavailable)
        #expect(extract(.init(scope: scope(), status: .cancelled, hasCompleteDirectListing: false, observations: []))
            == .cancelled)
        #expect(run([], complete: false) == .incomplete)
        #expect(run(Array(repeating: observation(bundleID), count: Extractor.maximumObservations + 1)) == .incomplete)
    }

    @Test func changedGenerationOrVolumeCannotReuseOldResults() {
        let entries = [observation(bundleID)]
        #expect(run(entries, scope: scope(generation: UUID())) == .staleOrOutOfScope)
        #expect(run(entries, scope: scope(volume: UUID())) == .staleOrOutOfScope)
        #expect(run([observation(bundleID, device: 2)]) == .staleOrOutOfScope)
    }

    @Test func sharedRootNestedListingAndConflictingObservationAreNotCandidates() {
        #expect(run([], scope: scope(path: home + "/Library/Group Containers")) == .staleOrOutOfScope)
        #expect(run([observation(bundleID, path: root + "/Vendor/" + bundleID)]) == .conflict)
        #expect(run([observation(bundleID), observation(bundleID, fileID: 17)]) == .conflict)
        #expect(run([observation(bundleID), observation("AnotherDirectory")]) == .conflict)
    }

    private func scope(path: String? = nil, volume: UUID? = nil, generation: UUID? = nil) -> Extractor.Scope {
        .init(
            path: path ?? root, rootIdentity: FileIdentity(volumeID: 1, fileID: 10),
            volumeUUID: volume ?? self.volume, generation: generation ?? self.generation
        )
    }

    private func run(
        _ entries: [Extractor.Observation], scope selected: Extractor.Scope? = nil, complete: Bool = true
    ) -> Extractor.Result {
        extract(.init(
            scope: selected ?? scope(), status: .completed,
            hasCompleteDirectListing: complete, observations: entries
        ))
    }

    private func extract(_ snapshot: Extractor.Snapshot?) -> Extractor.Result {
        Extractor.extract(
            confirmedBundleID: bundleID, expectedScope: scope(), snapshot: snapshot,
            denylist: HardcodedDenylist(homeDirectory: home)
        )
    }

    private func observation(
        _ name: String, path: String? = nil, device: UInt64 = 1, fileID: UInt64 = 15,
        type: FileEntryType = .directory, permission: PermissionState = .accessible,
        eligibility: Extractor.Eligibility = .eligibleForObservation
    ) -> Extractor.Observation {
        let now = Date(timeIntervalSince1970: 1)
        let node = FileNode(
            name: name, path: path ?? root + "/" + name, identity: .init(volumeID: device, fileID: fileID),
            fileType: type, size: .init(logicalBytes: 0, allocatedBytes: 0),
            timestamps: .init(createdAt: now, modifiedAt: now, firstSeenAt: now),
            lastSeenAt: now, permissionState: permission
        )
        return .init(node: node, eligibility: eligibility)
    }
}
