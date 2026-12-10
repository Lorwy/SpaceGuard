/// 由可信上游提供的输入范围口径；这不是内容授权，也不代表全盘覆盖。
package enum DedupeBatchInputCoverage: Sendable, Equatable {
    case verifiedCompleteSelection
    case incompleteOrUnverifiedSelection
}

/// 单批工作上限。主动拒绝超量批次，不拆分同大小候选，否则可能遗漏重复组。
package struct DedupeBatchBudget: Sendable {
    package static let maximumCandidateLimit = 4_096
    package static let maximumLogicalByteLimit: Int64 = 4 * 1024 * 1024 * 1024

    package let candidateLimit: Int
    package let logicalByteLimit: Int64

    package init(candidateLimit: Int = 1_024, logicalByteLimit: Int64 = 512 * 1024 * 1024) {
        self.candidateLimit = min(max(0, candidateLimit), Self.maximumCandidateLimit)
        self.logicalByteLimit = min(max(0, logicalByteLimit), Self.maximumLogicalByteLimit)
    }
}

package enum DedupeBatchBudgetLimit: Sendable, Equatable {
    case candidateCount
    case logicalBytes
}

package enum DedupeBatchCoverageGap: Hashable, Sendable {
    case upstreamIncompleteOrUnverified
    case invalidCandidateFacts
    case candidatesNotVerified
}

package enum DedupeBatchOutcome: Sendable, Equatable {
    /// 仅表示可信输入范围内的已覆盖结果；不是整卷、实时快照或释放授权。
    case complete(DedupePipelineReport)
    /// 仅保留已经确认的组；不提供整体计数、整体字节或可释放估算。
    case partial(confirmedGroups: [DuplicateGroup], reasons: Set<DedupeBatchCoverageGap>)
    case budgetExceeded(DedupeBatchBudgetLimit)
    case contentReaderUnavailable
    /// 取消不公开已处理前缀，避免将其当成最新完整报告。
    case cancelled
}
