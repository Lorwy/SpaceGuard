import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 直属文件密集大目录的安全清理策略。
enum HeavyDirectoryCleanMode: Sendable, Equatable {
    /// 仅将该目录冻结清单中已确认的直属普通文件移入废纸篓，目录本身、子目录及扫描后新增文件完好保留
    case directFilesOnly
    /// 纯叶目录、非系统标准容器且冻结清单完整未截断时，执行前再次核对无新增项后可将整个目录移入废纸篓
    case wholeDirectory
}

/// 选中清理项去重后的有效范围（用于预览大小汇总与实际执行保持 100% 一致，杜绝父目录与内部大文件重复计数/重复移动）。
struct SpaceReclaimDeduplicatedSelection: Sendable, Equatable {
    let reclaimItems: [ReclaimCandidateItem]
    let largeFiles: [LargeFileItem]
    let heavyDirectories: [FileHeavyDirectoryItem]
    /// 去重后预计移入废纸篓的合计字节数（注意：移入废纸篓本身不会立即增加卷可用空间）
    let estimatedTrashBytes: Int64
    /// 因已被已勾选父目录覆盖而自动去重的重复条目数
    let omittedDuplicateCount: Int

    var effectiveItemCount: Int {
        reclaimItems.count + largeFiles.count + heavyDirectories.count
    }
}

/// 单条「空间释放」清理结果。
struct SpaceReclaimRemovalOutcome: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let displayNameMessage: LocalizedMessage
    let bytes: Int64
    let succeeded: Bool
    let message: LocalizedMessage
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
}

/// 「空间释放」安全清理执行器：
/// - 每一项执行前均通过 `SafeTrashPathVerifier` 复核词法路径、内核真实父路径（防父目录符号链接逃逸）、`HardcodedDenylist`、`fstatat(AT_SYMLINK_NOFOLLOW)`、非云占位与 `(volumeID, fileID)` 物理身份；
/// - 统一移入系统废纸篓（可在系统废纸篓中找回）；
/// - 严格固定清理范围在用户确认时的冻结清单：大目录仅允许清理 `FileHeavyDirectoryItem.directFiles` 中已确认的对象，绝不现扫现删扫描后新增文件；
/// - 仅当整目录实时完整枚举无错误、无取消、无子目录且当前内容与冻结清单完全一致时才整目录移动，否则安全降级为按冻结清单逐项清理。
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

    /// 计算给定直属文件密集目录应采用的安全清理策略。
    func cleanMode(for item: FileHeavyDirectoryItem) -> HeavyDirectoryCleanMode {
        guard item.isLeafDirectory,
              !item.directFilesTruncated,
              !item.directFiles.isEmpty,
              !Self.isProtectedContainerFolder(path: item.path, homeDirectory: homeDirectory) else {
            return .directFilesOnly
        }
        return .wholeDirectory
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
        var directOnlyDirPaths = Set<String>()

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
            let mode = cleanMode(for: dir)
            if mode == .wholeDirectory {
                wholeDirRoots.append(normDirPath)
            } else {
                directOnlyDirPaths.insert(normDirPath)
            }
            for snapshot in dir.directFiles {
                coveredDirectFileIDs.insert(snapshot.identity)
                coveredDirectFilePaths.insert(denylist.normalizePath(snapshot.path) ?? snapshot.path)
            }
        }

        var uniqueLargeFiles: [LargeFileItem] = []
        for file in largeFiles {
            let normFilePath = denylist.normalizePath(file.path) ?? file.path
            let normParentPath = denylist.normalizePath(file.parentDirectory) ?? file.parentDirectory
            if seenIdentities.contains(file.identity)
                || coveredDirectFileIDs.contains(file.identity)
                || coveredDirectFilePaths.contains(normFilePath)
                || Self.isPathCoveredByRoots(normFilePath, roots: wholeDirRoots)
                || (directOnlyDirPaths.contains(normParentPath) && coveredDirectFileIDs.isEmpty) {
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
        for dir in uniqueHeavyDirs {
            let mode = cleanMode(for: dir)
            if mode == .wholeDirectory {
                addBytes(dir.totalSubtreeBytes)
            } else if !dir.directFiles.isEmpty {
                for snap in dir.directFiles { addBytes(snap.allocatedBytes) }
            } else {
                addBytes(dir.directFileBytes)
            }
        }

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
            let mode = cleanMode(for: dir)
            outcomes.append(
                autoreleasepool {
                    cleanHeavyDirectory(dir, preferredMode: mode)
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
                message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓")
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

    private func cleanHeavyDirectory(
        _ item: FileHeavyDirectoryItem,
        preferredMode: HeavyDirectoryCleanMode
    ) -> SpaceReclaimRemovalOutcome {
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
                bytes: item.directFileBytes,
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

        // 3. 整目录移动前置复核：必须完整枚举成功、无取消、非标准容器、清单未截断、无子目录、且目录内没有任何新增/未知条目
        let canConsiderWholeDirectory = preferredMode == .wholeDirectory
            && !item.directFilesTruncated
            && !Self.isProtectedContainerFolder(path: verifiedDir.realPath, homeDirectory: homeDirectory)

        if canConsiderWholeDirectory {
            let dirFD = Darwin.open(verifiedDir.realPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dirFD >= 0 else {
                let msg = errno == ENOENT
                    ? LocalizedMessage(key: "reclaim.error.dir_not_found", fallback: "目录已不存在")
                    : LocalizedMessage(key: "reclaim.error.dir_unopenable", fallback: "无法打开目录进行安全复核")
                return SpaceReclaimRemovalOutcome(
                    id: item.id,
                    path: verifiedDir.realPath,
                    displayNameMessage: dirTitle,
                    bytes: item.directFileBytes,
                    succeeded: false,
                    message: msg
                )
            }

            var st = stat()
            let realOpenPath = SafeTrashPathVerifier.resolveRealPath(forFD: dirFD)
            guard Darwin.fstat(dirFD, &st) == 0,
                  realOpenPath == verifiedDir.realPath,
                  (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                _ = Darwin.close(dirFD)
                return SpaceReclaimRemovalOutcome(
                    id: item.id,
                    path: verifiedDir.realPath,
                    displayNameMessage: dirTitle,
                    bytes: item.directFileBytes,
                    succeeded: false,
                    message: LocalizedMessage(key: "reclaim.error.dir_dataless", fallback: "目录为云占位或不可读，已阻断")
                )
            }
            let liveID = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                fileID: UInt64(st.st_ino)
            )
            guard liveID == item.identity else {
                _ = Darwin.close(dirFD)
                return SpaceReclaimRemovalOutcome(
                    id: item.id,
                    path: verifiedDir.realPath,
                    displayNameMessage: dirTitle,
                    bytes: item.directFileBytes,
                    succeeded: false,
                    message: LocalizedMessage(key: "cleaner.error.toctou", fallback: "目录身份已变更（TOCTOU），已跳过")
                )
            }

            let inspection = Self.inspectDirectoryExactMatch(dirFD: dirFD, expectedDirectFiles: item.directFiles)
            _ = Darwin.close(dirFD)

            if inspection.wasCancelled {
                return SpaceReclaimRemovalOutcome(
                    id: item.id,
                    path: verifiedDir.realPath,
                    displayNameMessage: dirTitle,
                    bytes: 0,
                    succeeded: false,
                    message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消")
                )
            }

            if inspection.isComplete
                && !inspection.hasSubdirectory
                && !inspection.hasUnexpectedOrNewEntry {
                return trashVerifiedItem(
                    id: item.id,
                    path: verifiedDir.realPath,
                    displayNameMessage: dirTitle,
                    expectedIdentity: item.identity,
                    expectDirectory: true,
                    expectedBytes: item.totalSubtreeBytes
                )
            }
            // 否则（枚举失败/出现后建子目录/出现扫描后新增文件/出现软链接等）自动降级为仅按冻结清单逐项移走已确认文件
        }

        // 4. 安全模式：严格遍历冻结清单 `item.directFiles`，绝不触碰扫描后新增文件与任何子目录
        var movedFiles = 0
        var skippedOrFailedFiles = 0
        var movedBytes: Int64 = 0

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
            // 二次确认该文件确实位于当前目标目录直属层级，防止构造异常路径越目录
            let expectedParent = verifiedDir.realPath
            let fileParent = (verifiedFile.realPath as NSString).deletingLastPathComponent
            guard fileParent == expectedParent else {
                skippedOrFailedFiles += 1
                continue
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedFile.realPath, isDirectory: false))
                movedFiles += 1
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
                message: msg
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

    struct DirectoryExactMatchInspection: Sendable, Equatable {
        let isComplete: Bool
        let wasCancelled: Bool
        let hasSubdirectory: Bool
        let hasUnexpectedOrNewEntry: Bool
    }

    /// 完整核对打开目录内的当前全部条目是否严格包含在冻结确认清单内（遇取消、`readdir` 错误、子目录、软链接或任何新增文件均拒绝整目录删除）。
    static func inspectDirectoryExactMatch(
        dirFD: Int32,
        expectedDirectFiles: [DirectFileSnapshot]
    ) -> DirectoryExactMatchInspection {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else {
            return DirectoryExactMatchInspection(
                isComplete: false,
                wasCancelled: Task.isCancelled,
                hasSubdirectory: false,
                hasUnexpectedOrNewEntry: true
            )
        }
        guard let stream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return DirectoryExactMatchInspection(
                isComplete: false,
                wasCancelled: Task.isCancelled,
                hasSubdirectory: false,
                hasUnexpectedOrNewEntry: true
            )
        }
        defer { _ = Darwin.closedir(stream) }

        var expectedByName: [String: FileIdentity] = [:]
        expectedByName.reserveCapacity(expectedDirectFiles.count)
        for snap in expectedDirectFiles {
            expectedByName[snap.name] = snap.identity
        }

        var hasSubdirectory = false
        var hasUnexpectedOrNewEntry = false

        while true {
            if Task.isCancelled {
                return DirectoryExactMatchInspection(
                    isComplete: false,
                    wasCancelled: true,
                    hasSubdirectory: hasSubdirectory,
                    hasUnexpectedOrNewEntry: true
                )
            }
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                let readErr = errno
                if readErr != 0 {
                    return DirectoryExactMatchInspection(
                        isComplete: false,
                        wasCancelled: false,
                        hasSubdirectory: hasSubdirectory,
                        hasUnexpectedOrNewEntry: true
                    )
                }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }

            var st = stat()
            guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                hasUnexpectedOrNewEntry = true
                continue
            }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFDIR {
                hasSubdirectory = true
                hasUnexpectedOrNewEntry = true
                continue
            }
            guard kind == S_IFREG, (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                hasUnexpectedOrNewEntry = true
                continue
            }
            let liveIdentity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                fileID: UInt64(st.st_ino)
            )
            guard expectedByName[name] == liveIdentity else {
                // 发现扫描后新增的直属文件，或同名文件已被替换（inode/volume 变化）
                hasUnexpectedOrNewEntry = true
                continue
            }
        }

        return DirectoryExactMatchInspection(
            isComplete: true,
            wasCancelled: false,
            hasSubdirectory: hasSubdirectory,
            hasUnexpectedOrNewEntry: hasUnexpectedOrNewEntry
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
