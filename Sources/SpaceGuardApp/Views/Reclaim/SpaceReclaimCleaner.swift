import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 直属文件密集大目录的安全清理策略。
enum HeavyDirectoryCleanMode: Sendable, Equatable {
    /// 始终仅将该目录冻结清单中已确认的普通文件逐项移入废纸篓，目录本身、子目录及任何扫描后新增文件完好保留
    case directFilesOnly
}

/// 精确标识一次实际移入废纸篓的文件实例（规范化路径 + 物理 FileIdentity 复合键），
/// 防止同一物理 inode 的另一硬链接路径被误判为已移走。
struct MovedFileRecord: Hashable, Sendable {
    let canonicalPath: String
    let identity: FileIdentity
}

/// 选中清理项去重后的有效范围（由统一执行规划 `SpaceReclaimExecutionPlan` 派生，保证预览大小汇总与实际执行 100% 一致）。
struct SpaceReclaimDeduplicatedSelection: Sendable, Equatable {
    let reclaimItems: [ReclaimCandidateItem]
    let largeFiles: [LargeFileItem]
    let heavyDirectories: [FileHeavyDirectoryItem]
    /// 去重后预计移入废纸篓的合计物理字节数（按物理 `FileIdentity` 去重，硬链接与重叠目录均不重复计费）
    let estimatedTrashBytes: Int64
    /// 计划实际移入废纸篓的去重路径总数
    let plannedFilePathCount: Int
    /// 因已被其他已勾选条目覆盖而自动去重的重复条目/重叠冻结路径数
    let omittedDuplicateCount: Int

    var effectiveItemCount: Int {
        reclaimItems.count + largeFiles.count + heavyDirectories.count
    }

    init(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem],
        estimatedTrashBytes: Int64,
        plannedFilePathCount: Int = 0,
        omittedDuplicateCount: Int
    ) {
        self.reclaimItems = reclaimItems
        self.largeFiles = largeFiles
        self.heavyDirectories = heavyDirectories
        self.estimatedTrashBytes = estimatedTrashBytes
        self.plannedFilePathCount = plannedFilePathCount
        self.omittedDuplicateCount = omittedDuplicateCount
    }
}

/// 统一的全局清理执行规划（预览与实际执行严格共用同一份去重后的逐路径计划，彻底消除分类目录与重叠大目录重复计账/重复移动）。
struct SpaceReclaimExecutionPlan: Sendable, Equatable {
    enum Step: Sendable, Equatable {
        case directoryEntries(
            id: String,
            directoryPath: String,
            directoryIdentity: FileIdentity,
            title: LocalizedMessage,
            plannedEntries: [DirectFileSnapshot],
            requireDirectChildrenOnly: Bool,
            hadIncompleteCapture: Bool
        )
        case regularFile(
            id: String,
            path: String,
            displayNameMessage: LocalizedMessage,
            identity: FileIdentity,
            logicalBytes: Int64?,
            modifiedStamp: FileModificationStamp?,
            modifiedAt: Date?,
            allocatedBytes: Int64
        )
    }

    let selection: SpaceReclaimDeduplicatedSelection
    let steps: [Step]
}

/// 单条「空间释放」清理结果的精确状态（严格区分全部成功、部分成功、取消未执行与失败）。
enum SpaceReclaimOutcomeStatus: Sendable, Equatable {
    case succeeded
    case partialSuccess(movedCount: Int, skippedOrFailedCount: Int)
    case cancelled
    case failed
}

/// 单条「空间释放」清理结果（附带实际成功移走的文件「路径 + 身份」复合记录，供 UI 精确同步，绝不误隐藏未移走的硬链接或失败项）。
struct SpaceReclaimRemovalOutcome: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let displayNameMessage: LocalizedMessage
    let bytes: Int64
    let status: SpaceReclaimOutcomeStatus
    let message: LocalizedMessage
    /// 本条执行中实际成功移入废纸篓的「规范化路径 + 物理身份」复合记录集合
    let movedFiles: Set<MovedFileRecord>
    /// 本条执行中实际成功移入废纸篓的物理文件身份集合（仅用于统计/兼容，不可单独作为路径已移除判定）
    let movedFileIdentities: Set<FileIdentity>
    /// 本条执行中各实际移走物理 `FileIdentity` 对应的真实物理占用字节数（用于跨步骤按物理身份全局去重汇总，避免硬链接重复计费）
    let movedPhysicalBytesByIdentity: [FileIdentity: Int64]
    /// 若本条成功将整个分类目录移入废纸篓，记录该目录的规范化真实路径
    let removedDirectoryPath: String?

    /// 仅当该条目中全部预期文件均成功移入废纸篓时为 `true`；部分成功不再伪装为全部成功。
    var succeeded: Bool {
        status == .succeeded
    }

    var isPartialSuccess: Bool {
        if case .partialSuccess = status { return true }
        return false
    }

    var isCancelled: Bool {
        status == .cancelled
    }

    var isFailed: Bool {
        status == .failed
    }

    init(
        id: String,
        path: String,
        displayNameMessage: LocalizedMessage,
        bytes: Int64,
        status: SpaceReclaimOutcomeStatus,
        message: LocalizedMessage,
        movedFiles: Set<MovedFileRecord> = [],
        movedFileIdentities: Set<FileIdentity> = [],
        movedPhysicalBytesByIdentity: [FileIdentity: Int64] = [:],
        removedDirectoryPath: String? = nil
    ) {
        self.id = id
        self.path = path
        self.displayNameMessage = displayNameMessage
        self.bytes = bytes
        self.status = status
        self.message = message
        self.movedFiles = movedFiles
        let resolvedIdentities = movedFileIdentities.isEmpty
            ? Set(movedFiles.map(\.identity))
            : movedFileIdentities
        self.movedFileIdentities = resolvedIdentities
        if !movedPhysicalBytesByIdentity.isEmpty {
            self.movedPhysicalBytesByIdentity = movedPhysicalBytesByIdentity
        } else if resolvedIdentities.count == 1, let onlyID = resolvedIdentities.first, bytes > 0 {
            self.movedPhysicalBytesByIdentity = [onlyID: bytes]
        } else {
            self.movedPhysicalBytesByIdentity = [:]
        }
        self.removedDirectoryPath = removedDirectoryPath
    }

    init(
        id: String,
        path: String,
        displayNameMessage: LocalizedMessage,
        bytes: Int64,
        succeeded: Bool,
        message: LocalizedMessage,
        movedFiles: Set<MovedFileRecord> = [],
        movedFileIdentities: Set<FileIdentity> = [],
        movedPhysicalBytesByIdentity: [FileIdentity: Int64] = [:],
        removedDirectoryPath: String? = nil
    ) {
        self.init(
            id: id,
            path: path,
            displayNameMessage: displayNameMessage,
            bytes: bytes,
            status: succeeded ? .succeeded : .failed,
            message: message,
            movedFiles: movedFiles,
            movedFileIdentities: movedFileIdentities,
            movedPhysicalBytesByIdentity: movedPhysicalBytesByIdentity,
            removedDirectoryPath: removedDirectoryPath
        )
    }
}

/// 一次「空间释放」批量清理执行汇总报告。
struct SpaceReclaimRemovalReport: Sendable, Equatable {
    let results: [SpaceReclaimRemovalOutcome]
    let finishedAt: Date

    var movedCount: Int { results.filter(\.succeeded).count }
    var partialCount: Int { results.filter(\.isPartialSuccess).count }
    var cancelledCount: Int { results.filter(\.isCancelled).count }
    var failedCount: Int { results.filter(\.isFailed).count }

    /// 仅当全部选中条目均完全成功（无失败、无部分成功、无取消）时为 `true`。
    var isAllSucceeded: Bool {
        failedCount == 0 && partialCount == 0 && cancelledCount == 0
    }

    /// 本次实际移入系统废纸篓的物理占用合计（跨步骤按物理 `FileIdentity` 全局去重，硬链接绝不重复计费；
    /// 物理占用也不等同于清倒废纸篓前立即可用的磁盘释放量）。
    var movedToTrashBytes: Int64 {
        var bytesByIdentity: [FileIdentity: Int64] = [:]
        var unkeyedTotal: Int64 = 0

        for item in results where item.succeeded || item.isPartialSuccess {
            if !item.movedPhysicalBytesByIdentity.isEmpty {
                for (identity, size) in item.movedPhysicalBytesByIdentity where size > 0 {
                    bytesByIdentity[identity] = max(bytesByIdentity[identity] ?? 0, size)
                }
            } else if item.bytes > 0 {
                let (next, overflow) = unkeyedTotal.addingReportingOverflow(item.bytes)
                unkeyedTotal = overflow ? Int64.max : next
            }
        }

        var total = unkeyedTotal
        for size in bytesByIdentity.values where size > 0 {
            let (next, overflow) = total.addingReportingOverflow(size)
            total = overflow ? Int64.max : next
        }
        return total
    }

    /// 兼容既有属性名，语义等同于 `movedToTrashBytes`。
    var cleanedBytes: Int64 { movedToTrashBytes }

    /// 精确判断指定「路径 + 物理身份」的文件是否在本次清理中实际被移入废纸篓：
    /// 必须同时匹配规范化路径与 `FileIdentity`，绝不因为硬链接共享同一 `FileIdentity` 而将另一未移动路径误标为已移除。
    func didRemove(
        filePath: String,
        identity: FileIdentity,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) -> Bool {
        let normalizedTarget = Self.normalizeComparablePath(filePath, denylist: denylist)
        let targetKey = MovedFileRecord(canonicalPath: normalizedTarget, identity: identity)
        for outcome in results where outcome.succeeded || outcome.isPartialSuccess {
            if !outcome.movedFiles.isEmpty {
                if outcome.movedFiles.contains(targetKey) {
                    return true
                }
                // 同时兼容调用方在合成测试中未规范化 `/tmp` -> `/private/tmp` 前缀的场景
                if outcome.movedFiles.contains(where: {
                    $0.identity == identity
                        && Self.normalizeComparablePath($0.canonicalPath, denylist: denylist) == normalizedTarget
                }) {
                    return true
                }
            } else if outcome.succeeded {
                let normalizedOutcomePath = Self.normalizeComparablePath(outcome.path, denylist: denylist)
                if normalizedOutcomePath == normalizedTarget,
                   (outcome.movedFileIdentities.isEmpty || outcome.movedFileIdentities.contains(identity)) {
                    return true
                }
            }

            if outcome.succeeded, let removedDir = outcome.removedDirectoryPath {
                let normalizedDir = Self.normalizeComparablePath(removedDir, denylist: denylist)
                let prefix = normalizedDir == "/" ? "/" : normalizedDir + "/"
                if normalizedTarget == normalizedDir || normalizedTarget.hasPrefix(prefix) {
                    return true
                }
            }
        }
        return false
    }

    /// 精确判断某个大文件是否在本次清理中实际被移入废纸篓。
    func didRemove(largeFile: LargeFileItem, denylist: HardcodedDenylist = HardcodedDenylist()) -> Bool {
        didRemove(filePath: largeFile.path, identity: largeFile.identity, denylist: denylist)
    }

    /// 只建立一次已移动路径索引，避免未选中的每个文件都线性搜索完整移动清单。
    func removalLookup(denylist: HardcodedDenylist) -> (String, FileIdentity) -> Bool {
        var records = Set<MovedFileRecord>()
        var legacy: [SpaceReclaimRemovalOutcome] = []
        for result in results where result.succeeded || result.isPartialSuccess {
            for record in result.movedFiles {
                records.insert(MovedFileRecord(
                    canonicalPath: Self.normalizeComparablePath(record.canonicalPath, denylist: denylist),
                    identity: record.identity
                ))
            }
            if result.movedFiles.isEmpty || result.removedDirectoryPath != nil { legacy.append(result) }
        }
        let fallback = Self(results: legacy, finishedAt: finishedAt)
        return { path, identity in
            let key = MovedFileRecord(canonicalPath: Self.normalizeComparablePath(path, denylist: denylist), identity: identity)
            return records.contains(key) || (!legacy.isEmpty && fallback.didRemove(filePath: path, identity: identity, denylist: denylist))
        }
    }

    private static func normalizeComparablePath(_ path: String, denylist: HardcodedDenylist) -> String {
        let normalized = denylist.normalizePath(path) ?? path
        if normalized == "/tmp" || normalized.hasPrefix("/tmp/") {
            return "/private" + normalized
        }
        if normalized == "/var" || normalized.hasPrefix("/var/") {
            return "/private" + normalized
        }
        if normalized == "/etc" || normalized.hasPrefix("/etc/") {
            return "/private" + normalized
        }
        return normalized
    }
}

/// 「空间释放」安全清理执行器：
/// - 每一项执行前均通过 `SafeTrashPathVerifier` 复核词法路径、内核真实父路径（防父目录符号链接逃逸）、`HardcodedDenylist`、`fstatat(AT_SYMLINK_NOFOLLOW)`、非云占位、`(volumeID, fileID)` 物理身份以及普通文件逻辑长度与高精度修改时间；
/// - 统一移入系统废纸篓（可在系统废纸篓中找回）；
/// - 对可变分类目录与「直属文件密集大目录」均严格按扫描确认时冻结的文件清单逐项验证后移入废纸篓，绝不整目录移动带走扫描后新增文件；
/// - 严格区分全部成功、部分成功、取消未执行与失败状态。
struct SpaceReclaimCleaner: Sendable {
    let homeDirectory: URL
    let denylist: HardcodedDenylist
    var checkpoint: @Sendable () -> Void = {}
    var progress: @Sendable (Int) -> Void = { _ in }
    let trashMover: any AppTrashMoving

    private static let protectedUserFolderNames: Set<String> = [
        "desktop",
        "downloads",
        "documents",
        "movies",
        "music",
        "pictures",
        "public",
        "applications",
        "library"
    ]

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        denylist: HardcodedDenylist? = nil,
        trashMover: any AppTrashMoving = SystemAppTrashMover()
    ) {
        let canonicalHome = Self.canonicalizeURL(homeDirectory)
        self.homeDirectory = canonicalHome
        self.denylist = denylist ?? HardcodedDenylist(homeDirectory: canonicalHome.path)
        self.trashMover = trashMover
    }

    /// 判断路径是否为不可整目录移走的 macOS 标准用户顶层容器（如 `~/Downloads`、`~/Desktop`）。
    static func isProtectedContainerFolder(
        path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let canonicalHome = Self.canonicalizeURL(homeDirectory).path.lowercased()
        let canonicalTarget = Self.canonicalizePath(path).lowercased()
        if canonicalTarget == canonicalHome {
            return true
        }
        let prefix = canonicalHome + "/"
        guard canonicalTarget.hasPrefix(prefix) else { return false }
        let remainder = String(canonicalTarget.dropFirst(prefix.count))
        guard !remainder.contains("/") else { return false }
        return protectedUserFolderNames.contains(remainder)
    }

    /// 返回给定直属文件密集目录采用的安全清理策略（统一仅按冻结清单逐项移走直属普通文件）。
    func cleanMode(for item: FileHeavyDirectoryItem) -> HeavyDirectoryCleanMode {
        _ = item
        return .directFilesOnly
    }

    /// 构建统一的全局逐冻结路径执行规划：
    /// - 每条实际移动路径全局仅规划并执行一次，彻底消除分类目录与内部/嵌套大目录重复执行；
    /// - 物理字节按物理 `FileIdentity` 去重计费，避免重叠目录或硬链接重复计数；
    /// - 预览摘要（`deduplicatedSelection`）与实际清理（`remove`）严格共用同一规划。
    func buildExecutionPlan(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimExecutionPlan {
        var uniqueReclaim: [ReclaimCandidateItem] = []
        var uniqueHeavyDirs: [FileHeavyDirectoryItem] = []
        var uniqueLargeFiles: [LargeFileItem] = []
        var steps: [SpaceReclaimExecutionPlan.Step] = []

        var seenEmptyDirectoryPaths = Set<String>()
        var plannedFilePaths = Set<String>()
        var countedPhysicalIdentities = Set<FileIdentity>()
        var totalPhysicalBytes: Int64 = 0
        var omitted = 0

        func addPhysicalBytes(_ value: Int64, identity: FileIdentity) {
            guard value > 0, countedPhysicalIdentities.insert(identity).inserted else { return }
            let (next, overflow) = totalPhysicalBytes.addingReportingOverflow(value)
            totalPhysicalBytes = overflow ? Int64.max : next
        }

        func planFrozenEntries(_ entries: [DirectFileSnapshot]) -> (planned: [DirectFileSnapshot], skippedDuplicates: Int) {
            var planned: [DirectFileSnapshot] = []
            planned.reserveCapacity(entries.count)
            var skipped = 0
            for entry in entries {
                let normPath = normalizedPlanPath(entry.path)
                guard plannedFilePaths.insert(normPath).inserted else {
                    skipped += 1
                    continue
                }
                planned.append(entry)
                addPhysicalBytes(entry.allocatedBytes, identity: entry.identity)
            }
            return (planned, skipped)
        }

        for item in reclaimItems {
            let normPath = normalizedPlanPath(item.path)
            if item.isDirectory {
                if let frozen = item.frozenEntries, !frozen.isEmpty {
                    let (plannedEntries, skippedEntries) = planFrozenEntries(frozen)
                    if plannedEntries.isEmpty {
                        // 该分类目录的所有冻结文件均已被先选条目覆盖，整项去重省略
                        omitted += 1
                        continue
                    }
                    omitted += skippedEntries
                    uniqueReclaim.append(item)
                    steps.append(
                        .directoryEntries(
                            id: item.id,
                            directoryPath: item.path,
                            directoryIdentity: item.identity,
                            title: item.displayNameMessage,
                            plannedEntries: plannedEntries,
                            requireDirectChildrenOnly: false,
                            hadIncompleteCapture: !item.isMeasurementComplete
                        )
                    )
                } else {
                    guard seenEmptyDirectoryPaths.insert(normPath).inserted else {
                        omitted += 1
                        continue
                    }
                    // 未冻结或为空的目录保留进执行步骤，由执行阶段显式报 reclaim.error.unfrozen_manifest，绝不静默跳过或整目录移动
                    uniqueReclaim.append(item)
                    steps.append(
                        .directoryEntries(
                            id: item.id,
                            directoryPath: item.path,
                            directoryIdentity: item.identity,
                            title: item.displayNameMessage,
                            plannedEntries: [],
                            requireDirectChildrenOnly: false,
                            hadIncompleteCapture: !item.isMeasurementComplete
                        )
                    )
                }
            } else {
                guard plannedFilePaths.insert(normPath).inserted else {
                    omitted += 1
                    continue
                }
                addPhysicalBytes(item.allocatedBytes, identity: item.identity)
                uniqueReclaim.append(item)
                steps.append(
                    .regularFile(
                        id: item.id,
                        path: item.path,
                        displayNameMessage: item.displayNameMessage,
                        identity: item.identity,
                        logicalBytes: item.logicalBytes,
                        modifiedStamp: item.modifiedStamp,
                        modifiedAt: item.modifiedAt,
                        allocatedBytes: item.allocatedBytes
                    )
                )
            }
        }

        for dir in heavyDirectories {
            let normDirPath = normalizedPlanPath(dir.path)
            if !dir.directFiles.isEmpty {
                let (plannedEntries, skippedEntries) = planFrozenEntries(dir.directFiles)
                if plannedEntries.isEmpty {
                    omitted += 1
                    continue
                }
                omitted += skippedEntries
                uniqueHeavyDirs.append(dir)
                steps.append(
                    .directoryEntries(
                        id: dir.id,
                        directoryPath: dir.path,
                        directoryIdentity: dir.identity,
                        title: .literal(dir.name),
                        plannedEntries: plannedEntries,
                        requireDirectChildrenOnly: true,
                        hadIncompleteCapture: dir.directFilesTruncated
                    )
                )
            } else {
                guard seenEmptyDirectoryPaths.insert(normDirPath).inserted else {
                    omitted += 1
                    continue
                }
                uniqueHeavyDirs.append(dir)
                steps.append(
                    .directoryEntries(
                        id: dir.id,
                        directoryPath: dir.path,
                        directoryIdentity: dir.identity,
                        title: .literal(dir.name),
                        plannedEntries: [],
                        requireDirectChildrenOnly: true,
                        hadIncompleteCapture: dir.directFilesTruncated
                    )
                )
            }
        }

        for file in largeFiles {
            let normFilePath = normalizedPlanPath(file.path)
            guard plannedFilePaths.insert(normFilePath).inserted else {
                omitted += 1
                continue
            }
            addPhysicalBytes(file.allocatedBytes, identity: file.identity)
            uniqueLargeFiles.append(file)
            steps.append(
                .regularFile(
                    id: file.id,
                    path: file.path,
                    displayNameMessage: .literal(file.name),
                    identity: file.identity,
                    logicalBytes: file.logicalBytes,
                    modifiedStamp: file.modifiedStamp,
                    modifiedAt: file.modifiedAt,
                    allocatedBytes: file.allocatedBytes
                )
            )
        }

        let selection = SpaceReclaimDeduplicatedSelection(
            reclaimItems: uniqueReclaim,
            largeFiles: uniqueLargeFiles,
            heavyDirectories: uniqueHeavyDirs,
            estimatedTrashBytes: totalPhysicalBytes,
            plannedFilePathCount: plannedFilePaths.count,
            omittedDuplicateCount: omitted
        )
        return SpaceReclaimExecutionPlan(selection: selection, steps: steps)
    }

    /// 对用户跨标签页勾选的分类项、大文件与大目录进行统一去重（直接派生自 `buildExecutionPlan`，保证预览与执行完全一致）。
    func deduplicatedSelection(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimDeduplicatedSelection {
        buildExecutionPlan(
            reclaimItems: reclaimItems,
            largeFiles: largeFiles,
            heavyDirectories: heavyDirectories
        ).selection
    }

    /// 批量清理所选分类项、大文件与直属文件密集大目录（与预览严格共用同一份全局逐路径规划，取消时单列未执行项）。
    func remove(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimRemovalReport {
        defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
        let plan = buildExecutionPlan(
            reclaimItems: reclaimItems,
            largeFiles: largeFiles,
            heavyDirectories: heavyDirectories
        )
        var outcomes: [SpaceReclaimRemovalOutcome] = []
        outcomes.reserveCapacity(plan.steps.count)
        let cancelMessage = LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")

        var completed = 0
        for step in plan.steps {
            checkpoint()
            switch step {
            case let .directoryEntries(id, directoryPath, directoryIdentity, title, plannedEntries, requireDirectChildrenOnly, hadIncompleteCapture):
                if Task.isCancelled {
                    outcomes.append(
                        SpaceReclaimRemovalOutcome(
                            id: id,
                            path: directoryPath,
                            displayNameMessage: title,
                            bytes: 0,
                            status: .cancelled,
                            message: cancelMessage
                        )
                    )
                    continue
                }
                outcomes.append(
                    autoreleasepool {
                        cleanFrozenDirectoryEntries(
                            id: id,
                            directoryPath: directoryPath,
                            directoryIdentity: directoryIdentity,
                            title: title,
                            frozenEntries: plannedEntries,
                            requireDirectChildrenOnly: requireDirectChildrenOnly,
                            hadIncompleteCapture: hadIncompleteCapture,
                            offset: completed
                        )
                    }
                )

                completed += plannedEntries.count
                if !Task.isCancelled { progress(completed) }
            case let .regularFile(id, path, displayNameMessage, identity, logicalBytes, modifiedStamp, modifiedAt, allocatedBytes):
                if Task.isCancelled {
                    outcomes.append(
                        SpaceReclaimRemovalOutcome(
                            id: id,
                            path: path,
                            displayNameMessage: displayNameMessage,
                            bytes: 0,
                            status: .cancelled,
                            message: cancelMessage
                        )
                    )
                    continue
                }
                outcomes.append(
                    autoreleasepool {
                        trashVerifiedRegularFile(
                            id: id,
                            path: path,
                            displayNameMessage: displayNameMessage,
                            expectedIdentity: identity,
                            expectedLogicalSize: logicalBytes,
                            expectedModifiedStamp: modifiedStamp,
                            expectedModifiedAt: modifiedAt,
                            fallbackBytes: allocatedBytes
                        )
                    }
                )
                completed += 1
                progress(completed)
            }
        }

        return SpaceReclaimRemovalReport(results: outcomes, finishedAt: Date())
    }

    private func trashVerifiedRegularFile(
        id: String,
        path: String,
        displayNameMessage: LocalizedMessage,
        expectedIdentity: FileIdentity,
        expectedLogicalSize: Int64?,
        expectedModifiedStamp: FileModificationStamp?,
        expectedModifiedAt: Date?,
        fallbackBytes: Int64
    ) -> SpaceReclaimRemovalOutcome {
        let verification = SafeTrashPathVerifier.verify(
            path: path,
            expectedIdentity: expectedIdentity,
            expectDirectory: false,
            denylist: denylist,
            expectedLogicalSize: expectedLogicalSize,
            expectedModifiedStamp: expectedModifiedStamp,
            expectedModifiedAt: expectedModifiedAt,
            requireRegularFileContentEvidence: true
        )

        let verified: SafeTrashPathVerifier.VerifiedTarget
        switch verification {
        case let .verified(target):
            verified = target
        case let .blocked(message):
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: path,
                displayNameMessage: displayNameMessage,
                bytes: 0,
                status: .failed,
                message: message
            )
        }

        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verified.realPath, isDirectory: false))
            let realBytes = verified.allocatedBytes > 0 ? verified.allocatedBytes : fallbackBytes
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verified.realPath,
                displayNameMessage: displayNameMessage,
                bytes: realBytes,
                status: .succeeded,
                message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                movedFiles: [MovedFileRecord(canonicalPath: verified.realPath, identity: verified.identity)],
                movedFileIdentities: [verified.identity],
                movedPhysicalBytesByIdentity: realBytes > 0 ? [verified.identity: realBytes] : [:],
                removedDirectoryPath: nil
            )
        } catch {
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verified.realPath,
                displayNameMessage: displayNameMessage,
                bytes: 0,
                status: .failed,
                message: .literal(error.localizedDescription)
            )
        }
    }

    /// 统一按扫描确认时冻结的文件清单逐项复核（身份 + 逻辑长度 + 纳秒修改时间 + 所属父目录防逃逸）后移入废纸篓，
    /// 绝不整目录移动，彻底避免带走扫描后新增的文件；严格区分 `.succeeded`、`.partialSuccess`、`.cancelled` 与 `.failed`。
    private func cleanFrozenDirectoryEntries(
        id: String,
        directoryPath: String,
        directoryIdentity: FileIdentity,
        title: LocalizedMessage,
        frozenEntries: [DirectFileSnapshot],
        requireDirectChildrenOnly: Bool,
        hadIncompleteCapture: Bool,
        offset: Int
    ) -> SpaceReclaimRemovalOutcome {
        // 1. 复核目录本身与父目录链（防父路径符号链接替换、Denylist 绕过与系统标准容器误操作）
        let dirVerification = SafeTrashPathVerifier.verify(
            path: directoryPath,
            expectedIdentity: directoryIdentity,
            expectDirectory: true,
            denylist: denylist,
            extraProtectionCheck: { candidatePath in
                if !requireDirectChildrenOnly && Self.isProtectedContainerFolder(path: candidatePath, homeDirectory: homeDirectory) {
                    return LocalizedMessage(
                        key: "reclaim.error.protected_container",
                        fallback: "系统标准用户目录不可整体移入废纸篓"
                    )
                }
                return nil
            }
        )
        let verifiedDir: SafeTrashPathVerifier.VerifiedTarget
        switch dirVerification {
        case let .verified(target):
            verifiedDir = target
        case let .blocked(message):
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: directoryPath,
                displayNameMessage: title,
                bytes: 0,
                status: .failed,
                message: message
            )
        }

        // 2. 必须存在扫描确认阶段冻结的文件清单；缺失时禁止整目录移动
        guard !frozenEntries.isEmpty else {
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verifiedDir.realPath,
                displayNameMessage: title,
                bytes: 0,
                status: .failed,
                message: LocalizedMessage(
                    key: "reclaim.error.unfrozen_manifest",
                    fallback: "缺少已确认的冻结文件清单，已按安全原则禁止整体移动"
                )
            )
        }

        if Task.isCancelled {
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verifiedDir.realPath,
                displayNameMessage: title,
                bytes: 0,
                status: .cancelled,
                message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")
            )
        }

        // 3. 逐项复核冻结清单并移入废纸篓，精确记录实际成功移走的「路径 + 身份」复合记录与各物理身份的真实字节
        var movedFiles = 0
        var skippedOrFailedFiles = 0
        var cancelledFiles = 0
        var movedBytes: Int64 = 0
        var movedRecords = Set<MovedFileRecord>()
        var movedIdentities = Set<FileIdentity>()
        var movedPhysicalBytesByIdentity: [FileIdentity: Int64] = [:]
        let dirPrefix = verifiedDir.realPath == "/" ? "/" : verifiedDir.realPath + "/"

        // 批间释放临时对象。只对已确认的清单切片，绝不重扫补入新文件。
        for start in stride(from: 0, to: frozenEntries.count, by: 4096) {
            let end = min(start + 4096, frozenEntries.count)
            autoreleasepool {
                for index in start..<end {
                    checkpoint()
                    if Task.isCancelled {
                        cancelledFiles = frozenEntries.count - index
                        break
                    }
                    let snapshot = frozenEntries[index]
                    defer {
                        if (index + 1).isMultiple(of: 64) || index + 1 == end {
                            progress(offset + index + 1)
                        }
                    }
                    let fileCheck = SafeTrashPathVerifier.verify(
                        path: snapshot.path,
                        expectedIdentity: snapshot.identity,
                        expectDirectory: false,
                        denylist: denylist,
                        expectedLogicalSize: snapshot.logicalBytes,
                        expectedModifiedStamp: snapshot.modifiedStamp,
                        requireRegularFileContentEvidence: true
                    )
                    guard case let .verified(verifiedFile) = fileCheck else {
                        skippedOrFailedFiles += 1
                        continue
                    }
                    if requireDirectChildrenOnly {
                        let fileParent = (verifiedFile.realPath as NSString).deletingLastPathComponent
                        guard fileParent == verifiedDir.realPath else {
                            skippedOrFailedFiles += 1
                            continue
                        }
                    } else {
                        guard verifiedFile.realPath.hasPrefix(dirPrefix) else {
                            skippedOrFailedFiles += 1
                            continue
                        }
                    }
                    do {
                        _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedFile.realPath, isDirectory: false))
                        movedFiles += 1
                        movedRecords.insert(MovedFileRecord(canonicalPath: verifiedFile.realPath, identity: verifiedFile.identity))
                        let realBytes = verifiedFile.allocatedBytes > 0 ? verifiedFile.allocatedBytes : snapshot.allocatedBytes
                        if realBytes > 0 {
                            movedPhysicalBytesByIdentity[verifiedFile.identity] = max(
                                movedPhysicalBytesByIdentity[verifiedFile.identity] ?? 0,
                                realBytes
                            )
                        }
                        if movedIdentities.insert(verifiedFile.identity).inserted {
                            let (next, overflow) = movedBytes.addingReportingOverflow(realBytes)
                            movedBytes = overflow ? Int64.max : next
                        }
                    } catch {
                        skippedOrFailedFiles += 1
                    }
                }
            }
            if cancelledFiles > 0 { break }
        }

        let unmovedCount = skippedOrFailedFiles + cancelledFiles
        if movedFiles > 0 {
            if unmovedCount > 0 || hadIncompleteCapture {
                let reportedSkipped = max(unmovedCount, hadIncompleteCapture ? 1 : 0)
                return SpaceReclaimRemovalOutcome(
                    id: id,
                    path: verifiedDir.realPath,
                    displayNameMessage: title,
                    bytes: movedBytes,
                    status: .partialSuccess(movedCount: movedFiles, skippedOrFailedCount: reportedSkipped),
                    message: LocalizedMessage(
                        key: "reclaim.success.direct_files_partial",
                        arguments: ["\(movedFiles)", "\(reportedSkipped)"],
                        fallback: "部分完成：已移入废纸篓 \(movedFiles) 个已确认文件，另有 \(reportedSkipped) 项因已变更、未冻结或失败而保留"
                    ),
                    movedFiles: movedRecords,
                    movedFileIdentities: movedIdentities,
                    movedPhysicalBytesByIdentity: movedPhysicalBytesByIdentity,
                    removedDirectoryPath: nil
                )
            }
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verifiedDir.realPath,
                displayNameMessage: title,
                bytes: movedBytes,
                status: .succeeded,
                message: LocalizedMessage(
                    key: "reclaim.success.direct_files",
                    arguments: ["\(movedFiles)"],
                    fallback: "已将 \(movedFiles) 个已确认文件移入废纸篓，目录与新增文件完好保留"
                ),
                movedFiles: movedRecords,
                movedFileIdentities: movedIdentities,
                movedPhysicalBytesByIdentity: movedPhysicalBytesByIdentity,
                removedDirectoryPath: nil
            )
        }

        if cancelledFiles > 0 && skippedOrFailedFiles == 0 {
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verifiedDir.realPath,
                displayNameMessage: title,
                bytes: 0,
                status: .cancelled,
                message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")
            )
        }

        return SpaceReclaimRemovalOutcome(
            id: id,
            path: verifiedDir.realPath,
            displayNameMessage: title,
            bytes: 0,
            status: .failed,
            message: skippedOrFailedFiles > 0
                ? LocalizedMessage(key: "reclaim.error.direct_files_failed", fallback: "已确认文件均已变更、受保护或移入废纸篓失败")
                : LocalizedMessage(key: "reclaim.error.direct_files_empty", fallback: "未找到可清理的已确认普通文件")
        )
    }

    private func normalizedPlanPath(_ path: String) -> String {
        let normalized = denylist.normalizePath(path) ?? path
        if normalized == "/tmp" || normalized.hasPrefix("/tmp/") {
            return "/private" + normalized
        }
        if normalized == "/var" || normalized.hasPrefix("/var/") {
            return "/private" + normalized
        }
        if normalized == "/etc" || normalized.hasPrefix("/etc/") {
            return "/private" + normalized
        }
        return normalized
    }

    private static func canonicalizeURL(_ url: URL) -> URL {
        URL(fileURLWithPath: canonicalizePath(url.path), isDirectory: true)
    }

    private static func canonicalizePath(_ path: String) -> String {
        if let ptr = Darwin.realpath(path, nil) {
            defer { free(ptr) }
            return String(cString: ptr)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
