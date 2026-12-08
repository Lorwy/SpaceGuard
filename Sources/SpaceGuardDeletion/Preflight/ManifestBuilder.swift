import CryptoKit
import Foundation
import SpaceGuardCore

public extension OperationManifest {
    /// 计算当前不可变清单的内容指纹（SHA-256 十六进制摘要）。
    ///
    /// 只要清单 `id`、操作类型、预计可回收字节数或任意条目快照字段发生变化，指纹即随之改变，从而使旧授权自动失效。
    var fingerprint: String {
        var hasher = SHA256()
        Self.feedString(id.uuidString, into: &hasher)
        Self.feedString(operationType.rawValue, into: &hasher)
        if let estimatedReclaimableBytes {
            Self.feedString("est:\(estimatedReclaimableBytes)", into: &hasher)
        } else {
            Self.feedString("est:nil", into: &hasher)
        }
        Self.feedString("count:\(items.count)", into: &hasher)

        for item in items {
            Self.feedString(item.id.uuidString, into: &hasher)
            Self.feedString("\(item.identity.volumeID):\(item.identity.fileID)", into: &hasher)
            Self.feedString(item.canonicalPath, into: &hasher)
            Self.feedString(item.fileType.rawValue, into: &hasher)
            Self.feedString("\(item.logicalBytes)", into: &hasher)
            if let modifiedAt = item.modifiedAt {
                Self.feedString("mtime:\(modifiedAt.timeIntervalSinceReferenceDate.bitPattern)", into: &hasher)
            } else {
                Self.feedString("mtime:nil", into: &hasher)
            }
            Self.feedString(item.riskLevel.rawValue, into: &hasher)
            Self.feedString(item.ruleID ?? "<nil>", into: &hasher)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func feedString(_ value: String, into hasher: inout SHA256) {
        let utf8 = Data(value.utf8)
        var length = UInt64(utf8.count).littleEndian
        withUnsafeBytes(of: &length) { bytes in
            hasher.update(data: Data(bytes))
        }
        hasher.update(data: utf8)
    }
}

extension FileIdentity {
    /// 当前身份是否已被真实文件系统确认（`volumeID` 与 `fileID` 均非零，拒绝零身份占位）。
    var isConfirmed: Bool {
        volumeID != 0 && fileID != 0
    }
}

/// 不可变删除清单构建器。
///
/// 仅绑定已明确选中的候选条目，并在构建阶段强制执行 `R0`/`R4`、`HardcodedDenylist`、路径规范化与身份唯一性门禁。
/// 预计可释放空间仅在全部入选条目均具备可信保守估算值时汇总，否则严格保留 `nil`（未知），绝不以逻辑大小充当可释放空间。
public enum ManifestBuilder {
    /// 将候选条目列表转换为不可变 `OperationManifest`。
    /// - Parameters:
    ///   - candidates: 待筛选的候选条目列表。
    ///   - operationType: 本次事务的操作类型。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    ///   - manifestID: 清单唯一标识，默认自动生成。
    ///   - createdAt: 清单创建时间，默认当前时间。
    /// - Returns: 通过静态安全门禁的不可变事务清单。
    public static func build(
        from candidates: [DeletionCandidate],
        operationType: OperationType = .cleanup,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        manifestID: UUID = UUID(),
        createdAt: Date = Date()
    ) throws -> OperationManifest {
        var manifestItems: [OperationManifestItem] = []
        var seenIDs = Set<UUID>()
        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()
        var totalEstimatedReclaimableBytes: Int64 = 0
        var hasCompleteConservativeEstimate = true

        for candidate in candidates {
            // 未选中条目（含默认不选的不确定项）不进入不可变清单
            guard candidate.isSelected else {
                continue
            }

            // 不确定项即使被误置选中标记，也不应静默放行
            if candidate.isUncertaintyFlagged {
                continue
            }

            guard candidate.riskLevel.isDeletable else {
                throw SpaceGuardError.riskLevelBlocked(
                    path: candidate.canonicalPath,
                    riskLevel: candidate.riskLevel
                )
            }

            guard candidate.logicalBytes >= 0 else {
                throw SpaceGuardError.invalidPath(
                    path: candidate.canonicalPath,
                    reason: "候选条目的逻辑字节数不能为负数"
                )
            }

            if let estimated = candidate.estimatedReclaimableBytes {
                guard estimated >= 0 else {
                    throw SpaceGuardError.invalidPath(
                        path: candidate.canonicalPath,
                        reason: "候选条目的预计可释放字节数不能为负数"
                    )
                }
                if hasCompleteConservativeEstimate {
                    let (nextEstimate, overflow) = totalEstimatedReclaimableBytes.addingReportingOverflow(estimated)
                    totalEstimatedReclaimableBytes = overflow ? Int64.max : nextEstimate
                }
            } else {
                // 任一条目无法给出可信保守释放量（如稀疏、共享、云占位），整体必须保守置为未知 `nil`
                hasCompleteConservativeEstimate = false
            }

            guard let normalizedPath = denylist.normalizePath(candidate.canonicalPath) else {
                throw SpaceGuardError.invalidPath(
                    path: candidate.canonicalPath,
                    reason: "候选路径为空、包含非法空字节或非绝对路径"
                )
            }

            try denylist.validateDeletable(
                path: normalizedPath,
                resolvedPath: candidate.resolvedPath,
                isDirectory: candidate.fileType == .directory
            )

            guard candidate.identity.isConfirmed else {
                throw SpaceGuardError.toctouMismatch(
                    path: candidate.canonicalPath,
                    reason: "候选条目的卷或文件节点身份未确认（零身份占位），拒绝进入清单"
                )
            }

            guard seenIDs.insert(candidate.id).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: normalizedPath,
                    reason: "候选清单内存在重复条目 ID: \(candidate.id.uuidString)"
                )
            }

            guard seenIdentities.insert(candidate.identity).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: normalizedPath,
                    reason: "候选清单内存在重复文件系统身份: \(candidate.identity.volumeID):\(candidate.identity.fileID)"
                )
            }

            guard seenPaths.insert(normalizedPath.lowercased()).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: normalizedPath,
                    reason: "候选清单内存在重复规范化路径: \(normalizedPath)"
                )
            }

            manifestItems.append(
                OperationManifestItem(
                    id: candidate.id,
                    identity: candidate.identity,
                    canonicalPath: normalizedPath,
                    fileType: candidate.fileType,
                    logicalBytes: candidate.logicalBytes,
                    modifiedAt: candidate.modifiedAt,
                    riskLevel: candidate.riskLevel,
                    ruleID: candidate.ruleID
                )
            )
        }

        let estimatedReclaimableBytes: Int64? =
            (manifestItems.isEmpty || !hasCompleteConservativeEstimate) ? nil : totalEstimatedReclaimableBytes

        let manifest = OperationManifest(
            id: manifestID,
            createdAt: createdAt,
            operationType: operationType,
            items: manifestItems,
            estimatedReclaimableBytes: estimatedReclaimableBytes
        )
        try manifest.preflightValidate(denylist: denylist)
        return manifest
    }
}
