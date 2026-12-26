/// 卷扫描的纯调度策略。由单个串行所有者维护，时间来自同一 ContinuousClock 起点。
/// 不保存路径、不创建定时器；调用方每次变更后按 nextDeadline 重排单次唤醒。
struct VolumeSamplingCadence: Sendable {
    /// 每次开始产生独立令牌，即使新会话在同一时刻开始也不接受上一会话的回调。
    final class Ticket: Sendable {
        let startedAt: Duration
        let requiresRevalidation: Bool

        fileprivate init(startedAt: Duration, requiresRevalidation: Bool) {
            self.startedAt = startedAt
            self.requiresRevalidation = requiresRevalidation
        }
    }

    private enum Phase { case active, paused, stopped }

    private struct Burst {
        let first: Duration
        var last: Duration

        var deadline: Duration {
            min(last + .seconds(15), first + .seconds(60))
        }
    }

    private var phase = Phase.active
    private var burst: Burst?
    private var manual = false
    private var flight: Ticket?
    private var invalidated = false
    private var writeAfter = Duration.zero
    private var automaticAfter = Duration.zero
    private var watermark = Duration.zero
    private(set) var requiresRevalidation = true

    /// 首次立即核验采样。断档也需重新核验，但不能靠反复溢出绕过昂贵扫描的冷却。
    var nextDeadline: Duration? {
        guard phase == .active, flight == nil else { return nil }
        if manual { return max(watermark, writeAfter) }
        guard requiresRevalidation || burst != nil else { return nil }
        let due = requiresRevalidation ? watermark : burst?.deadline ?? watermark
        return max(due, automaticAfter, writeAfter)
    }

    /// 连续变化只更新末次时刻。扫描期间的全部变化共用一个尾随窗口。
    mutating func signal(at now: Duration) {
        guard phase == .active, advance(now) else { return }
        if burst == nil {
            burst = Burst(first: now, last: now)
        } else {
            burst?.last = now
        }
    }

    /// 手动请求可越过自动退避，但不会并行发起扫描或跳过写入间隔。
    mutating func requestManual(at now: Duration) {
        guard phase == .active, advance(now) else { return }
        manual = true
    }

    /// 丢事件、卷失联或唤醒后只允许重新核验基线。旧任务须结束或确认取消才能再次开始。
    mutating func markGap(at now: Duration) {
        guard phase != .stopped else { return }
        _ = advance(now)
        requiresRevalidation = true
        invalidated = flight != nil
        burst = nil
        manual = false
    }

    mutating func pause(at now: Duration) {
        guard phase == .active else { return }
        markGap(at: now)
        phase = .paused
    }

    mutating func resume(at now: Duration) {
        guard phase == .paused, advance(now) else { return }
        phase = .active
    }

    /// 终态；要切换监控范围须重新创建会话。
    mutating func stop() {
        phase = .stopped
        flight = nil
        burst = nil
        manual = false
        requiresRevalidation = true
    }

    /// 时钟提前、过期回调或已有扫描时不发令牌。核验未通过不能把结果交给存储层。
    mutating func begin(at now: Duration) -> Ticket? {
        guard let due = nextDeadline, now >= due, advance(now) else { return nil }
        let ticket = Ticket(startedAt: now, requiresRevalidation: requiresRevalidation)
        flight = ticket
        invalidated = false
        burst = nil
        manual = false
        return ticket
    }

    /// 交给存储层之前必须再查，不能仅凭扫描开始时的许可写入。
    func canCommit(_ ticket: Ticket) -> Bool {
        phase == .active && flight === ticket && !invalidated
    }

    /// 仅本轮有效且已成功保存时返回 true；失败、取消、断档均保留重新核验要求。
    /// 结束后自动冷却至少五分钟或扫描耗时的两倍；手动也需遵守存储层十秒间隔。
    @discardableResult
    mutating func finish(_ ticket: Ticket, at now: Duration, committed: Bool) -> Bool {
        guard flight === ticket, advance(now) else { return false }
        let accepted = committed && canCommit(ticket)
        flight = nil
        requiresRevalidation = !accepted
        if committed { writeAfter = now + .seconds(10) }
        automaticAfter = now + max(.seconds(300), (now - ticket.startedAt) * 2)
        return accepted
    }

    /// 使用进程内单调时间；拒绝逆序的旧计时器及不可能的时长，避免算术溢出。
    private mutating func advance(_ now: Duration) -> Bool {
        guard now >= watermark, now <= .seconds(Int64.max / 4) else { return false }
        watermark = now
        return true
    }
}
