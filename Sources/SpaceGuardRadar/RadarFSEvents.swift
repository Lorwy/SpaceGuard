import CoreServices
import Foundation
import SpaceGuardCore

/// 仅监视调用方指定的一处非根目录。创建模块或读取日志标识均不会启动监听。
public enum RadarFSEvents {
    /// 标识设备的事件日志；不是磁盘 UUID。无法确认日志身份时不续读旧游标。
    public static func journalID(for device: Int32) throws -> UUID {
        guard device != 0, let value = FSEventsCopyUUIDForDevice(device),
              let string = CFUUIDCreateString(nil, value),
              let id = UUID(uuidString: string as String) else {
            throw radarFailure("FSEvents journal identity unavailable")
        }
        return id
    }

    /// 调用方持有订阅期间才监听；恢复值直接作为该设备的排除式 sinceWhen。
    public static func start(scope: RadarVolumeScope, device: Int32, resume: RadarResumeMode,
                             capacity: Int = 64) throws -> RadarFSEventSubscription {
        // Codable 反序列化不一定经过业务构造器；在系统调用边界重验非根范围。
        _ = try RadarVolumeScope(volumeID: scope.volumeID, rootPath: scope.rootPath,
                                 deviceRelativePath: scope.deviceRelativePath)
        guard (1...256).contains(capacity), try journalID(for: device) == scope.volumeID else {
            throw radarFailure("invalid FSEvents capacity or journal identity")
        }
        let since: UInt64
        switch resume {
        case .fromNow: since = UInt64.max
        case .after(let id):
            guard id < UInt64.max else { throw radarFailure("reserved FSEvents resume ID") }
            since = id
        }
        let history = RadarHistoryStream(scope: scope, device: device, resume: resume)
        let box = RadarSignalMailbox(capacity: capacity, history: history)
        let owner = RadarNativeOwner()
        let input = RadarNativeInput(scope: scope, history: history, box: box, owner: owner)
        try owner.start(device: device, path: String(scope.deviceRelativePath.dropFirst()),
                        since: since, input: input)
        return RadarFSEventSubscription(box: box, owner: owner)
    }

    /// 将底层订阅完全交给会话；不向外暴露可并行读取或取消的第二个句柄。
    static func captureInput(scope: RadarVolumeScope, device: Int32,
                             resume: RadarResumeMode, capacity: Int = 64) throws -> RadarCaptureInput {
        let subscription = try start(scope: scope, device: device, resume: resume, capacity: capacity)
        return RadarCaptureInput(read: { await subscription.readForCapture() },
                                 cancelAndWait: { await subscription.cancelAndWait() },
                                 burstOrigin: .init(scope: scope, device: device))
    }
}

/// 单消费端异步订阅。主动取消或释放订阅都会解除系统监听；迟到回调不再投递。
public final class RadarFSEventSubscription: Sendable {
    public let signals: AsyncStream<RadarSignal>
    private let box: RadarSignalMailbox
    private let owner: RadarNativeOwner

    fileprivate init(box: RadarSignalMailbox, owner: RadarNativeOwner) {
        self.box = box
        self.owner = owner
        signals = AsyncStream(unfolding: { await box.next() }, onCancel: {
            box.finish()
            owner.stop()
        })
    }

    /// 可在任意线程重复调用，不等待系统回调队列。
    public func cancel() {
        box.finish()
        owner.stop()
    }

    /// 返回时系统句柄已释放，同时报告停止时已知但未能交付的缺口。
    public func cancelAndWait() async -> RadarLossReason? {
        owner.stop()
        await owner.waitUntilStopped()
        box.finish()
        return box.stoppedBecause
    }

    /// 只检查本订阅内部传输状态，不启动额外读取，也不证明任何事件已写入账本。
    var historyEvidence: RadarHistoryEvidence? { box.historyEvidence }

    fileprivate func readForCapture() async -> RadarCaptureInput.Read {
        await box.readForCapture()
    }

    deinit { cancel() }
}

/// 未处理批次及唯一等待者均在锁下交接。溢出时原子替换为一个终止标记，之后拒收所有事件。
final class RadarSignalMailbox: @unchecked Sendable {
    private struct Pending {
        let signal: RadarSignal
        let historyBatch: Int?
    }

    private let lock = NSLock()
    private let capacity: Int
    private var pending: [Pending] = []
    private var waiting: CheckedContinuation<RadarSignal?, Never>?
    private var ended = false
    private var loss: RadarLossReason?
    private var history: RadarHistoryDelivery?
    private var inputAfterStop = false
    private var stageReservation: RadarReplayReservation?

    /// 摘要默认关闭。正式系统订阅不能通过当前启动入口开启暂存。
    init(capacity: Int, history: RadarHistoryStream? = nil, retainStagingDigest: Bool = false) {
        self.capacity = capacity
        self.history = history.map { RadarHistoryDelivery(stream: $0, retainStagingDigest: retainStagingDigest) }
    }

    /// 返回 false 时上游应关闭，不再提交数据。
    @discardableResult
    func offer(_ signal: RadarSignal) -> Bool {
        enqueue(signal, batch: nil, source: nil)
    }

    /// 同一次回调的真实事件仍按旧行为交成一批，只有控制哨兵不占用普通队列容量。
    @discardableResult
    func offerNative(_ batch: RadarNativeBatch, source: RadarHistoryStream) -> Bool {
        let signal = batch.changes.isEmpty ? nil : RadarSignal.changes(batch.changes)
        return enqueue(signal, batch: batch, source: source)
    }

    @discardableResult
    func offerNativeLoss(_ reason: RadarLossReason, source: RadarHistoryStream) -> Bool {
        enqueue(.historyLost(reason), batch: nil, source: source)
    }

    private func enqueue(_ signal: RadarSignal?, batch: RadarNativeBatch?, source: RadarHistoryStream?) -> Bool {
        lock.lock()
        guard history?.stream == source else {
            // 该包不属于当前订阅：不传给 live，不污染当前证据，也不误关当前流。
            lock.unlock()
            return true
        }
        guard !ended else {
            if signal != nil || batch?.hasBoundary == true { inputAfterStop = true }
            if loss == nil, let signal {
                if case let .historyLost(reason) = signal { loss = reason } else { loss = .stoppedWithPending }
                if let loss { history?.invalidate(.loss(loss)) }
            }
            lock.unlock()
            return false
        }
        let historyBatch = batch.flatMap { history?.offer($0) }
        let checkedSignal = history?.continuationLoss.map(RadarSignal.historyLost) ?? signal
        guard let checkedSignal else {
            lock.unlock()
            return true
        }
        var item = Pending(signal: checkedSignal, historyBatch: historyBatch)
        if case let .historyLost(reason) = checkedSignal {
            item = terminate(reason)
        } else if pending.count >= capacity {
            item = terminate(.consumerBackpressure)
        }
        let receiver = waiting
        waiting = nil
        if receiver == nil { pending.append(item) }
        else { item = deliver(item) }
        let keepOpen = !ended
        lock.unlock()
        receiver?.resume(returning: item.signal)
        return keepOpen
    }

    // 调用方持锁。已交付的事实由 Tracker 保留；未交付队列被一个终止缺口取代。
    private func terminate(_ reason: RadarLossReason) -> Pending {
        ended = true
        loss = reason
        pending.removeAll()
        history?.invalidate(.loss(reason))
        return Pending(signal: .historyLost(reason), historyBatch: nil)
    }

    private func deliver(_ item: Pending) -> Pending {
        guard let ticket = item.historyBatch else { return item }
        history?.deliver(ticket)
        if let reason = history?.continuationLoss { return terminate(reason) }
        return item
    }

    func next() async -> RadarSignal? {
        await withCheckedContinuation { receiver in
            lock.lock()
            if !pending.isEmpty {
                let queued = pending.removeFirst()
                let item = deliver(queued)
                lock.unlock()
                receiver.resume(returning: item.signal)
            } else if ended || waiting != nil {
                lock.unlock()
                receiver.resume(returning: nil)
            } else {
                waiting = receiver
                lock.unlock()
            }
        }
    }

    func readForCapture() async -> RadarCaptureInput.Read {
        if let signal = await next() { return .signal(signal) }
        // 会话独占且不取消消费任务；停止缺口另由 cancelAndWait 返回。
        return .stopped
    }

    var stoppedBecause: RadarLossReason? { lock.withLock { loss } }

    var historyEvidence: RadarHistoryEvidence? { lock.withLock { history?.evidence } }

    /// 读取前仅能登记一次，避免把已关闭的旧邮箱重新包装成新尝试。
    func reserveReplayForStaging() -> RadarReplayReservation? {
        lock.withLock {
            guard !ended, waiting == nil, stageReservation == nil,
                  let history, history.pristineForStaging else { return nil }
            let reservation = RadarReplayReservation(source: history.stream)
            stageReservation = reservation
            return reservation
        }
    }

    var sealedReplayForStaging: RadarReplaySeal? {
        lock.withLock {
            guard ended, loss == nil, pending.isEmpty, !inputAfterStop,
                  let stageReservation, let digest = history?.stagedDigest else { return nil }
            return RadarReplaySeal(reservation: stageReservation, digest: digest)
        }
    }

    func finish() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        if !pending.isEmpty {
            loss = .stoppedWithPending
            history?.invalidate(.loss(.stoppedWithPending))
        }
        history?.finish()
        if loss == nil { loss = history?.continuationLoss }
        pending.removeAll()
        let receiver = waiting
        waiting = nil
        lock.unlock()
        receiver?.resume(returning: nil)
    }
}

/// 原始句柄只在管理串行队列读写。停止动作不占用回调队列，也不在 CoreServices 回调栈内释放句柄。
private final class RadarNativeOwner: @unchecked Sendable {
    private let management = DispatchQueue(label: "spaceguard.radar.management")
    private let delivery = DispatchQueue(label: "spaceguard.radar.events")
    private let stopLock = NSLock()
    private var stopScheduled = false
    private var handle: FSEventStreamRef?

    func start(device: Int32, path: String, since: UInt64, input: RadarNativeInput) throws {
        try management.sync {
            // 直到系统有机会通过 retain 接管 info，都保留 Swift 强引用。
            defer { withExtendedLifetime(input) {} }
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(input).toOpaque(),
                                               retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<RadarNativeInput>.fromOpaque(ptr).retain()
                return ptr
            }, release: { ptr in
                if let ptr { Unmanaged<RadarNativeInput>.fromOpaque(ptr).release() }
            }, copyDescription: nil)
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
            guard let stream = FSEventStreamCreateRelativeToDevice(nil, radarNativeCallback, &context, device,
                                                                    [path] as CFArray, since, 0.15, flags) else {
                throw radarFailure("FSEventStreamCreateRelativeToDevice failed")
            }
            FSEventStreamSetDispatchQueue(stream, delivery)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                throw radarFailure("FSEventStreamStart failed")
            }
            handle = stream
        }
    }

    func stop() {
        stopLock.lock()
        guard !stopScheduled else { stopLock.unlock(); return }
        stopScheduled = true
        management.async { [self] in
            guard let handle else { return }
            self.handle = nil
            FSEventStreamStop(handle)
            FSEventStreamInvalidate(handle)
            FSEventStreamRelease(handle)
        }
        // 任何并行的等待者都只能在停止动作入队后才到达管理队列。
        stopLock.unlock()
    }

    func waitUntilStopped() async {
        await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
            // 系统停止后等待交付串行队列中已排定的回调收束，最后才能读取缺口标记。
            management.async { [delivery] in
                delivery.async { completion.resume() }
            }
        }
    }
}

/// 原生回调保留的数据与系统资源所有者分离，避免句柄与回调 context 形成循环引用。
private final class RadarNativeInput: Sendable {
    let scope: RadarVolumeScope
    private let history: RadarHistoryStream
    private let box: RadarSignalMailbox
    private let stop: @Sendable () -> Void

    init(scope: RadarVolumeScope, history: RadarHistoryStream, box: RadarSignalMailbox, owner: RadarNativeOwner) {
        self.scope = scope
        self.history = history
        self.box = box
        self.stop = { [weak owner] in owner?.stop() }
    }

    func submit(_ batch: RadarNativeBatch) {
        if !box.offerNative(batch, source: history) { stop() }
    }

    func submitLoss(_ reason: RadarLossReason) {
        if !box.offerNativeLoss(reason, source: history) { stop() }
    }
}

enum RadarNativeEventKind: Equatable {
    case changes, historyDone, loss(RadarLossReason)

    /// 丢失标志优先：即使同条还有 HistoryDone，也不能把有缺口的通知作为历史结束证据。
    init(flags: FSEventStreamEventFlags) {
        func has(_ mask: Int) -> Bool { flags & UInt32(mask) != 0 }
        if has(kFSEventStreamEventFlagEventIdsWrapped) { self = .loss(.eventIDsWrapped) }
        else if has(kFSEventStreamEventFlagRootChanged) { self = .loss(.rootChanged) }
        else if has(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) { self = .loss(.volumeInterrupted) }
        else if has(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped) {
            self = .loss(.nativeOverflow)
        } else if has(kFSEventStreamEventFlagHistoryDone) { self = .historyDone }
        else { self = .changes }
    }
}

/// 将设备坐标显式转换为宿主授权路径，不接受同文字前缀的兄弟目录，也不转发越界原文。
private func absolutePath(_ raw: String, scope: RadarVolumeScope) -> String? {
    let path = raw.hasPrefix("/") ? raw : "/" + raw
    guard RadarPath.valid(path), RadarPath.contains(path, under: scope.deviceRelativePath) else { return nil }
    let suffix = path.utf8.dropFirst(scope.deviceRelativePath.utf8.count)
    let result = scope.rootPath + String(decoding: suffix, as: UTF8.self)
    return scope.contains(result) ? result : nil
}

private let radarNativeCallback: FSEventStreamCallback = { _, info, count, rawPaths, flags, ids in
    guard let info else { return }
    let input = Unmanaged<RadarNativeInput>.fromOpaque(info).takeUnretainedValue()
    guard (0...1_024).contains(count) else { input.submitLoss(.nativeOverflow); return }
    // C 数组仅在本次回调有效，转换时限制整个批次的内存。先看控制标志，不能把历史哨兵当路径。
    let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
    var batch = RadarNativeBatch()
    var remaining = 128 * 1_024
    for i in 0..<count {
        switch RadarNativeEventKind(flags: flags[i]) {
        case let .loss(reason):
            input.submitLoss(reason)
            return
        case .historyDone:
            batch.appendHistoryDone()
            continue
        case .changes:
            break
        }
        guard let pointer = paths[i] else { input.submitLoss(.invalidEvent); return }
        let length = strnlen(pointer, 4_097)
        guard length <= 4_096, length <= remaining else { input.submitLoss(.nativeOverflow); return }
        guard ids[i] > 0, ids[i] < UInt64.max,
              let raw = String(validatingCString: pointer),
              let path = absolutePath(raw, scope: input.scope) else {
            input.submitLoss(.invalidEvent)
            return
        }
        let cost = max(length, path.utf8.count)
        guard cost <= remaining else { input.submitLoss(.nativeOverflow); return }
        remaining -= cost
        batch.changes.append(RadarChange(eventID: ids[i], path: path))
    }
    if !batch.changes.isEmpty || batch.hasBoundary { input.submit(batch) }
}
