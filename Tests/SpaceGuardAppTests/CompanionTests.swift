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

extension CompanionTests {
    @Test func intentSessionOnlyReturnsTheCurrentConfirmedOpaqueTargetOnce() async throws {
        let diary = IntentTestClock()
        let session = CompanionIntentSession(now: { diary.instant() })
        let target = try reference("/Fixtures/Selected-Album")
        let incoming = try CompanionURLCodec.encode(.openSpaceGuard(tab: .radar, target: target))
        let other = try CompanionURLCodec.encode(.openSpaceGuard(tab: .growth, target: nil))
        let prompt = try intentPrompt(await session.receive(incoming))
        #expect(prompt.purpose == .proposeReadOnlyPreview(.radar))
        #expect(!String(reflecting: prompt).contains("Selected-Album"))
        #expect(await session.receive(other) == .pendingRequestExists)

        // 模拟宿主双击一次确认：只一次得到当前意图。
        async let one = session.confirm(prompt)
        async let two = session.confirm(prompt)
        let outcomes = await [one, two]
        #expect(outcomes.filter { $0 == .intent(.preview(.radar, target)) }.count == 1)
        #expect(outcomes.filter { $0 == .notCurrent }.count == 1)

        let next = try intentPrompt(await session.receive(other))
        #expect(next.purpose == .navigateToTab(.growth))
        #expect(await session.confirm(next) == .intent(.navigate(.growth)))
    }

    @Test func intentSessionDeclineCancelAndDeadlineDiscardPendingAction() async throws {
        let clock = IntentTestClock()
        let session = CompanionIntentSession(now: { clock.instant() })
        let wire = try CompanionURLCodec.encode(.openSpaceGuard(tab: .overview, target: nil))
        let declined = try intentPrompt(await session.receive(wire))
        #expect(await session.decline(declined) == .declined)
        #expect(await session.confirm(declined) == .notCurrent)

        let cancelled = try intentPrompt(await session.receive(wire))
        #expect(await session.cancel(cancelled))
        #expect(await session.confirm(cancelled) == .notCurrent)

        let expired = try intentPrompt(await session.receive(wire))
        clock.advance(.seconds(60))
        #expect(await session.confirm(expired) == .expired)
        #expect(await session.confirm(expired) == .notCurrent)

        let replacement = try intentPrompt(await session.receive(wire))
        clock.advance(.seconds(59))
        #expect(await session.confirm(replacement) == .intent(.navigate(.overview)))
    }

    @Test func intentSessionEndAndLazyExpiryNeverCarryPendingAcrossNewPresentation() async throws {
        let clock = IntentTestClock()
        let session = CompanionIntentSession(now: { clock.instant() })
        let wire = try CompanionURLCodec.encode(.openSpaceGuard(tab: .growth, target: nil))
        let expired = try intentPrompt(await session.receive(wire))
        clock.advance(.seconds(75))
        let newer = try intentPrompt(await session.receive(wire))
        #expect(expired != newer)
        #expect(await session.confirm(expired) == .notCurrent)
        #expect(await session.cancel(expired) == false)
        await session.end()
        #expect(await session.confirm(newer) == .sessionEnded)
        #expect(await session.receive(wire) == .sessionEnded)

        let nextSession = CompanionIntentSession(now: { clock.instant() })
        let prompt = try intentPrompt(await nextSession.receive(wire))
        #expect(await nextSession.confirm(prompt) == .intent(.navigate(.growth)))
    }

    @Test func intentSessionOutgoingFlowRequiresLocalProposalAndCurrentInstallation() async throws {
        let target = try reference("/Fixtures/Album")
        let outgoingText = try CompanionURLCodec.encode(.photoHarborSimilarScan(target: target))
        let clock = IntentTestClock()
        let session = CompanionIntentSession(now: { clock.instant() })

        #expect(await session.receive(outgoingText) == .unsupportedDirection)
        #expect(await session.proposePhotoHarborHandoff(selectedTarget: target) == .photoHarborInstallationUnknown)
        #expect(await session.proposePhotoHarborHandoff(selectedTarget: target, installation: .notInstalled) == .photoHarborInstallInfo)

        let staleInstall = try intentPrompt(await session.proposePhotoHarborHandoff(selectedTarget: target, installation: .installed))
        #expect(staleInstall.purpose == .shareSelectedTargetWithPhotoHarbor)
        #expect(await session.confirm(staleInstall, installation: .notInstalled) == .photoHarborInstallInfo)
        #expect(await session.confirm(staleInstall, installation: .installed) == .notCurrent)

        let current = try intentPrompt(await session.proposePhotoHarborHandoff(selectedTarget: target, installation: .installed))
        #expect(await session.confirm(current, installation: .installed) == .intent(.handoff(target)))
        #expect(await session.confirm(current, installation: .installed) == .notCurrent)
    }

    private func intentPrompt(_ outcome: CompanionIntentSession.RequestOutcome) throws -> CompanionIntentPrompt {
        let value: CompanionIntentPrompt?
        if case let .needsConfirmation(prompt) = outcome { value = prompt } else { value = nil }
        return try #require(value)
    }

    private final class IntentTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = ContinuousClock.now

        func instant() -> ContinuousClock.Instant { lock.withLock { current } }
        func advance(_ amount: Duration) { lock.withLock { current = current.advanced(by: amount) } }
    }
}
