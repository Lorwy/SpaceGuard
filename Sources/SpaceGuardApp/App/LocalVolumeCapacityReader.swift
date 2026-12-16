import Foundation

/// 本机主卷实时容量只读读取器（仅查询卷级 `URLResourceValues`，不扫描目录也不触发 FDA 探针）。
enum LocalVolumeCapacityReader {
    /// 读取指定卷挂载点（默认 `/`）的真实总容量、可用空间与已用空间。
    static func readCapacity(at volumeURL: URL = URL(fileURLWithPath: "/")) -> DiskCapacitySummary? {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        guard let values = try? volumeURL.resourceValues(forKeys: keys),
              let totalCapacity = values.volumeTotalCapacity,
              totalCapacity > 0 else {
            return nil
        }

        let rawAvailable: Int64?
        if let importantAvailable = values.volumeAvailableCapacityForImportantUsage, importantAvailable >= 0 {
            rawAvailable = importantAvailable
        } else if let standardAvailable = values.volumeAvailableCapacity, standardAvailable >= 0 {
            rawAvailable = Int64(standardAvailable)
        } else {
            rawAvailable = nil
        }

        guard let available = rawAvailable else {
            return nil
        }

        let totalBytes = UInt64(totalCapacity)
        let availableBytes = min(totalBytes, UInt64(available))
        let usedBytes = totalBytes - availableBytes
        return DiskCapacitySummary(
            totalBytes: totalBytes,
            availableBytes: availableBytes,
            usedBytes: usedBytes
        )
    }
}
