import CoreServices
import Foundation
@testable import SpaceGuardRadar
import Testing

private struct HistoryFixture {
    let source: RadarHistoryStream

    init(resume: RadarResumeMode = .after(10)) throws {
        let scope = try RadarVolumeScope(volumeID: UUID(), rootPath: "/synthetic/watch", deviceRelativePath: "/synthetic/watch")
        source = RadarHistoryStream(scope: scope, device: 7, resume: resume)
    }

    func change(_ id: UInt64, _ leaf: String = "entry") -> RadarChange {
        RadarChange(eventID: id, path: source.scope.rootPath + "/" + leaf)
    }

    func batches(capacity: Int = 4) -> RadarSignalMailbox {
        RadarSignalMailbox(capacity: capacity, history: source)
    }
}

@Suite
struct RadarHistoryEvidenceTests {
    @Test func nativeFlagMappingPrioritizesLossAndRecognizesSentinel() {
        let marker = UInt32(kFSEventStreamEventFlagHistoryDone)
        #expect(RadarNativeEventKind(flags: marker) == .historyDone)
        #expect(RadarNativeEventKind(flags: UInt32(kFSEventStreamEventFlagItemCreated)) == .changes)
        let flags: [(Int, RadarLossReason)] = [
            (kFSEventStreamEventFlagMustScanSubDirs, .nativeOverflow),
            (kFSEventStreamEventFlagKernelDropped, .nativeOverflow),
            (kFSEventStreamEventFlagUserDropped, .nativeOverflow),
            (kFSEventStreamEventFlagEventIdsWrapped, .eventIDsWrapped),
            (kFSEventStreamEventFlagRootChanged, .rootChanged),
            (kFSEventStreamEventFlagMount, .volumeInterrupted),
            (kFSEventStreamEventFlagUnmount, .volumeInterrupted)
        ]
        for (flag, reason) in flags {
            #expect(RadarNativeEventKind(flags: marker | UInt32(flag)) == .loss(reason))
        }
    }

    @Test func isolatedSentinelDoesNotUseCapacityOrPassUndeliveredChanges() async throws {
        let input = try HistoryFixture()
        let box = input.batches(capacity: 1)
        var history = RadarNativeBatch()
        history.changes = [input.change(11, "first"), input.change(11, "second")]
        var sentinel = RadarNativeBatch()
        sentinel.appendHistoryDone()

        #expect(box.historyEvidence?.status == .awaitingMarker)
        #expect(box.offerNative(history, source: input.source))
        #expect(box.offerNative(sentinel, source: input.source))
        #expect(box.historyEvidence?.status == .awaitingDelivery)
        #expect(await box.next() == .changes(history.changes))
        #expect(box.historyEvidence == RadarHistoryEvidence(stream: input.source, status: .boundaryDelivered(historicalChanges: 2)))
        box.finish()
        #expect(await box.next() == nil)
        #expect(box.stoppedBecause == nil)
    }

    @Test func mixedCallbackSplitsOnlyEvidenceNotPublicDataBatch() async throws {
        let input = try HistoryFixture()
        let box = input.batches()
        var mixed = RadarNativeBatch()
        mixed.changes.append(input.change(11, "historical"))
        mixed.appendHistoryDone()
        mixed.changes.append(input.change(12, "live"))
        #expect(box.offerNative(mixed, source: input.source))
        #expect(box.historyEvidence?.status == .awaitingDelivery)
        #expect(await box.next() == .changes(mixed.changes))
        #expect(box.historyEvidence?.status == .boundaryDelivered(historicalChanges: 1))
    }

    @Test func sourceGenerationMismatchIsIgnoredAndDuplicateDoesNotBecomeEvidence() async throws {
        let input = try HistoryFixture()
        let retired = RadarHistoryStream(scope: input.source.scope, device: input.source.device, resume: input.source.resume)
        let box = input.batches()
        var sentinel = RadarNativeBatch()
        sentinel.appendHistoryDone()

        #expect(box.offerNative(sentinel, source: retired))
        #expect(box.offerNativeLoss(.nativeOverflow, source: retired))
        #expect(box.historyEvidence?.status == .awaitingMarker)
        #expect(box.offerNative(sentinel, source: input.source))
        #expect(box.historyEvidence?.status == .boundaryDelivered(historicalChanges: 0))
        #expect(!box.offerNative(sentinel, source: input.source))
        #expect(box.historyEvidence?.status == .unknown(.duplicateMarker))
        box.finish()
        #expect(await box.next() == .historyLost(.invalidEvent))
        #expect(await box.next() == nil)
        #expect(box.stoppedBecause == .invalidEvent)
    }

    @Test func lossInvalidatesEvenAPreviouslyDeliveredBoundary() async throws {
        let input = try HistoryFixture()
        let box = input.batches(capacity: 1)
        var sentinel = RadarNativeBatch()
        sentinel.appendHistoryDone()
        #expect(box.offerNative(sentinel, source: input.source))
        #expect(box.historyEvidence?.status == .boundaryDelivered(historicalChanges: 0))

        for id in 11...12 {
            var data = RadarNativeBatch()
            data.changes.append(input.change(UInt64(id)))
            #expect(box.offerNative(data, source: input.source) == (id == 11))
        }
        #expect(!box.offerNative(sentinel, source: input.source))
        #expect(box.historyEvidence?.status == .unknown(.loss(.consumerBackpressure)))
        #expect(await box.next() == .historyLost(.consumerBackpressure))
        #expect(await box.next() == nil)
    }

    @Test func deliveryAndEventOrderFailuresNeverBecomeCompletionEvidence() throws {
        let input = try HistoryFixture()
        var state = RadarHistoryDelivery(stream: input.source)
        var first = RadarNativeBatch()
        first.changes = [input.change(11)]
        var second = RadarNativeBatch()
        second.changes = [input.change(12)]
        second.appendHistoryDone()
        #expect(state.offer(first) == 1)
        #expect(state.offer(second) == 2)
        state.deliver(2)
        state.deliver(1)
        #expect(state.evidence.status == .unknown(.deliveryOrder))

        var reordered = RadarHistoryDelivery(stream: input.source)
        #expect(reordered.offer(second) == 1)
        #expect(reordered.offer(first) == nil)
        reordered.deliver(1)
        #expect(reordered.evidence.status == .unknown(.eventOrder))
    }

    @Test func fromNowOrStoppedStreamCannotClaimRetainedReplay() async throws {
        let now = try HistoryFixture(resume: .fromNow)
        let box = now.batches()
        #expect(box.historyEvidence?.status == .notRequested)
        var sentinel = RadarNativeBatch()
        sentinel.appendHistoryDone()
        #expect(box.offerNative(sentinel, source: now.source))
        #expect(box.historyEvidence?.status == .unknown(.unexpectedMarker))
        box.finish()
        #expect(await box.next() == nil)
        #expect(box.stoppedBecause == nil)

        let historic = try HistoryFixture()
        let unmarked = historic.batches()
        unmarked.finish()
        #expect(unmarked.historyEvidence?.status == .unknown(.stoppedWithoutMarker))
        #expect(unmarked.stoppedBecause == .unexpectedStop)
    }

    @Test func outOfOrderContinuationDiscardsOnlyUndeliveredBatchesAndClosesOnce() async throws {
        let input = try HistoryFixture()
        let box = input.batches()
        var first = RadarNativeBatch()
        first.changes = [input.change(11)]
        #expect(box.offerNative(first, source: input.source))
        #expect(await box.next() == .changes(first.changes))

        var queued = RadarNativeBatch()
        queued.changes = [input.change(19)]
        #expect(box.offerNative(queued, source: input.source))
        var reversed = RadarNativeBatch()
        reversed.changes = [input.change(17)]
        #expect(!box.offerNative(reversed, source: input.source))
        #expect(!box.offerNativeLoss(.volumeInterrupted, source: input.source))
        box.finish()
        #expect(await box.next() == .historyLost(.invalidEvent))
        #expect(await box.next() == nil)
        #expect(box.historyEvidence?.status == .unknown(.eventOrder))
        #expect(box.stoppedBecause == .invalidEvent)
    }

    @Test func stopWithPendingHistoryDoesNotCountAsTransportDelivery() async throws {
        let input = try HistoryFixture()
        let box = input.batches()
        var mixed = RadarNativeBatch()
        mixed.changes = [input.change(11)]
        mixed.appendHistoryDone()
        #expect(box.offerNative(mixed, source: input.source))
        #expect(box.historyEvidence?.status == .awaitingDelivery)
        box.finish()
        #expect(await box.next() == nil)
        #expect(box.historyEvidence?.status == .unknown(.loss(.stoppedWithPending)))
    }
}
