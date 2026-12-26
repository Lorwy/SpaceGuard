import Testing
@testable import SpaceGuardApp

struct VolumeSamplingCadenceTests {
    private func requireTicket(_ ticket: VolumeSamplingCadence.Ticket?) throws -> VolumeSamplingCadence.Ticket {
        try #require(ticket)
    }

    private func initialized() throws -> VolumeSamplingCadence {
        var state = VolumeSamplingCadence()
        let ticket = try requireTicket(state.begin(at: .zero))
        #expect(ticket.requiresRevalidation)
        let accepted = state.finish(ticket, at: .seconds(1), committed: true)
        #expect(accepted)
        #expect(state.nextDeadline == nil)
        return state
    }

    @Test func quietPeriodAndBoundedStorm() throws {
        var state = try initialized()
        state.signal(at: .seconds(301))
        state.signal(at: .seconds(309))
        #expect(state.nextDeadline == .seconds(324))
        for tick in 0..<100_000 {
            state.signal(at: .seconds(310) + .microseconds(tick * 500))
        }
        #expect(state.nextDeadline == .seconds(361))
        let early = state.begin(at: .seconds(360))
        #expect(early == nil)
        let ticket = try requireTicket(state.begin(at: .seconds(361)))
        #expect(!ticket.requiresRevalidation)
        #expect(state.canCommit(ticket))
        #expect(state.nextDeadline == nil)
    }

    @Test func oneTrailingWindowAndProportionalBackoff() throws {
        var state = VolumeSamplingCadence()
        let first = try requireTicket(state.begin(at: .zero))
        for time in 1...199 {
            state.signal(at: .seconds(time))
        }
        let nested = state.begin(at: .seconds(200))
        #expect(nested == nil)
        state.finish(first, at: .seconds(200), committed: true)
        #expect(state.nextDeadline == .seconds(600))
        let trailing = try requireTicket(state.begin(at: .seconds(600)))
        state.finish(trailing, at: .seconds(601), committed: true)
        #expect(state.nextDeadline == nil)
    }

    @Test func manualRespectsStorageFloorAndCoalesces() throws {
        var state = try initialized()
        state.signal(at: .seconds(2))
        #expect(state.nextDeadline == .seconds(301))
        state.requestManual(at: .seconds(3))
        #expect(state.nextDeadline == .seconds(11))
        let early = state.begin(at: .seconds(10))
        #expect(early == nil)
        let ticket = try requireTicket(state.begin(at: .seconds(11)))
        state.signal(at: .seconds(12))
        state.requestManual(at: .seconds(13))
        state.requestManual(at: .seconds(14))
        #expect(state.nextDeadline == nil)
        state.finish(ticket, at: .seconds(15), committed: true)
        #expect(state.nextDeadline == .seconds(25))
        let next = try requireTicket(state.begin(at: .seconds(25)))
        state.finish(next, at: .seconds(26), committed: true)
        #expect(state.nextDeadline == nil)
    }

    @Test func gapInvalidatesInFlightUntilAcknowledged() throws {
        var state = try initialized()
        state.requestManual(at: .seconds(20))
        let old = try requireTicket(state.begin(at: .seconds(20)))
        state.markGap(at: .seconds(21))
        #expect(!state.canCommit(old))
        state.requestManual(at: .seconds(22))
        #expect(state.nextDeadline == nil)
        let accepted = state.finish(old, at: .seconds(23), committed: false)
        #expect(!accepted)
        let fresh = try requireTicket(state.begin(at: .seconds(23)))
        #expect(fresh.requiresRevalidation)
        let stale = state.finish(old, at: .seconds(80), committed: true)
        #expect(!stale)
        #expect(state.canCommit(fresh))
        state.finish(fresh, at: .seconds(24), committed: true)
        #expect(!state.requiresRevalidation)
    }

    @Test func sleepResumeAndStopAreIdempotent() throws {
        var state = VolumeSamplingCadence()
        let old = try requireTicket(state.begin(at: .zero))
        state.pause(at: .seconds(2))
        state.pause(at: .seconds(3))
        state.requestManual(at: .seconds(4))
        state.signal(at: .seconds(5))
        #expect(state.nextDeadline == nil)
        state.resume(at: .seconds(6))
        state.resume(at: .seconds(7))
        #expect(!state.canCommit(old))
        let stale = state.finish(old, at: .seconds(8), committed: true)
        #expect(!stale)
        #expect(state.nextDeadline == .seconds(308))
        state.requestManual(at: .seconds(9))
        #expect(state.nextDeadline == .seconds(18))
        let current = try requireTicket(state.begin(at: .seconds(18)))
        #expect(current.requiresRevalidation)
        state.stop()
        state.stop()
        state.markGap(at: .seconds(19))
        state.resume(at: .seconds(20))
        state.requestManual(at: .seconds(21))
        #expect(!state.canCommit(current))
        let late = state.finish(current, at: .seconds(22), committed: true)
        #expect(!late)
        #expect(state.nextDeadline == nil)
    }

    @Test func failureRetriesOnlyAfterCooldownAndRejectsOldSession() throws {
        var state = VolumeSamplingCadence()
        var other = VolumeSamplingCadence()
        let ticket = try requireTicket(state.begin(at: .seconds(10)))
        let foreign = try requireTicket(other.begin(at: .seconds(10)))
        #expect(!state.canCommit(foreign))
        let early = state.finish(ticket, at: .seconds(9), committed: true)
        #expect(!early)
        #expect(state.canCommit(ticket))
        state.finish(ticket, at: .seconds(11), committed: false)
        state.markGap(at: .seconds(12))
        state.signal(at: .seconds(13))
        state.requestManual(at: .seconds(5))
        #expect(state.nextDeadline == .seconds(311))
        let retry = try requireTicket(state.begin(at: .seconds(311)))
        #expect(retry.requiresRevalidation)
    }
}
