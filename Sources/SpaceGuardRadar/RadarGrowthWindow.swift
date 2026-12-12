import Foundation

/// 增长窗口无法给出精确净增长判定的具体原因。
enum RadarGrowthCoverageGap: Equatable {
    /// 窗口内目前仅剩当前单个未过期样本，缺少更早基线。
    case singleSample
    /// `[cutoff, retainedBaselineAt)` 区间内曾有未过期观测因 `samplesPerPath` 预算被压缩丢弃，
    /// 无法无损重建窗口最早有效基线（不续用过期点，亦不冒充精确基线）。
    case evictedBaselineInWindow(latestEvictedAt: Date, retainedBaselineAt: Date)
    /// 净增长差值发生 `Int64` 溢出。
    case arithmeticOverflow
}

/// 增长窗口对单次观测的精确评估结论，显式区分「确实未超阈值」与「基线覆盖不足」。
enum RadarGrowthEvaluation: Equatable {
    /// 存在精确的最早未过期基线，且净增长严格超过阈值且不在冷却期。
    case burst(RadarBurstWrite)
    /// 存在精确的最早未过期基线，经核验净增长确实未超过阈值（含恰等阈值、持平或缩小）。
    case belowThreshold(baselineTime: Date, netIncreaseBytes: Int64)
    /// 当前仍处于上次触发后的冷却期内（不依赖基线，亦不伪造净增长）。
    case suppressedByCooldown(lastBurst: Date)
    /// 无法安全证明是否超过阈值（与 `belowThreshold` 严格区分）。
    case insufficientCoverage(RadarGrowthCoverageGap)
    /// 样本被忽略（时间戳不严格递增，或满载时按既定淘汰顺序被拒绝）。
    case ignored
}

/// 最早的有效样本与当前样本作差，不累加单次上涨（避免反复写入/缩小夸大净增长）。
struct RadarGrowthWindow {
    private struct Slot {
        let sample: RadarDirectorySample
        /// 在前一个保留槽位与本槽位之间被样本预算压缩丢弃的观测中，最晚的那次观测时间。
        var latestDroppedBefore: Date?
    }

    private struct Entry {
        var slots: [Slot] = []
        var lastBurst: Date?
    }

    private struct Key: Hashable {
        let path: Data
        let originalDevice: Int32?

        func precedes(_ other: Key) -> Bool {
            if path != other.path { return path.lexicographicallyPrecedes(other.path) }
            switch (originalDevice, other.originalDevice) {
            case (.none, .some): return true
            case let (.some(left), .some(right)): return left < right
            default: return false
            }
        }
    }

    let settings: RadarWindowConfiguration
    // 除了精确路径，还隔离原设备与未知来源，不能借未绑定基线导出有绑定的增长。
    private var entries: [Key: Entry] = [:]

    init(_ settings: RadarWindowConfiguration) {
        self.settings = settings
    }

    mutating func add(
        _ sample: RadarDirectorySample, attribution: RadarAttribution, originalDevice: Int32? = nil
    ) -> RadarBurstWrite? {
        if case let .burst(write) = evaluate(sample, attribution: attribution, originalDevice: originalDevice) {
            return write
        }
        return nil
    }

    mutating func evaluate(
        _ sample: RadarDirectorySample, attribution: RadarAttribution, originalDevice: Int32? = nil
    ) -> RadarGrowthEvaluation {
        let key = Key(path: Data(sample.path.utf8), originalDevice: originalDevice)
        if entries[key] == nil, entries.count == settings.maximumPaths,
           let oldest = entries.min(by: { lhs, rhs in
               let left = lhs.value.slots.last?.sample.time ?? .distantPast
               let right = rhs.value.slots.last?.sample.time ?? .distantPast
               return left == right ? lhs.key.precedes(rhs.key) : left < right
           }), let oldestTime = oldest.value.slots.last?.sample.time {
            // 满载时把新候选也纳入比较，迟到的更旧观测不能挤掉较新的基线。
            // 同一时刻按字节路径、来源设备排序，保留排序较后的条目。
            guard sample.time > oldestTime || (sample.time == oldestTime && oldest.key.precedes(key)) else {
                return .ignored
            }
            entries.removeValue(forKey: oldest.key)
        }
        var entry = entries[key, default: Entry()]
        if let previous = entry.slots.last?.sample, sample.time <= previous.time { return .ignored }
        let cutoff = sample.time.addingTimeInterval(-settings.duration)
        entry.slots.removeAll { $0.sample.time < cutoff }
        entry.slots.append(Slot(sample: sample, latestDroppedBefore: nil))
        Self.compactSlots(&entry.slots, limit: settings.samplesPerPath)
        defer { entries[key] = entry }

        if let lastBurst = entry.lastBurst, lastBurst > cutoff {
            return .suppressedByCooldown(lastBurst: lastBurst)
        }
        guard let first = entry.slots.first, first.sample.time < sample.time else {
            return .insufficientCoverage(.singleSample)
        }
        if let latestDropped = first.latestDroppedBefore, latestDropped >= cutoff {
            return .insufficientCoverage(
                .evictedBaselineInWindow(latestEvictedAt: latestDropped, retainedBaselineAt: first.sample.time)
            )
        }
        // 已过期的丢弃水位不再影响后续判定，清理以保持状态干净。
        entry.slots[0].latestDroppedBefore = nil

        let (increase, overflow) = sample.allocatedBytes.subtractingReportingOverflow(first.sample.allocatedBytes)
        guard !overflow else {
            return .insufficientCoverage(.arithmeticOverflow)
        }
        guard increase > settings.threshold else {
            return .belowThreshold(baselineTime: first.sample.time, netIncreaseBytes: increase)
        }
        entry.lastBurst = sample.time
        return .burst(RadarBurstWrite(
            id: UUID(), path: sample.path, observedAt: sample.time, windowStartedAt: first.sample.time,
            increaseBytes: increase, attribution: attribution
        ))
    }

    /// 返回指定路径（及可选设备维度）当前保留的样本数量，仅用于内部有界性核验。
    func sampleCount(for path: String, originalDevice: Int32? = nil) -> Int {
        entries[Key(path: Data(path.utf8), originalDevice: originalDevice)]?.slots.count ?? 0
    }

    /// 在不超过 `limit` 的内存上限前提下压缩内部槽位：
    /// 始终保留窗口最早保留槽位（索引 0）与当前最新槽位（末位），
    /// 每次移除合并后相邻跨度 `slots[i + 1].sample.time - slots[i - 1].sample.time` 最小的内部槽位（平局选更早点），
    /// 并将被移除槽位及其前置丢弃水位合并到紧邻后继槽位的 `latestDroppedBefore`。
    /// 当窗口存在原始稀疏大间隔时，压缩仅在更密集区段合并，不改变既有稀疏间隔。
    private static func compactSlots(
        _ slots: inout [Slot],
        limit: Int
    ) {
        while slots.count > limit {
            guard slots.count >= 3 else {
                let removed = slots.removeFirst()
                let carried = maxDate(removed.sample.time, removed.latestDroppedBefore)
                if !slots.isEmpty {
                    slots[0].latestDroppedBefore = maxDate(carried, slots[0].latestDroppedBefore)
                }
                continue
            }
            var removeIndex = 1
            var smallestSpan = slots[2].sample.time.timeIntervalSince(slots[0].sample.time)
            if slots.count > 3 {
                for index in 2..<(slots.count - 1) {
                    let span = slots[index + 1].sample.time.timeIntervalSince(slots[index - 1].sample.time)
                    if span < smallestSpan {
                        smallestSpan = span
                        removeIndex = index
                    }
                }
            }
            let removed = slots.remove(at: removeIndex)
            let carried = maxDate(removed.sample.time, removed.latestDroppedBefore)
            slots[removeIndex].latestDroppedBefore = maxDate(carried, slots[removeIndex].latestDroppedBefore)
        }
    }

    private static func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }
}
