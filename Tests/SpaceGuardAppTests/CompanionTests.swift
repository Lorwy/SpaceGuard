import Foundation
import Testing
@testable import SpaceGuardApp

@Suite
struct CompanionTests {
    @Test func wireRoundtripsEveryDocumentedSpaceGuardTabWithoutATarget() throws {
        for tab in CompanionSpaceGuardTab.allCases {
            let example = "spaceguard://open?tab=\(tab.rawValue)&source=photoharbor"
            let expected = CompanionRoute.openSpaceGuard(tab: tab, target: nil)
            #expect(try CompanionURLCodec.decode(example) == expected)
            #expect(try CompanionURLCodec.encode(expected) == example)
        }
    }

    @Test func wirePreservesUnicodeSpacesAndOrdinaryFilenamePunctuationAsOpaqueText() throws {
        let target = try reference("/Fixtures/相册 C++ 100%")
        let route = CompanionRoute.openSpaceGuard(tab: .radar, target: target)
        let encoded = try CompanionURLCodec.encode(route)
        #expect(encoded.contains("path=%2FFixtures%2F"))
        #expect(encoded.contains("C%2B%2B%20100%25"))
        #expect(try CompanionURLCodec.decode(encoded) == route)
        #expect(String(describing: target) == "<CompanionTargetReference>")
        #expect(Mirror(reflecting: target).children.isEmpty)
    }

    @Test func wireRoundtripsThePlannedPhotoHarborSimilarActionOnly() throws {
        let route = CompanionRoute.photoHarborSimilarScan(target: try reference("/Fixtures/Album"))
        let example = "photoharbor://scan?path=%2FFixtures%2FAlbum&mode=similar&source=spaceguard"
        #expect(try CompanionURLCodec.decode(example) == route)
        #expect(try CompanionURLCodec.encode(route) == example)
    }

    @Test func ordinaryUnsupportedActionsMissingAndUndefinedFieldsAreRejected() {
        let ordinaryUndefined = [
            ("SpaceGuard request", CompanionWireError.invalidFormat),
            ("spaceguard://settings?tab=overview&source=photoharbor", .unsupportedRoute),
            ("spaceguard://open?tab=overview", .invalidParameters),
            ("spaceguard://open?tab=history&source=photoharbor", .invalidParameters),
            ("spaceguard://open?tab=overview&source=unassigned", .invalidParameters),
            ("spaceguard://open?tab=overview&source=photoharbor&layout=grid", .invalidParameters),
            ("photoharbor://scan?mode=similar&source=spaceguard", .invalidParameters),
            ("photoharbor://scan?path=%2FFixtures%2FAlbum&mode=overview&source=spaceguard", .invalidParameters)
        ]
        for (example, reason) in ordinaryUndefined {
            #expect(throws: reason) { try CompanionURLCodec.decode(example) }
        }
        #expect(throws: CompanionWireError.invalidFormat) {
            try CompanionURLCodec.decode("spaceguard://open?tab=overview&source=photoharbor&path=/Fixtures/Sample Album")
        }
        #expect(throws: CompanionWireError.sizeLimit) {
            try CompanionURLCodec.decode(String(repeating: "a", count: 13_001))
        }
        #expect(throws: CompanionWireError.invalidReference) { try reference("Sample Album") }
    }

    @Test func tabOnlyNavigationRequiresExplicitConsentAndNeverImpliesAnOperation() throws {
        for (tab, suffix) in [(CompanionSpaceGuardTab.clean, UInt8(1)), (.uninstall, 2), (.overview, 3)] {
            let request = CompanionRequest(id: identity(suffix), route: .openSpaceGuard(tab: tab, target: nil))
            let prompt = try currentPrompt(CompanionPolicy.decide(request))
            #expect(prompt.purpose == .navigateToTab(tab))
            #expect(CompanionPolicy.decide(request, consent: .approved(prompt)) == .navigationIntent(tab))
            #expect(CompanionPolicy.decide(request, consent: .declined(prompt)) == .declined)
        }
    }

    @Test func targetedIncomingRequestOnlyProducesAReadOnlyIntentAfterConfirmation() throws {
        let target = try reference("/Fixtures/Project-A")
        let request = CompanionRequest(id: identity(4), route: .openSpaceGuard(tab: .clean, target: target))
        let prompt = try currentPrompt(CompanionPolicy.decide(request, photoHarbor: .installed))
        #expect(prompt.purpose == .proposeReadOnlyPreview(.clean))
        #expect(!String(reflecting: prompt).contains("Project-A"))
        #expect(CompanionPolicy.decide(request, consent: .declined(prompt)) == .declined)
        #expect(CompanionPolicy.decide(request, consent: .approved(prompt)) == .readOnlyPreviewIntent(.clean, target))
    }

    @Test func consentIsBoundToTheRequestActionAndExactOpaqueReference() throws {
        let firstTarget = try reference("/Fixtures/Album-A")
        let otherTarget = try reference("/Fixtures/Album-B")
        let route = CompanionRoute.openSpaceGuard(tab: .radar, target: firstTarget)
        let initial = CompanionRequest(id: identity(5), route: route)
        let prompt = try currentPrompt(CompanionPolicy.decide(initial))
        let laterSameRoute = CompanionRequest(id: identity(6), route: route)
        let changedReference = CompanionRequest(id: initial.id, route: .openSpaceGuard(tab: .radar, target: otherTarget))
        let changedAction = CompanionRequest(id: initial.id, route: .photoHarborSimilarScan(target: firstTarget))
        for different in [laterSameRoute, changedReference, changedAction] {
            let other = try currentPrompt(CompanionPolicy.decide(different, photoHarbor: .installed, consent: .approved(prompt)))
            #expect(other != prompt)
        }
    }

    @Test func similarLookingUnicodeReferencesRemainByteExactForApproval() throws {
        let composed = try reference("/Fixtures/Café")
        let decomposed = try reference("/Fixtures/Cafe\u{0301}")
        #expect(composed != decomposed)
        let route = CompanionRoute.openSpaceGuard(tab: .radar, target: composed)
        let otherRoute = CompanionRoute.openSpaceGuard(tab: .radar, target: decomposed)
        #expect(try CompanionURLCodec.decode(CompanionURLCodec.encode(route)) == route)
        #expect(try CompanionURLCodec.decode(CompanionURLCodec.encode(otherRoute)) == otherRoute)
        let request = CompanionRequest(id: identity(8), route: route)
        let original = try currentPrompt(CompanionPolicy.decide(request))
        let changed = CompanionRequest(id: request.id, route: otherRoute)
        let other = try currentPrompt(CompanionPolicy.decide(changed, consent: .approved(original)))
        #expect(other != original)
    }

    @Test func installStateIsAlwaysCheckedButNeverGrantsConsent() throws {
        let target = try reference("/Fixtures/Selected Album")
        let outgoing = CompanionRequest(id: identity(7), route: .photoHarborSimilarScan(target: target))
        #expect(CompanionPolicy.decide(outgoing, photoHarbor: .notInstalled) == .photoHarborInstallInfo)
        #expect(CompanionPolicy.decide(outgoing) == .photoHarborInstallationUnknown)
        let prompt = try currentPrompt(CompanionPolicy.decide(outgoing, photoHarbor: .installed))
        #expect(prompt.purpose == .shareSelectedTargetWithPhotoHarbor)
        #expect(CompanionPolicy.decide(outgoing, photoHarbor: .installed, consent: .declined(prompt)) == .declined)
        #expect(CompanionPolicy.decide(outgoing, photoHarbor: .installed, consent: .approved(prompt))
                == .photoHarborHandoffIntent(target))
        #expect(CompanionPolicy.decide(outgoing, photoHarbor: .notInstalled, consent: .approved(prompt))
                == .photoHarborInstallInfo)
        #expect(CompanionPolicy.decide(outgoing, photoHarbor: .unknown, consent: .approved(prompt))
                == .photoHarborInstallationUnknown)
    }

    private func reference(_ value: String) throws -> CompanionTargetReference {
        try CompanionTargetReference(localPathText: value)
    }

    private func identity(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }

    private func currentPrompt(_ decision: CompanionDecision) throws -> CompanionConsentPrompt {
        let value: CompanionConsentPrompt?
        if case let .awaitingConsent(prompt) = decision { value = prompt } else { value = nil }
        return try #require(value)
    }
}
