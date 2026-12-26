import Foundation

/// 公共磁盘容量与增量字节格式化工具。
enum ByteFormatters {
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func formatDeltaBytes(_ delta: Int64) -> String {
        if delta == 0 { return "0 KB" }
        let prefix = delta > 0 ? "+" : "-"
        let magnitude = delta == Int64.min ? Int64.max : abs(delta)
        return prefix + ByteCountFormatter.string(fromByteCount: magnitude, countStyle: .file)
    }
}
