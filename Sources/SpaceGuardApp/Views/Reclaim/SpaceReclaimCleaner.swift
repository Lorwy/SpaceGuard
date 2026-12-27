import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 直属文件密集大目录的安全清理策略。
enum HeavyDirectoryCleanMode: Sendable, Equatable {
    /// 始终仅将该目录冻结清单中已确认的普通文件逐项移入废纸篓，目录本身、子目录及任何扫描后新增文件完好保留
    case directFilesOnly
}

/// 选中清理项去重后的有效范围（用于预览大小汇总与实际执行保持 100% 一致，杜绝父目录与内部大文件重复计数/重复移动）。
struct SpaceReclaimDeduplicatedSelection: Sendable, Equatable {
    let reclaimItems: [ReclaimCandidateItem]
    let largeFiles: [LargeFileItem]
    let heavyDirectories: [FileHeavyDirectoryItem]
    /// 去重后预计移入废纸篓的合计字节数（仅计已冻结可移走的对象；移入废纸篓本身不会立即增加卷可用空间）
    let estimatedTrashBytes: Int64
    /// 因已被已勾选父目录覆盖而自动去重的重复条目数
    let omittedDuplicateCount: Int

    var effectiveItemCount: Int {
        reclaimItems.count + largeFiles.count + heavyDirectories.count
    }
}

/// 单条「空间释放」清理结果的精确状态（严格区分全部成功、部分成功、取消未执行与失败）。
enum SpaceReclaimOutcomeStatus: Sendable, Equatable {
    case succeeded
    case partialSuccess(movedCount: Int, skippedOrFailedCount: Int)
    case cancelled
    case failed
}

/// 单条「空间释放」清理结果（附带实际成功移走的文件身份与目录路径，供 UI 精确同步，绝不隐藏失败或部分完成项底下的未移文件）。
struct SpaceReclaimRemovalOutcome: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let displayNameMessage: LocalizedMessage
    let bytes: Int64
    let status: SpaceReclaimOutcomeStatus
    let message: LocalizedMessage
    /// 本条执行中实际成功移入废纸篓的精确物理文件身份集合
    let movedFileIdentities: Set<FileIdentity>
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
        movedFileIdentities: Set<FileIdentity> = [],
        removedDirectoryPath: String? = nil
    ) {
        self.id = id
        self.path = path
        self.displayNameMessage = displayNameMessage
        self.bytes = bytes
        self.status = status
        self.message = message
        self.movedFileIdentities = movedFileIdentities
        self.removedDirectoryPath = removedDirectoryPath
    }

    init(
        id: String,
        path: String,
        displayNameMessage: LocalizedMessage,
        bytes: Int64,
        succeeded: Bool,
        message: LocalizedMessage,
        movedFileIdentities: Set<FileIdentity> = [],
        removedDirectoryPath: String? = nil
    ) {
        self.init(
            id: id,
            path: path,
            displayNameMessage: displayNameMessage,
            bytes: bytes,
            status: succeeded ? .succeeded : .failed,
            message: message,
            movedFileIdentities: movedFileIdentities,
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

    /// 本次实际移入系统废纸篓的项目大小合计（含部分成功项中实际移走的文件；不等于清倒废纸篓前的物理可用空间增量）。
    var movedToTrashBytes: Int64 {
        results.reduce(0) { partial, item in
            guard (item.succeeded || item.isPartialSuccess), item.bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(item.bytes)
            return overflow ? Int64.max : next
        }
    }

    /// 兼容既有属性名，语义等同于 `movedToTrashBytes`。
    var cleanedBytes: Int64 { movedToTrashBytes }

    /// 精确判断某个大文件是否在本次清理中实际被移入废纸篓（仅依据真实成功移动的物理身份或已移目录，失败/未移项返回 `false`）。
    func didRemove(largeFile: LargeFileItem, denylist: HardcodedDenylist = HardcodedDenylist()) -> Bool {
        let normalizedFilePath = denylist.normalizePath(largeFile.path) ?? largeFile.path
        for outcome in results where outcome.succeeded || outcome.isPartialSuccess {
            if (outcome.succeeded && outcome.id == largeFile.id)
                || outcome.movedFileIdentities.contains(largeFile.identity) {
                return true
            }
            if outcome.succeeded, let removedDir = outcome.removedDirectoryPath {
                let prefix = removedDir == "/" ? "/" : removedDir + "/"
                if normalizedFilePath == removedDir || normalizedFilePath.hasPrefix(prefix) {
                    return true
                }
            }
        }
        return false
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

    /// 对用户跨标签页勾选的分类项、大文件与大目录进行统一去重，避免父目录与内部大文件重复计数或重复移入废纸篓。
    func deduplicatedSelection(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimDeduplicatedSelection {
        var uniqueReclaim: [ReclaimCandidateItem] = []
        var seenIdentities = Set<FileIdentity>()
        var coveredFileIDs = Set<FileIdentity>()
        var coveredFilePaths = Set<String>()
        var wholeDirRoots: [String] = []
        var omitted = 0

        for item in reclaimItems {
            let normPath = denylist.normalizePath(item.path) ?? item.path
            if !seenIdentities.insert(item.identity).inserted {
                omitted += 1
                continue
            }
            if Self.isPathCoveredByRoots(normPath, roots: wholeDirRoots) {
                omitted += 1
                continue
            }
            uniqueReclaim.append(item)
            if item.isDirectory {
                if let frozen = item.frozenEntries {
                    for entry in frozen {
                        coveredFileIDs.insert(entry.identity)
                        coveredFilePaths.insert(denylist.normalizePath(entry.path) ?? entry.path)
                    }
                } else {
                    wholeDirRoots.append(normPath)
                }
            } else {
                coveredFileIDs.insert(item.identity)
                coveredFilePaths.insert(normPath)
            }
        }

        var uniqueHeavyDirs: [FileHeavyDirectoryItem] = []
        for dir in heavyDirectories {
            let normDirPath = denylist.normalizePath(dir.path) ?? dir.path
            if !seenIdentities.insert(dir.identity).inserted {
                omitted += 1
                continue
            }
            if Self.isPathCoveredByRoots(normDirPath, roots: wholeDirRoots) {
                omitted += 1
                continue
            }
            uniqueHeavyDirs.append(dir)
            for snapshot in dir.directFiles {
                coveredFileIDs.insert(snapshot.identity)
                coveredFilePaths.insert(denylist.normalizePath(snapshot.path) ?? snapshot.path)
            }
        }

        var uniqueLargeFiles: [LargeFileItem] = []
        for file in largeFiles {
            let normFilePath = denylist.normalizePath(file.path) ?? file.path
            if seenIdentities.contains(file.identity)
                || coveredFileIDs.contains(file.identity)
                || coveredFilePaths.contains(normFilePath)
                || Self.isPathCoveredByRoots(normFilePath, roots: wholeDirRoots) {
                omitted += 1
                continue
            }
            seenIdentities.insert(file.identity)
            uniqueLargeFiles.append(file)
        }

        var totalBytes: Int64 = 0
        func addBytes(_ value: Int64) {
            guard value > 0 else { return }
            let (next, overflow) = totalBytes.addingReportingOverflow(value)
            totalBytes = overflow ? Int64.max : next
        }
        for item in uniqueReclaim { addBytes(item.frozenActionableBytes) }
        for file in uniqueLargeFiles { addBytes(file.allocatedBytes) }
        for dir in uniqueHeavyDirs { addBytes(dir.frozenDirectFileBytes) }

        return SpaceReclaimDeduplicatedSelection(
            reclaimItems: uniqueReclaim,
            largeFiles: uniqueLargeFiles,
            heavyDirectories: uniqueHeavyDirs,
            estimatedTrashBytes: totalBytes,
            omittedDuplicateCount: omitted
        )
    }

    /// 批量清理所选分类项、大文件与直属文件密集大目录（执行前自动去重，取消时单列未执行项）。
    func remove(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimRemovalReport {
        defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
        let selection = deduplicatedSelection(
            reclaimItems: reclaimItems,
            largeFiles: largeFiles,
            heavyDirectories: heavyDirectories
        )
        var outcomes: [SpaceReclaimRemovalOutcome] = []
        outcomes.reserveCapacity(selection.effectiveItemCount)
        let cancelMessage = LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")

        for item in selection.reclaimItems {
            if Task.isCancelled {
                outcomes.append(
                    SpaceReclaimRemovalOutcome(
                        id: item.id,
                        path: item.path,
                        displayNameMessage: item.displayNameMessage,
                        bytes: 0,
                        status: .cancelled,
                        message: cancelMessage
                    )
                )
                continue
            }
            outcomes.append(
                autoreleasepool {
                    if item.isDirectory {
                        return cleanFrozenDirectoryEntries(
                            id: item.id,
                            directoryPath: item.path,
                            directoryIdentity: item.identity,
                            title: item.displayNameMessage,
                            frozenEntries: item.frozenEntries ?? [],
                            requireDirectChildrenOnly: false,
                            hadIncompleteCapture: !item.isMeasurementComplete
                        )
                    }
                    return trashVerifiedRegularFile(
                        id: item.id,
                        path: item.path,
                        displayNameMessage: item.displayNameMessage,
                        expectedIdentity: item.identity,
                        expectedLogicalSize: item.logicalBytes,
                        expectedModifiedStamp: item.modifiedStamp,
                        expectedModifiedAt: item.modifiedAt,
                        fallbackBytes: item.allocatedBytes
                    )
                }
            )
        }

        for file in selection.largeFiles {
            if Task.isCancelled {
                outcomes.append(
                    SpaceReclaimRemovalOutcome(
                        id: file.id,
                        path: file.path,
                        displayNameMessage: .literal(file.name),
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
                        id: file.id,
                        path: file.path,
                        displayNameMessage: .literal(file.name),
                        expectedIdentity: file.identity,
                        expectedLogicalSize: file.logicalBytes,
                        expectedModifiedStamp: file.modifiedStamp,
                        expectedModifiedAt: file.modifiedAt,
                        fallbackBytes: file.allocatedBytes
                    )
                }
            )
        }

        for dir in selection.heavyDirectories {
            if Task.isCancelled {
                outcomes.append(
                    SpaceReclaimRemovalOutcome(
                        id: dir.id,
                        path: dir.path,
                        displayNameMessage: .literal(dir.name),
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
                        id: dir.id,
                        directoryPath: dir.path,
                        directoryIdentity: dir.identity,
                        title: .literal(dir.name),
                        frozenEntries: dir.directFiles,
                        requireDirectChildrenOnly: true,
                        hadIncompleteCapture: dir.directFilesTruncated
                    )
                }
            )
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
            expectedModifiedAt: expectedModifiedAt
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
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verified.realPath,
                displayNameMessage: displayNameMessage,
                bytes: verified.allocatedBytes > 0 ? verified.allocatedBytes : fallbackBytes,
                status: .succeeded,
                message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                movedFileIdentities: [verified.identity],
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
        hadIncompleteCapture: Bool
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

        // 3. 逐项复核冻结清单并移入废纸篓，精确记录实际成功移走的物理身份与真实字节
        var movedFiles = 0
        var skippedOrFailedFiles = 0
        var cancelledFiles = 0
        var movedBytes: Int64 = 0
        var movedIdentities = Set<FileIdentity>()
        let dirPrefix = verifiedDir.realPath == "/" ? "/" : verifiedDir.realPath + "/"

        for (index, snapshot) in frozenEntries.enumerated() {
            if Task.isCancelled {
                cancelledFiles = frozenEntries.count - index
                break
            }
            let fileCheck = SafeTrashPathVerifier.verify(
                path: snapshot.path,
                expectedIdentity: snapshot.identity,
                expectDirectory: false,
                denylist: denylist,
                expectedLogicalSize: snapshot.logicalBytes,
                expectedModifiedStamp: snapshot.modifiedStamp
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
                movedIdentities.insert(verifiedFile.identity)
                let realBytes = verifiedFile.allocatedBytes > 0 ? verifiedFile.allocatedBytes : snapshot.allocatedBytes
                let (next, overflow) = movedBytes.addingReportingOverflow(realBytes)
                movedBytes = overflow ? Int64.max : next
            } catch {
                skippedOrFailedFiles += 1
            }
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
                    movedFileIdentities: movedIdentities,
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
                movedFileIdentities: movedIdentities,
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

    private static func isPathCoveredByRoots(_ path: String, roots: [String]) -> Bool {
        for root in roots {
            let prefix = root == "/" ? "/" : root + "/"
            if path == root || path.hasPrefix(prefix) {
                return true
            }
        }
        return false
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
