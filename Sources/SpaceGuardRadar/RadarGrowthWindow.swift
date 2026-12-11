import Foundation

/// 最早的有效样本与当前样本作差，不累加单次上涨（避免反复写入/缩小夸大净增长）。
struct RadarGrowthWindow {
    private struct Entry {
        var samples: [RadarDirectorySample] = []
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
        let key = Key(path: Data(sample.path.utf8), originalDevice: originalDevice)
        if entries[key] == nil, entries.count == settings.maximumPaths,
           let oldest = entries.min(by: { lhs, rhs in
               let left = lhs.value.samples.last?.time ?? .distantPast
               let right = rhs.value.samples.last?.time ?? .distantPast
               return left == right ? lhs.key.precedes(rhs.key) : left < right
           }), let oldestTime = oldest.value.samples.last?.time {
            // 满载时把新候选也纳入比较，迟到的更旧观测不能挤掉较新的基线。
            // 同一时刻按字节路径、来源设备排序，保留排序较后的条目。
            guard sample.time > oldestTime || (sample.time == oldestTime && oldest.key.precedes(key)) else { return nil }
            entries.removeValue(forKey: oldest.key)
        }
        var entry = entries[key, default: Entry()]
        if let previous = entry.samples.last, sample.time <= previous.time { return nil }
        let cutoff = sample.time.addingTimeInterval(-settings.duration)
        entry.samples.removeAll { $0.time < cutoff }
        entry.samples.append(sample)
        if entry.samples.count > settings.samplesPerPath {
            entry.samples.removeFirst(entry.samples.count - settings.samplesPerPath)
        }
        defer { entries[key] = entry }
        guard let baseline = entry.samples.first, baseline.time < sample.time,
              sample.allocatedBytes >= baseline.allocatedBytes,
              sample.allocatedBytes - baseline.allocatedBytes > settings.threshold,
              entry.lastBurst.map({ $0 <= cutoff }) ?? true else {
            return nil
        }
        entry.lastBurst = sample.time
        return RadarBurstWrite(
            id: UUID(), path: sample.path, observedAt: sample.time, windowStartedAt: baseline.time,
            increaseBytes: sample.allocatedBytes - baseline.allocatedBytes, attribution: attribution
        )
    }
}
