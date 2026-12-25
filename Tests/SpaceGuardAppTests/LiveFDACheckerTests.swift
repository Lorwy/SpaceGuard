import AppKit
import Darwin
import Foundation
import os
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

@MainActor
final class LiveFDACheckerTests: XCTestCase {
    func testLiveSystemFDAProbeClassifiesGrantedDeniedAndMissingCorrectly() {
        let grantedProbe = LiveSystemFDAProbe(
            probePaths: ["/mock/TCC.db", "/mock/TimeMachine.plist"],
            openFile: { path in
                if path == "/mock/TCC.db" { return (3, 0) }
                return (-1, EPERM)
            }
        )
        XCTAssertEqual(grantedProbe.probeOutcome(), .explicitlyConfirmedGranted)

        let deniedProbe = LiveSystemFDAProbe(
            probePaths: ["/mock/TCC.db", "/mock/TimeMachine.plist"],
            openFile: { path in
                if path == "/mock/TCC.db" { return (-1, ENOENT) }
                return (-1, EPERM)
            }
        )
        XCTAssertEqual(deniedProbe.probeOutcome(), .denied)

        let missingProbe = LiveSystemFDAProbe(
            probePaths: ["/mock/nonexistent"],
            openFile: { _ in (-1, ENOENT) }
        )
        XCTAssertEqual(missingProbe.probeOutcome(), .unknown)
    }

    func testFDACheckerRefreshTransitionsFromDeniedToGranted() {
        let grantedFlag = OSAllocatedUnfairLock(initialState: false)
        let probe = LiveSystemFDAProbe(
            probePaths: ["/mock/TCC.db"],
            openFile: { _ in
                grantedFlag.withLock { $0 } ? (4, 0) : (-1, EPERM)
            }
        )
        let checker = FDAChecker(probe: probe, openURLHandler: { _ in })
        XCTAssertEqual(checker.status, .denied)

        grantedFlag.withLock { $0 = true }
        checker.refresh()
        XCTAssertEqual(checker.status, .granted)
    }

    func testDraggableAppIconAndFloatingGuideMountCleanlyInBothLanguages() {
        let appURL = URL(fileURLWithPath: "/Applications/SpaceGuard.app", isDirectory: true)
        let dragView = DraggableAppIconNSView(appURL: appURL, iconSize: 58)
        XCTAssertEqual(dragView.intrinsicContentSize, NSSize(width: 58, height: 58))

        for preference in [AppLanguagePreference.zhHans, .en] {
            let localization = LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: preference),
                catalog: LocalizedCatalog.load()
            )
            let checker = FDAChecker(
                probe: StaticFDAProbe(outcome: .denied),
                openURLHandler: { _ in }
            )
            let view = FDAFloatingGuideContentView(
                fdaChecker: checker,
                localization: localization,
                appURL: appURL,
                onOpenSettings: {},
                onRevealInFinder: {},
                onRelaunchApp: {},
                onDismiss: {}
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 390)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 200)
        }
    }
}
