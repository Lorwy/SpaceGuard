import Foundation
import SpaceGuardCore

/// 还原目标路径当前占用状态观测结果。
///
/// 仅当底层 `lstat` 明确返回 `ENOENT` 时才可记为 `.absent`；
/// 其他任何错误（如权限拒绝、目录循环、`ENOTDIR` 或状态未知）一律归为 `.indeterminate`。
public enum RestoreDestinationAvailability: Sendable, Hashable {
    /// 已明确确认目标路径不存在（无普通文件、目录、符号链接或悬空符号链接）。
    case absent
    /// 目标路径当前已存在条目（禁止覆盖）。
    case occupied
    /// 无法确认目标路径不存在（保持未核验状态，拒绝放行）。
    case indeterminate(errnoCode: Int32?)
}

/// 还原目标与其原父容器的纯只读观测快照。
///
/// 本快照仅描述观测时刻的状态，**不包含**搬移前的历史父目录身份，
/// 不能单独构成“已核验原父”结论，也不触发任何目录创建或写入操作。
public struct RestoreContainerObservation: Sendable, Hashable {
    /// 目标路径占用状态。
    public let destinationAvailability: RestoreDestinationAvailability
    /// 原父目录是否真实存在。
    public let parentExists: Bool
    /// 原父目录的 `lstat` 条目类型（必须为 `.directory`，符号链接或普通文件一律拒绝）。
    public let parentFileType: FileEntryType?
    /// 原父目录经 `realpath` 解析后的原始真实路径（解析失败必须为 `nil`，绝不回退或改写为 NFC）。
    public let resolvedParentPath: String?
    /// 当前观测到的父目录底层文件系统身份（仅用于与历史原父身份比对，不可补写成旧证据）。
    public let parentIdentity: FileIdentity?
    /// 原父目录当前进程是否可写可遍历（`W_OK | X_OK`）。
    public let parentIsWritable: Bool
    /// 若不可写或权限探测失败时记录的 `errno`。
    public let parentAccessErrno: Int32?

    /// 创建恢复容器只读观测快照。
    public init(
        destinationAvailability: RestoreDestinationAvailability,
        parentExists: Bool,
        parentFileType: FileEntryType?,
        resolvedParentPath: String?,
        parentIdentity: FileIdentity?,
        parentIsWritable: Bool,
        parentAccessErrno: Int32? = nil
    ) {
        self.destinationAvailability = destinationAvailability
        self.parentExists = parentExists
        self.parentFileType = parentFileType
        self.resolvedParentPath = resolvedParentPath
        self.parentIdentity = parentIdentity
        self.parentIsWritable = parentIsWritable
        self.parentAccessErrno = parentAccessErrno
    }

    /// 构造默认 Fail-Closed 的未知父容器观测。
    public static func unknownParent(
        destinationAvailability: RestoreDestinationAvailability = .indeterminate(errnoCode: nil),
        parentAccessErrno: Int32? = nil
    ) -> RestoreContainerObservation {
        RestoreContainerObservation(
            destinationAvailability: destinationAvailability,
            parentExists: false,
            parentFileType: nil,
            resolvedParentPath: nil,
            parentIdentity: nil,
            parentIsWritable: false,
            parentAccessErrno: parentAccessErrno
        )
    }
}

/// 保留原始 UTF-8 字节序列的期望恢复目的地描述。
///
/// 所有路径字段均为未经 NFC 改写的原始字节字符串；`HardcodedDenylist` 归一化仅用于安全策略判定，
/// **绝不**替换此处的任何路径身份。
public struct ExpectedRestoreDestination: Sendable, Hashable {
    /// 未经改写的原始目标绝对路径。
    public let rawOriginalPath: String
    /// 未经改写的原始父目录绝对路径。
    public let rawParentPath: String
    /// 未经改写的原始末端条目名称。
    public let rawEntryName: String
    /// 原清单记录的期望卷标识。
    public let expectedVolumeID: UInt64
    /// 搬移前持久化记录的历史原父目录身份（缺失时保持 `nil`，不得以现读身份替代）。
    public let expectedParentIdentity: FileIdentity?
    /// 原目标是否为目录。
    public let isDirectory: Bool

    /// 创建期望恢复目的地描述。
    public init(
        rawOriginalPath: String,
        rawParentPath: String,
        rawEntryName: String,
        expectedVolumeID: UInt64,
        expectedParentIdentity: FileIdentity?,
        isDirectory: Bool
    ) {
        self.rawOriginalPath = rawOriginalPath
        self.rawParentPath = rawParentPath
        self.rawEntryName = rawEntryName
        self.expectedVolumeID = expectedVolumeID
        self.expectedParentIdentity = expectedParentIdentity
        self.isDirectory = isDirectory
    }
}

/// 已通过纯预检/注入契约校验的恢复容器证据。
///
/// **重要安全边界**：本结构仅表示注入的历史原父身份与当前观测快照在契约层面一致，
/// 仍不构成真实文件系统原子还原许可，也未接入 `UndoExecutorActor` 执行放行。
public struct VerifiedRestoreContainer: Sendable, Hashable {
    /// 未经改写的原始目标绝对路径。
    public let rawOriginalPath: String
    /// 未经改写的原始父目录绝对路径。
    public let rawParentPath: String
    /// 未经改写的解析后真实父目录绝对路径。
    public let rawResolvedParentPath: String
    /// 未经改写的原始末端条目名称。
    public let rawEntryName: String
    /// 由原始真实父路径与原始末端条目名拼接得到的目标路径。
    public let rawResolvedTargetPath: String
    /// 与历史记录严格匹配的原父目录底层身份。
    public let verifiedParentIdentity: FileIdentity
    /// 核验一致的卷标识。
    public let expectedVolumeID: UInt64

    /// 创建纯预检恢复容器核验证据。
    public init(
        rawOriginalPath: String,
        rawParentPath: String,
        rawResolvedParentPath: String,
        rawEntryName: String,
        rawResolvedTargetPath: String,
        verifiedParentIdentity: FileIdentity,
        expectedVolumeID: UInt64
    ) {
        self.rawOriginalPath = rawOriginalPath
        self.rawParentPath = rawParentPath
        self.rawResolvedParentPath = rawResolvedParentPath
        self.rawEntryName = rawEntryName
        self.rawResolvedTargetPath = rawResolvedTargetPath
        self.verifiedParentIdentity = verifiedParentIdentity
        self.expectedVolumeID = expectedVolumeID
    }
}

/// 恢复容器预检处于「未核验」状态的原因（绝不等同于核验通过）。
public enum RestoreContainerUnverifiedReason: Sendable, Hashable {
    /// 未提供或未确认搬移前的历史原父目录身份（禁止将现读父身份补写成旧证据）。
    case missingHistoricalParentIdentity
    /// 原清单对象缺少已确认的卷或节点身份。
    case unconfirmedTargetIdentity
    /// 当前父目录真实路径或底层身份未观测到/未确认。
    case unknownParentObservation
    /// 目标路径占用状态不明。
    case indeterminateDestination(errnoCode: Int32?)
}

/// 恢复容器预检被明确拒绝的原因。
public enum RestoreContainerRejectionReason: Sendable, Hashable {
    /// 原目标本身命中 `HardcodedDenylist`（绝不减弱目标保护）。
    case targetBlockedByDenylist(path: String, matchedRule: String)
    /// 真实父路径组合后的目标命中 `HardcodedDenylist`。
    case resolvedTargetBlockedByDenylist(path: String, matchedRule: String)
    /// 原始路径非法或非字节级规范绝对路径（或 `HardcodedDenylist` 主目录配置无效）。
    case invalidOriginalPath(reason: String)
    /// 禁止直接将系统根目录 `/` 作为恢复容器。
    case rootContainerForbidden
    /// 提供的历史原父身份与目标自身身份相同或不同卷。
    case inconsistentHistoricalParentIdentity
    /// 目标路径已存在占用条目。
    case destinationOccupied
    /// 原父目录不存在（绝不自动新建目录）。
    case parentMissing
    /// 原父目录不是实体目录（如符号链接或普通文件）。
    case parentNotDirectory(observed: FileEntryType?)
    /// 观测到的真实父路径非法或非字节级规范绝对路径。
    case invalidResolvedParentPath
    /// 真实父路径与期望原父路径在 UTF-8 字节级不一致（防符号链接重定向与 NFC/NFD 混淆）。
    case untrustedParentRedirection
    /// 当前父目录卷标识与历史原父不一致。
    case parentVolumeMismatch(expected: UInt64, observed: UInt64)
    /// 当前父目录节点身份与历史原父不一致（同卷 `fileID` 漂移，如原父被删重建）。
    case parentIdentityMismatch(expected: FileIdentity, observed: FileIdentity)
    /// 原父目录不可写可遍历。
    case parentNotWritable(errnoCode: Int32?)
}

/// 独立「恢复容器验证」纯预检/注入结果（三态分离）。
public enum RestoreContainerValidationResult: Sendable, Hashable {
    /// 仅当提供可信历史原父身份且全部观测严格一致时返回。
    case verified(VerifiedRestoreContainer)
    /// 关键历史证据或当前观测缺失，保持未核验状态。
    case unverified(RestoreContainerUnverifiedReason)
    /// 命中保护规则、路径非法、身份漂移或容器不可用，明确拒绝。
    case rejected(RestoreContainerRejectionReason)
}

/// 独立「恢复容器验证」纯预检/注入契约校验器。
///
/// 安全边界说明：
/// 1. **纯预检/注入契约**：本阶段**不接入** `UndoExecutorActor` 执行放行，既有执行门禁与默认停用适配器保持不变；
/// 2. **历史原父身份硬约束**：未提供搬移前历史原父身份（`expectedParentIdentity`）时，即便当前位置存在同卷非零实体目录，
///    也必须返回 `.unverified(.missingHistoricalParentIdentity)`，绝不把现读身份补写成旧证据；
/// 3. **字节级路径身份与禁删归一化分离**：`HardcodedDenylist` 归一化仅用于安全策略判定，绝不用 NFC 归一化结果替代或改写原始 UTF-8 字节路径；
/// 4. **不减弱目标保护**：对原目标本身及真实父路径组合目标始终完整执行 `HardcodedDenylist.validateDeletable`。
public struct RestoreContainerValidator: Sendable {
    private static let slashByte: UInt8 = 0x2F
    private static let dotByte: UInt8 = 0x2E
    private static let nulByte: UInt8 = 0x00

    /// 按原始 UTF-8 字节校验是否为规范绝对非根路径（不做 NFC 转换）。
    public static func isRawByteCanonicalAbsolutePath(_ rawPath: String) -> Bool {
        let bytes = Array(rawPath.utf8)
        guard bytes.count >= 2,
              bytes.first == slashByte,
              bytes.last != slashByte,
              !bytes.contains(nulByte) else {
            return false
        }

        var segmentStart = 1
        var index = 1
        while index <= bytes.count {
            let atEnd = (index == bytes.count)
            if atEnd || bytes[index] == slashByte {
                let length = index - segmentStart
                if length == 0 {
                    return false
                }
                if length == 1 && bytes[segmentStart] == dotByte {
                    return false
                }
                if length == 2 && bytes[segmentStart] == dotByte && bytes[segmentStart + 1] == dotByte {
                    return false
                }
                segmentStart = index + 1
            }
            index += 1
        }
        return true
    }

    /// 按原始 UTF-8 字节拆分规范绝对路径，原样保留字节序列（绝不做 NFC 转换）。
    public static func splitRawCanonicalPath(_ rawPath: String) -> (parentPath: String, entryName: String)? {
        guard isRawByteCanonicalAbsolutePath(rawPath) else {
            return nil
        }
        guard let lastSlash = rawPath.utf8.lastIndex(of: slashByte) else {
            return nil
        }
        let parentPath: String
        if lastSlash == rawPath.utf8.startIndex {
            parentPath = "/"
        } else {
            parentPath = String(rawPath[..<lastSlash])
        }
        let entryStart = rawPath.utf8.index(after: lastSlash)
        let entryName = String(rawPath[entryStart...])
        return (parentPath: parentPath, entryName: entryName)
    }

    /// 严格按 UTF-8 字节校验真实父路径是否与原父路径可信一致。
    ///
    /// 除原始 UTF-8 字节完全相等外，仅放行 macOS 标准系统单向映射（`/var` → `/private/var`、`/tmp` → `/private/tmp`）；
    /// NFD 与 NFC 字节不同或任何其他重定向一律返回 `false`。
    public static func isTrustedResolvedParent(originalParentPath: String, resolvedParentPath: String) -> Bool {
        if originalParentPath.utf8.elementsEqual(resolvedParentPath.utf8) {
            return true
        }
        let systemPrefixes = ["/var", "/tmp"]
        for prefix in systemPrefixes {
            if originalParentPath.utf8.elementsEqual(prefix.utf8)
                || originalParentPath.utf8.starts(with: (prefix + "/").utf8) {
                let expectedMapped = "/private" + originalParentPath
                if resolvedParentPath.utf8.elementsEqual(expectedMapped.utf8) {
                    return true
                }
            }
        }
        return false
    }

    /// 执行独立「恢复容器验证」纯预检（不抛出业务放行许可、不触碰磁盘、不改写原始路径）。
    public static func validate(
        manifestItem: OperationManifestItem,
        expectedParentIdentity: FileIdentity?,
        observation: RestoreContainerObservation,
        denylist: HardcodedDenylist
    ) -> RestoreContainerValidationResult {
        let rawOriginalPath = manifestItem.canonicalPath
        let isDirectory = (manifestItem.fileType == .directory)

        // 1. 校验 Denylist 主目录配置与原始 UTF-8 字节规范路径（不做 NFC 改写）
        guard denylist.hasValidHomeDirectory else {
            return .rejected(.invalidOriginalPath(reason: "Denylist 主目录配置无效，已触发 Fail-Closed 关闸"))
        }
        guard let split = splitRawCanonicalPath(rawOriginalPath) else {
            return .rejected(.invalidOriginalPath(reason: "原路径非法或不是原始 UTF-8 字节级规范绝对路径"))
        }

        // 2. 对原目标本身继续完整执行 HardcodedDenylist 保护（策略归一化仅用于判定，绝不替换 rawOriginalPath）
        do {
            try denylist.validateDeletable(path: rawOriginalPath, isDirectory: isDirectory)
        } catch let SpaceGuardError.denylistBlocked(path, matchedRule) {
            return .rejected(.targetBlockedByDenylist(path: path, matchedRule: matchedRule))
        } catch let SpaceGuardError.invalidPath(_, reason) {
            return .rejected(.invalidOriginalPath(reason: reason))
        } catch {
            return .rejected(.invalidOriginalPath(reason: "原目标禁删校验失败"))
        }

        // 3. 禁止将系统根目录 `/` 直接作为恢复容器
        if split.parentPath == "/" {
            return .rejected(.rootContainerForbidden)
        }

        // 4. 若观测到真实父路径，先做字节规范性与组合目标 Denylist 复核
        if let rawCandidateParent = observation.resolvedParentPath {
            guard isRawByteCanonicalAbsolutePath(rawCandidateParent) else {
                return .rejected(.invalidResolvedParentPath)
            }
            let candidateTarget = rawCandidateParent + "/" + split.entryName
            do {
                try denylist.validateDeletable(
                    path: rawOriginalPath,
                    resolvedPath: candidateTarget,
                    isDirectory: isDirectory
                )
            } catch let SpaceGuardError.denylistBlocked(path, matchedRule) {
                return .rejected(.resolvedTargetBlockedByDenylist(path: path, matchedRule: matchedRule))
            } catch {
                return .rejected(.invalidResolvedParentPath)
            }
        }

        // 5. 检查当前容器实体状态与目标占用确定性冲突
        guard observation.parentExists else {
            return .rejected(.parentMissing)
        }
        guard observation.parentFileType == .directory else {
            return .rejected(.parentNotDirectory(observed: observation.parentFileType))
        }
        if observation.destinationAvailability == .occupied {
            return .rejected(.destinationOccupied)
        }

        // 6. 检查目标与搬移前历史原父身份绑定（绝不将现读父身份补写成旧证据）
        guard manifestItem.identity.isConfirmed else {
            return .unverified(.unconfirmedTargetIdentity)
        }
        guard let historicalParentIdentity = expectedParentIdentity,
              historicalParentIdentity.isConfirmed else {
            return .unverified(.missingHistoricalParentIdentity)
        }
        guard historicalParentIdentity.volumeID == manifestItem.identity.volumeID,
              historicalParentIdentity != manifestItem.identity else {
            return .rejected(.inconsistentHistoricalParentIdentity)
        }

        // 7. 检查当前父观测完整性与目标占用状态是否确定
        guard let rawResolvedParent = observation.resolvedParentPath,
              let observedParentIdentity = observation.parentIdentity,
              observedParentIdentity.isConfirmed else {
            return .unverified(.unknownParentObservation)
        }
        if case let .indeterminate(errnoCode) = observation.destinationAvailability {
            return .unverified(.indeterminateDestination(errnoCode: errnoCode))
        }

        // 8. 严格按 UTF-8 字节校验真实父路径可信一致，并核对历史原父卷与节点身份
        guard isTrustedResolvedParent(
            originalParentPath: split.parentPath,
            resolvedParentPath: rawResolvedParent
        ) else {
            return .rejected(.untrustedParentRedirection)
        }
        guard observedParentIdentity.volumeID == historicalParentIdentity.volumeID else {
            return .rejected(
                .parentVolumeMismatch(
                    expected: historicalParentIdentity.volumeID,
                    observed: observedParentIdentity.volumeID
                )
            )
        }
        guard observedParentIdentity.fileID == historicalParentIdentity.fileID else {
            return .rejected(
                .parentIdentityMismatch(
                    expected: historicalParentIdentity,
                    observed: observedParentIdentity
                )
            )
        }

        // 9. 校验原父目录可写可遍历
        guard observation.parentIsWritable else {
            return .rejected(.parentNotWritable(errnoCode: observation.parentAccessErrno))
        }

        let rawResolvedTargetPath = rawResolvedParent + "/" + split.entryName
        return .verified(
            VerifiedRestoreContainer(
                rawOriginalPath: rawOriginalPath,
                rawParentPath: split.parentPath,
                rawResolvedParentPath: rawResolvedParent,
                rawEntryName: split.entryName,
                rawResolvedTargetPath: rawResolvedTargetPath,
                verifiedParentIdentity: observedParentIdentity,
                expectedVolumeID: manifestItem.identity.volumeID
            )
        )
    }
}
