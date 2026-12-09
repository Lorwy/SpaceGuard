import Foundation

/// 最早的有效样本与当前样本作差，不累加单次上涨（避免反复写入/缩小夸大净增长）。
struct RadarGrowthWindow {
    private struct Entry {
        var samples: [RadarDirectorySample] = []
        var lastBurst: Date?
    }

    let settings: RadarWindowConfiguration
    // 与待复查路径的身份口径一致：Swift String 相等会合并 Unicode 规范等价字节。
    private var entries: [Data: Entry] = [:]

    init(_ settings: RadarWindowConfiguration) {
        self.settings = settings
    }

    mutating func add(_ sample: RadarDirectorySample, attribution: RadarAttribution) -> RadarBurstWrite? {
        let key = Data(sample.path.utf8)
        if entries[key] == nil, entries.count == settings.maximumPaths,
           let oldest = entries.min(by: { lhs, rhs in
               let left = lhs.value.samples.last?.time ?? .distantPast
               let right = rhs.value.samples.last?.time ?? .distantPast
               return left == right ? lhs.key.lexicographicallyPrecedes(rhs.key) : left < right
           })?.key {
            entries.removeValue(forKey: oldest)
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
