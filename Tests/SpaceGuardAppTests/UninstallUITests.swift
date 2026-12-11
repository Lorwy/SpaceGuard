import AppKit
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardUninstaller
import SwiftUI
import XCTest

final class UninstallUITests: XCTestCase {
    func testPreviewGroupsInjectedEvidenceWithoutPromotingUncertainStates() throws {
        let example = try exampleApplication()
        let groups = UninstallPreviewSnapshot.groups(for: example)
        XCTAssertEqual(groups.map(\.kind), [.caches, .groupContainer, .other])
        XCTAssertEqual(groups.map {
            UninstallPreviewSnapshot.state(for: $0.candidates[0].assessment)
        }, [.incomplete, .shared, .protected])
        XCTAssertTrue(groups.allSatisfy { !$0.candidates[0].assessment.defaultSelected })
        XCTAssertTrue(groups.allSatisfy { !$0.candidates[0].assessment.reasons.isEmpty })
        let graph = OwnershipGraphBuilder(discoveryCoverage: .complete).build()
        XCTAssertEqual(UninstallPreviewSnapshot.state(for: graph.assess(target: .init(
            path: "/Synthetic/Library/Caches/weak", weakNameMatchHint: "candidate"
        ))), .unverified)
    }

    func testPreviewSwitchingAndMissingObservationsNeverReuseOldEvidence() throws {
        let example = try exampleApplication()
        let pending = UninstallPreviewSnapshot.Application(
            id: UUID(), name: "Second Example", bundleID: "example.second", candidates: nil
        )
        let first = UninstallPreviewSnapshot.example([example, pending])
        XCTAssertEqual(first.application(id: example.id), example)
        XCTAssertEqual(first.application(id: pending.id), pending)
        XCTAssertTrue(UninstallPreviewSnapshot.groups(for: pending).isEmpty)
        let changed = UninstallPreviewSnapshot.unverified([pending])
        XCTAssertNil(changed.application(id: example.id))
        XCTAssertNil(UninstallPreviewSnapshot.unavailable.application(id: example.id))
        XCTAssertNil(UninstallPreviewSnapshot.example([example, example]).application(id: example.id))
        let sameIdentityWithNewEvidence = UninstallPreviewSnapshot.Application(
            id: example.id, name: example.name, bundleID: example.bundleID, candidates: []
        )
        let updated = UninstallPreviewSnapshot.unverified([sameIdentityWithNewEvidence])
        XCTAssertEqual(updated.application(id: example.id)?.candidates, [])
        XCTAssertNotEqual(updated.application(id: example.id), example)
        XCTAssertTrue(first.message(isEnglish: true).contains("not your installed apps"))
        XCTAssertTrue(changed.message(isEnglish: false).contains("未经核实"))
        XCTAssertTrue(UninstallPreviewSnapshot.unavailable.message(isEnglish: true).contains("No app observations"))
    }

    @MainActor
    func testUninstallPreviewMountsWithoutShowingWideOrNarrowWindow() throws {
        _ = NSApplication.shared
        let example = try exampleApplication()
        for width: CGFloat in [480, 1_000] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 620),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = NSHostingView(rootView: UninstallPreviewView(snapshot: .example([example]))
                .environment(\.locale, Locale(identifier: width < 600 ? "zh-Hans" : "en")))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isKeyWindow || window.isVisible)
        }
    }

    private func exampleApplication() throws -> UninstallPreviewSnapshot.Application {
        let home = "/SyntheticHome"
        var builder = OwnershipGraphBuilder(discoveryCoverage: .partialVolumes,
                                           denylist: HardcodedDenylist(homeDirectory: home))
        let primary = try record(bundleID: "example.editor", fileID: 7)
        builder.addApps([primary, try record(bundleID: "example.viewer", fileID: 8)])
        let graph = builder.build()
        let inputs = [
            CandidateTargetInput(path: home + "/Library/Group Containers/group.example.shared",
                                 kind: .groupContainer, associatedAppGroupID: "group.example.shared"),
            CandidateTargetInput(path: home + "/Library/Caches/example.editor", kind: .caches),
            CandidateTargetInput(path: home + "/.ssh", kind: .other)
        ]
        return .init(id: UUID(), name: "Example Editor", bundleID: primary.identity.bundleID,
                     candidates: inputs.map { .init(kind: $0.kind, assessment: graph.assess(target: $0)) })
    }

    private func record(bundleID: String, fileID: UInt64) throws -> InstalledAppRecord {
        try InstalledAppRecord(
            installation: FileIdentity(volumeID: 51, fileID: fileID),
            bundlePath: "/SyntheticApps/\(bundleID).app",
            bundleInfo: AppBundleInfoSignal(bundleID: bundleID, displayName: bundleID),
            codeSignature: AppCodeSignatureSignal(teamID: "EXAMPLE", signatureState: .signed,
                                                  applicationGroups: ["group.example.shared"]),
            observedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
    }
}
