import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 直属文件密集大目录的安全清理策略。
enum HeavyDirectoryCleanMode: Sendable, Equatable {
    /// 始终仅将该目录冻结清单中已确认的直属普通文件逐项移入废纸篓，目录本身、子目录及任何扫描后新增文件完好保留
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

/// 单条「空间释放」清理结果（附带实际成功移走的文件身份与目录路径，供 UI 精确同步，绝不隐藏失败项底下的文件）。
struct SpaceReclaimRemovalOutcome: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let displayNameMessage: LocalizedMessage
    let bytes: Int64
    let succeeded: Bool
    let message: LocalizedMessage
    /// 本条执行中实际成功移入废纸篓的精确物理文件身份集合
    let movedFileIdentities: Set<FileIdentity>
    /// 若本条成功将整个分类目录移入废纸篓，记录该目录的规范化真实路径
    let removedDirectoryPath: String?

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
        self.id = id
        self.path = path
        self.displayNameMessage = displayNameMessage
        self.bytes = bytes
        self.succeeded = succeeded
        self.message = message
        self.movedFileIdentities = movedFileIdentities
        self.removedDirectoryPath = removedDirectoryPath
    }
}

/// 一次「空间释放」批量清理执行汇总报告。
struct SpaceReclaimRemovalReport: Sendable, Equatable {
    let results: [SpaceReclaimRemovalOutcome]
    let finishedAt: Date

    var movedCount: Int { results.filter(\.succeeded).count }
    var failedCount: Int { results.filter { !$0.succeeded }.count }

    /// 本次实际移入系统废纸篓的项目大小合计（不等于清倒废纸篓前的物理可用空间增量）。
    var movedToTrashBytes: Int64 {
        results.reduce(0) { partial, item in
            guard item.succeeded, item.bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(item.bytes)
            return overflow ? Int64.max : next
        }
    }

    /// 兼容既有属性名，语义等同于 `movedToTrashBytes`。
    var cleanedBytes: Int64 { movedToTrashBytes }

    /// 精确判断某个大文件是否在本次清理中实际被移入废纸篓（仅依据真实成功结果，失败目录底下的大文件返回 `false`）。
    func didRemove(largeFile: LargeFileItem, denylist: HardcodedDenylist = HardcodedDenylist()) -> Bool {
        let normalizedFilePath = denylist.normalizePath(largeFile.path) ?? largeFile.path
        for outcome in results where outcome.succeeded {
            if outcome.id == largeFile.id || outcome.movedFileIdentities.contains(largeFile.identity) {
                return true
            }
            if let removedDir = outcome.removedDirectoryPath {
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
/// - 每一项执行前均通过 `SafeTrashPathVerifier` 复核词法路径、内核真实父路径（防父目录符号链接逃逸）、`HardcodedDenylist`、`fstatat(AT_SYMLINK_NOFOLLOW)`、非云占位与 `(volumeID, fileID)` 物理身份；
/// - 统一移入系统废纸篓（可在系统废纸篓中找回）；
/// - 对「直属文件密集大目录」始终严格按扫描确认时冻结的 `FileHeavyDirectoryItem.directFiles` 逐项验证 `(volumeID, fileID)` 后移入废纸篓，从根源消除关闭目录句柄后整体移动导致的并发新增文件误删窗口。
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
                wholeDirRoots.append(normPath)
            }
        }

        var uniqueHeavyDirs: [FileHeavyDirectoryItem] = []
        var coveredDirectFileIDs = Set<FileIdentity>()
        var coveredDirectFilePaths = Set<String>()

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
                coveredDirectFileIDs.insert(snapshot.identity)
                coveredDirectFilePaths.insert(denylist.normalizePath(snapshot.path) ?? snapshot.path)
            }
        }

        var uniqueLargeFiles: [LargeFileItem] = []
        for file in largeFiles {
            let normFilePath = denylist.normalizePath(file.path) ?? file.path
            if seenIdentities.contains(file.identity)
                || coveredDirectFileIDs.contains(file.identity)
                || coveredDirectFilePaths.contains(normFilePath)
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
        for item in uniqueReclaim { addBytes(item.allocatedBytes) }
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

    /// 批量清理所选分类项、大文件与直属文件密集大目录（执行前自动去重）。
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

        for item in selection.reclaimItems {
            if Task.isCancelled { break }
            outcomes.append(
                autoreleasepool {
                    trashVerifiedItem(
                        id: item.id,
                        path: item.path,
                        displayNameMessage: item.displayNameMessage,
                        expectedIdentity: item.identity,
                        expectDirectory: item.isDirectory,
                        expectedBytes: item.allocatedBytes
                    )
                }
            )
        }

        for file in selection.largeFiles {
            if Task.isCancelled { break }
            outcomes.append(
                autoreleasepool {
                    trashVerifiedItem(
                        id: file.id,
                        path: file.path,
                        displayNameMessage: .literal(file.name),
                        expectedIdentity: file.identity,
                        expectDirectory: false,
                        expectedBytes: file.allocatedBytes
                    )
                }
            )
        }

        for dir in selection.heavyDirectories {
            if Task.isCancelled { break }
            outcomes.append(
                autoreleasepool {
                    cleanHeavyDirectoryDirectFiles(dir)
                }
            )
        }

        return SpaceReclaimRemovalReport(results: outcomes, finishedAt: Date())
    }

    private func trashVerifiedItem(
        id: String,
        path: String,
        displayNameMessage: LocalizedMessage,
        expectedIdentity: FileIdentity,
        expectDirectory: Bool,
        expectedBytes: Int64
    ) -> SpaceReclaimRemovalOutcome {
        let verification = SafeTrashPathVerifier.verify(
            path: path,
            expectedIdentity: expectedIdentity,
            expectDirectory: expectDirectory,
            denylist: denylist,
            extraProtectionCheck: { candidatePath in
                if expectDirectory && Self.isProtectedContainerFolder(path: candidatePath, homeDirectory: homeDirectory) {
                    return LocalizedMessage(
                        key: "reclaim.error.protected_container",
                        fallback: "系统标准用户目录不可整体移入废纸篓"
                    )
                }
                return nil
            }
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
                bytes: expectedBytes,
                succeeded: false,
                message: message
            )
        }

        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verified.realPath, isDirectory: expectDirectory))
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verified.realPath,
                displayNameMessage: displayNameMessage,
                bytes: expectedBytes,
                succeeded: true,
                message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                movedFileIdentities: expectDirectory ? [] : [verified.identity],
                removedDirectoryPath: expectDirectory ? verified.realPath : nil
            )
        } catch {
            return SpaceReclaimRemovalOutcome(
                id: id,
                path: verified.realPath,
                displayNameMessage: displayNameMessage,
                bytes: expectedBytes,
                succeeded: false,
                message: .literal(error.localizedDescription)
            )
        }
    }

    /// 严格按扫描确认时冻结的 `item.directFiles` 逐项验证 `(volumeID, fileID)` 后移入废纸篓，绝不整体移动目录，彻底消除并发新增文件误删窗口。
    private func cleanHeavyDirectoryDirectFiles(_ item: FileHeavyDirectoryItem) -> SpaceReclaimRemovalOutcome {
        let dirTitle = LocalizedMessage.literal(item.name)

        // 1. 复核目录本身与父目录链（防父路径符号链接替换与 Denylist 绕过）
        let dirVerification = SafeTrashPathVerifier.verify(
            path: item.path,
            expectedIdentity: item.identity,
            expectDirectory: true,
            denylist: denylist
        )
        let verifiedDir: SafeTrashPathVerifier.VerifiedTarget
        switch dirVerification {
        case let .verified(target):
            verifiedDir = target
        case let .blocked(message):
            return SpaceReclaimRemovalOutcome(
                id: item.id,
                path: item.path,
                displayNameMessage: dirTitle,
                bytes: item.frozenDirectFileBytes,
                succeeded: false,
                message: message
            )
        }

        // 2. 必须存在扫描确认阶段冻结的直属文件清单；绝不现扫现删未确认文件
        guard !item.directFiles.isEmpty else {
            return SpaceReclaimRemovalOutcome(
                id: item.id,
                path: verifiedDir.realPath,
                displayNameMessage: dirTitle,
                bytes: 0,
                succeeded: false,
                message: LocalizedMessage(
                    key: "reclaim.error.unfrozen_manifest",
                    fallback: "缺少已确认的直属文件清单，已按安全原则跳过"
                )
            )
        }

        if Task.isCancelled {
            return SpaceReclaimRemovalOutcome(
                id: item.id,
                path: verifiedDir.realPath,
                displayNameMessage: dirTitle,
                bytes: 0,
                succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消")
            )
        }

        // 3. 逐项验证冻结清单并移入废纸篓，精确记录每个实际成功移走的文件身份
        var movedFiles = 0
        var skippedOrFailedFiles = 0
        var movedBytes: Int64 = 0
        var movedIdentities = Set<FileIdentity>()

        for snapshot in item.directFiles {
            if Task.isCancelled { break }
            let fileCheck = SafeTrashPathVerifier.verify(
                path: snapshot.path,
                expectedIdentity: snapshot.identity,
                expectDirectory: false,
                denylist: denylist
            )
            guard case let .verified(verifiedFile) = fileCheck else {
                skippedOrFailedFiles += 1
                continue
            }
            let fileParent = (verifiedFile.realPath as NSString).deletingLastPathComponent
            guard fileParent == verifiedDir.realPath else {
                skippedOrFailedFiles += 1
                continue
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedFile.realPath, isDirectory: false))
                movedFiles += 1
                movedIdentities.insert(verifiedFile.identity)
                let (next, overflow) = movedBytes.addingReportingOverflow(snapshot.allocatedBytes)
                movedBytes = overflow ? Int64.max : next
            } catch {
                skippedOrFailedFiles += 1
            }
        }

        if movedFiles > 0 {
            let msg: LocalizedMessage = skippedOrFailedFiles > 0
                ? LocalizedMessage(
                    key: "reclaim.success.direct_files_partial",
                    arguments: ["\(movedFiles)", "\(skippedOrFailedFiles)"],
                    fallback: "已将 \(movedFiles) 个已确认直属文件移入废纸篓，目录与子目录/新增文件完好保留（另有 \(skippedOrFailedFiles) 个跳过或失败）"
                )
                : LocalizedMessage(
                    key: "reclaim.success.direct_files",
                    arguments: ["\(movedFiles)"],
                    fallback: "已将 \(movedFiles) 个已确认直属文件移入废纸篓，目录与子目录/新增文件完好保留"
                )
            return SpaceReclaimRemovalOutcome(
                id: item.id,
                path: verifiedDir.realPath,
                displayNameMessage: dirTitle,
                bytes: movedBytes,
                succeeded: true,
                message: msg,
                movedFileIdentities: movedIdentities,
                removedDirectoryPath: nil
            )
        }

        return SpaceReclaimRemovalOutcome(
            id: item.id,
            path: verifiedDir.realPath,
            displayNameMessage: dirTitle,
            bytes: 0,
            succeeded: false,
            message: skippedOrFailedFiles > 0
                ? LocalizedMessage(key: "reclaim.error.direct_files_failed", fallback: "已确认直属文件均已变更、受保护或移入废纸篓失败")
                : LocalizedMessage(key: "reclaim.error.direct_files_empty", fallback: "未找到可清理的已确认直属普通文件")
        )
    }

    private static func isPathCoveredByRoots(_ path: String, roots: [String]) -> Bool {
        for root in roots {
            if path == root { return true }
            let prefix = root == "/" ? "/" : root + "/"
            if path.hasPrefix(prefix) { return true }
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
