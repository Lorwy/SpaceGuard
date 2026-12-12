import Darwin
import Foundation
import SpaceGuardCore

/// 还原目标路径当前占用状态观测结果。
///
/// 仅当底层 `lstat` 明确返回 `ENOENT` 时才可记为 `.absent`；
/// 其他任何错误（如权限拒绝、目录循环、`ENOTDIR` 或状态未知）一律归为 `.indeterminate` 并按 Fail-Closed 拒绝还原。
public enum RestoreDestinationAvailability: Sendable, Hashable {
    /// 已明确确认目标路径不存在（无普通文件、目录、符号链接或悬空符号链接）。
    case absent
    /// 目标路径当前已存在条目（禁止覆盖）。
    case occupied
    /// 无法确认目标路径不存在（Fail-Closed 拒绝）。
    case indeterminate(errnoCode: Int32?)
}

/// 还原目标与其原父容器的纯只读观测快照。
///
/// 本快照不触发任何目录创建或写入操作，仅用于验证「原父存在、为实体目录、已确认身份、原卷一致、路径可信且可写」。
public struct RestoreContainerObservation: Sendable, Hashable {
    /// 目标路径占用状态。
    public let destinationAvailability: RestoreDestinationAvailability
    /// 原父目录是否真实存在。
    public let parentExists: Bool
    /// 原父目录的 `lstat` 条目类型（必须为 `.directory`，符号链接或普通文件一律拒绝）。
    public let parentFileType: FileEntryType?
    /// 原父目录经 `realpath` 解析后的真实路径（解析失败必须为 `nil`，绝不回退为原路径）。
    public let resolvedParentPath: String?
    /// 原父目录的底层文件系统身份（必须非零已确认，且 `volumeID` 与原清单条目一致）。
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

    /// 构造默认 Fail-Closed 的未知父容器观测（用于未覆写观测方法的旧版测试替身或读取失败路径）。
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

/// 经原目标禁删门禁与路径规范化校验后解析出的期望恢复目的地。
public struct ExpectedRestoreDestination: Sendable, Hashable {
    /// 期望还原的原规范化绝对路径。
    public let originalPath: String
    /// 期望的既有原父目录绝对路径。
    public let originalParentPath: String
    /// 期望的末端条目名称。
    public let originalEntryName: String
    /// 原清单记录的期望卷标识。
    public let expectedVolumeID: UInt64
    /// 原目标是否为目录。
    public let isDirectory: Bool

    /// 创建期望恢复目的地描述。
    public init(
        originalPath: String,
        originalParentPath: String,
        originalEntryName: String,
        expectedVolumeID: UInt64,
        isDirectory: Bool
    ) {
        self.originalPath = originalPath
        self.originalParentPath = originalParentPath
        self.originalEntryName = originalEntryName
        self.expectedVolumeID = expectedVolumeID
        self.isDirectory = isDirectory
    }
}

/// 已通过独立「恢复容器验证」的只读核验证据。
///
/// 仅证明在采样时刻原目标未命中禁删规则、目标位置明确为空，且原父容器真实存在、可信、同卷并可写；
/// 不构成真实文件系统原子还原许可。
public struct VerifiedRestoreContainer: Sendable, Hashable {
    /// 原规范化绝对路径。
    public let originalPath: String
    /// 原父目录绝对路径。
    public let originalParentPath: String
    /// 经解析并校验可信后的真实父目录绝对路径。
    public let resolvedParentPath: String
    /// 原末端条目名称。
    public let originalEntryName: String
    /// 组合真实父目录与原末端条目名后的目标绝对路径。
    public let resolvedTargetPath: String
    /// 已确认的真实父目录底层身份。
    public let parentIdentity: FileIdentity
    /// 核验一致的卷标识。
    public let expectedVolumeID: UInt64

    /// 创建恢复容器核验证据。
    public init(
        originalPath: String,
        originalParentPath: String,
        resolvedParentPath: String,
        originalEntryName: String,
        resolvedTargetPath: String,
        parentIdentity: FileIdentity,
        expectedVolumeID: UInt64
    ) {
        self.originalPath = originalPath
        self.originalParentPath = originalParentPath
        self.resolvedParentPath = resolvedParentPath
        self.originalEntryName = originalEntryName
        self.resolvedTargetPath = resolvedTargetPath
        self.parentIdentity = parentIdentity
        self.expectedVolumeID = expectedVolumeID
    }
}

/// 独立「恢复容器验证」契约校验器。
///
/// 与待删除对象的 `HardcodedDenylist.validateDeletable` 职责严格分离：
/// 1. 对**原目标本身**继续完整执行 `HardcodedDenylist.validateDeletable`，绝不减弱任何目标保护；
/// 2. 对**原父目录**不再误套“不可删除规则”（从而允许如 `/Applications/Demo.app`、`~/Applications/Demo.app` 等合法目标撤销），
///    而是独立验证原父容器真实存在、为非符号链接实体目录、路径解析可信、身份已确认、同卷一致、目标无冲突且父目录可写；
/// 3. 全程纯只读计算，绝不创建目录、绝不执行移动或启用生产适配器。
public struct RestoreContainerValidator: Sendable {
    /// 将已规范化的绝对路径拆分为 `(parentPath, entryName)`。
    ///
    /// 拒绝非绝对路径、根目录 `/`、以 `/` 结尾的路径、包含 `\0` 的路径，以及空/`.`/`..`/含 `/` 的条目名。
    public static func splitCanonicalPath(_ canonicalPath: String) -> (parentPath: String, entryName: String)? {
        guard canonicalPath.hasPrefix("/"),
              canonicalPath != "/",
              !canonicalPath.hasSuffix("/"),
              !canonicalPath.contains("\0") else {
            return nil
        }
        guard let lastSlash = canonicalPath.lastIndex(of: "/") else {
            return nil
        }
        let entryName = String(canonicalPath[canonicalPath.index(after: lastSlash)...])
        guard !entryName.isEmpty,
              entryName != ".",
              entryName != "..",
              !entryName.contains("/"),
              !entryName.contains("\0") else {
            return nil
        }
        let parentPath: String
        if lastSlash == canonicalPath.startIndex {
            parentPath = "/"
        } else {
            parentPath = String(canonicalPath[..<lastSlash])
        }
        return (parentPath: parentPath, entryName: entryName)
    }

    /// 校验解析后的真实父目录路径是否与期望原父目录可信一致。
    ///
    /// 除精确相等外，仅放行 macOS 标准系统单向符号链接前缀（`/var -> /private/var`、`/tmp -> /private/tmp`）；
    /// 其余任何祖先符号链接重定向一律拒绝。
    public static func isTrustedResolvedParent(originalParentPath: String, resolvedParentPath: String) -> Bool {
        if originalParentPath == resolvedParentPath {
            return true
        }
        let systemPrefixes = ["/var", "/tmp"]
        for prefix in systemPrefixes {
            if originalParentPath == prefix || originalParentPath.hasPrefix(prefix + "/") {
                if resolvedParentPath == "/private" + originalParentPath {
                    return true
                }
            }
        }
        return false
    }

    /// 对原目标执行完整禁删护栏校验、规范路径拆分与原卷身份确认，返回期望恢复目的地。
    public static func parseAndValidateTarget(
        manifestItem: OperationManifestItem,
        denylist: HardcodedDenylist
    ) throws -> ExpectedRestoreDestination {
        let isDirectory = (manifestItem.fileType == .directory)

        // 1. 原目标继续执行完整禁删护栏（绝不减弱 /Applications、~/Applications、/System、~/.ssh 等目标保护）
        try denylist.validateDeletable(path: manifestItem.canonicalPath, isDirectory: isDirectory)

        // 2. 校验原路径已严格规范化
        guard let normalizedOriginal = denylist.normalizePath(manifestItem.canonicalPath),
              manifestItem.canonicalPath.precomposedStringWithCanonicalMapping == normalizedOriginal,
              normalizedOriginal != "/" else {
            throw SpaceGuardError.invalidPath(
                path: manifestItem.canonicalPath,
                reason: "原路径未规范化或非法，拒绝恢复容器校验"
            )
        }

        // 3. 拆分原父路径与原条目名称
        guard let split = splitCanonicalPath(normalizedOriginal) else {
            throw SpaceGuardError.invalidPath(
                path: manifestItem.canonicalPath,
                reason: "无法安全拆分原父目录与条目名称，拒绝恢复容器校验"
            )
        }

        // 4. 拒绝系统根目录 `/` 直接作为恢复容器
        guard split.parentPath != "/" else {
            throw SpaceGuardError.denylistBlocked(path: "/", matchedRule: "/")
        }

        // 5. 原清单对象身份必须已确认（原卷已知）
        guard manifestItem.identity.isConfirmed else {
            throw SpaceGuardError.toctouMismatch(
                path: manifestItem.canonicalPath,
                reason: "原清单条目缺少已确认的卷或文件节点身份，无法核验原卷"
            )
        }

        return ExpectedRestoreDestination(
            originalPath: normalizedOriginal,
            originalParentPath: split.parentPath,
            originalEntryName: split.entryName,
            expectedVolumeID: manifestItem.identity.volumeID,
            isDirectory: isDirectory
        )
    }

    /// 基于只读容器观测结果执行完整「恢复容器验证」。
    public static func validate(
        manifestItem: OperationManifestItem,
        trashPath: String,
        observation: RestoreContainerObservation,
        denylist: HardcodedDenylist
    ) throws -> VerifiedRestoreContainer {
        let expected = try parseAndValidateTarget(manifestItem: manifestItem, denylist: denylist)

        // 1. 若观测到真实父路径，先行组合目标路径并复核 Denylist，确保重定向至敏感子树时显式以 denylistBlocked 阻断
        if let candidateParent = observation.resolvedParentPath {
            guard let normalizedCandidateParent = denylist.normalizePath(candidateParent),
                  candidateParent.precomposedStringWithCanonicalMapping == normalizedCandidateParent,
                  normalizedCandidateParent != "/" else {
                throw SpaceGuardError.restoreConflict(
                    originalPath: expected.originalPath,
                    trashPath: trashPath
                )
            }
            let candidateTarget = normalizedCandidateParent + "/" + expected.originalEntryName
            try denylist.validateDeletable(
                path: expected.originalPath,
                resolvedPath: candidateTarget,
                isDirectory: expected.isDirectory
            )
        }

        // 2. 校验原父目录真实存在且为实体目录（非符号链接）
        guard observation.parentExists, observation.parentFileType == .directory else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        // 3. 校验真实父路径已规范确认且不为 `/`
        guard let rawResolvedParent = observation.resolvedParentPath,
              let normalizedResolvedParent = denylist.normalizePath(rawResolvedParent),
              rawResolvedParent.precomposedStringWithCanonicalMapping == normalizedResolvedParent,
              normalizedResolvedParent != "/" else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        // 4. 校验父目录底层身份已确认（volumeID != 0 && fileID != 0）
        guard let parentIdentity = observation.parentIdentity, parentIdentity.isConfirmed else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        // 5. 再次对组合后的真实目标路径执行完整 Denylist 保护校验
        let resolvedTargetPath = normalizedResolvedParent + "/" + expected.originalEntryName
        try denylist.validateDeletable(
            path: expected.originalPath,
            resolvedPath: resolvedTargetPath,
            isDirectory: expected.isDirectory
        )

        // 6. 校验原父路径可信一致（防祖先符号链接重定向）与原卷一致
        guard isTrustedResolvedParent(
            originalParentPath: expected.originalParentPath,
            resolvedParentPath: normalizedResolvedParent
        ) else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        guard parentIdentity.volumeID == expected.expectedVolumeID else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        // 7. 校验目标路径当前明确不存在（拒绝覆盖或状态不明）
        guard observation.destinationAvailability == .absent else {
            throw SpaceGuardError.restoreConflict(
                originalPath: expected.originalPath,
                trashPath: trashPath
            )
        }

        // 8. 校验原父目录可写可遍历
        guard observation.parentIsWritable else {
            throw SpaceGuardError.permissionDenied(
                path: expected.originalParentPath,
                errnoCode: observation.parentAccessErrno ?? EACCES
            )
        }

        return VerifiedRestoreContainer(
            originalPath: expected.originalPath,
            originalParentPath: expected.originalParentPath,
            resolvedParentPath: normalizedResolvedParent,
            originalEntryName: expected.originalEntryName,
            resolvedTargetPath: resolvedTargetPath,
            parentIdentity: parentIdentity,
            expectedVolumeID: expected.expectedVolumeID
        )
    }
}
