/// 四口径空间占用度量模型（严格区分逻辑大小、物理块占用、可回收估算与实际释放量）。
public struct SizeMetrics: Sendable, Hashable, Codable {
    /// 逻辑字节长度（对应 `st_size`）
    public let logicalBytes: Int64

    /// 实际物理块占用字节数（对应 `st_blocks * 512`）
    public let allocatedBytes: Int64

    /// 预计可回收字节数；若含 APFS Clone/Snapshot 无法精确估算则为 `nil`
    public let estimatedReclaimableBytes: Int64?

    /// 实际释放字节数；仅在删除事务完成后由卷容量前后差值写入
    public let actualFreedBytes: Int64?

    /// 零占用度量常量
    public static let zero = SizeMetrics(
        logicalBytes: 0,
        allocatedBytes: 0,
        estimatedReclaimableBytes: 0,
        actualFreedBytes: nil
    )

    /// 创建四口径空间占用度量。
    /// - Parameters:
    ///   - logicalBytes: 逻辑字节长度。
    ///   - allocatedBytes: 实际物理块占用字节数。
    ///   - estimatedReclaimableBytes: 预计可回收字节数，无法精确估算时传 `nil`。
    ///   - actualFreedBytes: 实际释放字节数，事务执行前为 `nil`。
    public init(
        logicalBytes: Int64,
        allocatedBytes: Int64,
        estimatedReclaimableBytes: Int64? = nil,
        actualFreedBytes: Int64? = nil
    ) {
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.actualFreedBytes = actualFreedBytes
    }

    /// 返回写入 `actualFreedBytes` 后的新不可变实例。
    /// - Parameter actualFreedBytes: 删除事务完成后观测到的实际释放字节数。
    /// - Returns: 更新 `actualFreedBytes` 后的 `SizeMetrics` 副本。
    public func withActualFreedBytes(_ actualFreedBytes: Int64?) -> SizeMetrics {
        SizeMetrics(
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            estimatedReclaimableBytes: estimatedReclaimableBytes,
            actualFreedBytes: actualFreedBytes
        )
    }
}
