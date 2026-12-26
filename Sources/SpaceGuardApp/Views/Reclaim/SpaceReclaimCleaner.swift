import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 直属文件密集大目录的安全清理策略。
enum HeavyDirectoryCleanMode: Sendable, Equatable {
    /// 仅将该目录直属的普通文件移入废纸篓，目录本身与全部子目录完好保留
    case directFilesOnly
    /// 纯叶目录且非系统标准容器，可将整个目录直接移入废纸篓
    case wholeDirectory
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
    var cleanedBytes: Int64 {
        results.reduce(0) { partial, item in
            guard item.succeeded, item.bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(item.bytes)
            return overflow ? Int64.max : next
        }
    }
}

/// 「空间释放」安全清理执行器：
/// - 每项执行前强制校验 `HardcodedDenylist`、`lstat` TOCTOU 物理身份、非符号链接与非云占位；
/// - 统一移入系统废纸篓（可在系统废纸篓中找回）；
/// - 对包含子目录或属于 macOS 标准顶层容器（桌面/下载/文稿等）的大目录，自动采用「仅清理直属普通文件」安全策略，绝不连带误删子目录。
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
              !Self.isProtectedContainerFolder(path: item.path, homeDirectory: homeDirectory) else {
            return .directFilesOnly
        }
        return .wholeDirectory
    }

    /// 批量清理所选分类项、大文件与直属文件密集大目录。
    func remove(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem]
    ) -> SpaceReclaimRemovalReport {
        defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
        var outcomes: [SpaceReclaimRemovalOutcome] = []
        outcomes.reserveCapacity(reclaimItems.count + largeFiles.count + heavyDirectories.count)

        for item in reclaimItems {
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

        for file in largeFiles {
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

        for dir in heavyDirectories {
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
        guard let normalized = denylist.normalizePath(path) else {
            return SpaceReclaimRemovalOutcome(
                id: id, path: path, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.invalid_path", fallback: "路径非法，已跳过")
            )
        }
        if let denied = denylist.match(path: normalized, isDirectory: expectDirectory) {
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false,
                message: denied.message
            )
        }
        if expectDirectory && Self.isProtectedContainerFolder(path: normalized, homeDirectory: homeDirectory) {
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false,
                message: LocalizedMessage(key: "reclaim.error.protected_container", fallback: "系统标准用户目录不可整体移入废纸篓")
            )
        }

        var st = stat()
        guard Darwin.lstat(normalized, &st) == 0 else {
            let msg = errno == ENOENT
                ? LocalizedMessage(key: "cleaner.error.not_found", fallback: "目标已不存在")
                : LocalizedMessage(key: "cleaner.error.metadata_unreadable", fallback: "无法读取目标元数据")
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false, message: msg
            )
        }
        let kind = st.st_mode & S_IFMT
        let expectedKind: mode_t = expectDirectory ? S_IFDIR : S_IFREG
        guard kind != S_IFLNK, kind == expectedKind, (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.type_or_dataless", fallback: "目标类型变化、为符号链接或云占位，已阻断")
            )
        }
        let liveID = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
        guard liveID == expectedIdentity else {
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.toctou", fallback: "文件身份已变更（TOCTOU），已跳过")
            )
        }

        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: normalized, isDirectory: expectDirectory))
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: true,
                message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓")
            )
        } catch {
            return SpaceReclaimRemovalOutcome(
                id: id, path: normalized, displayNameMessage: displayNameMessage,
                bytes: expectedBytes, succeeded: false, message: .literal(error.localizedDescription)
            )
        }
    }

    private func cleanHeavyDirectory(
        _ item: FileHeavyDirectoryItem,
        preferredMode: HeavyDirectoryCleanMode
    ) -> SpaceReclaimRemovalOutcome {
        let dirTitle = LocalizedMessage.literal(item.name)
        guard let normalized = denylist.normalizePath(item.path) else {
            return SpaceReclaimRemovalOutcome(
                id: item.id, path: item.path, displayNameMessage: dirTitle,
                bytes: item.directFileBytes, succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.invalid_path", fallback: "路径非法，已跳过")
            )
        }
        if let denied = denylist.match(path: normalized, isDirectory: true) {
            return SpaceReclaimRemovalOutcome(
                id: item.id, path: normalized, displayNameMessage: dirTitle,
                bytes: item.directFileBytes, succeeded: false,
                message: denied.message
            )
        }

        // 执行前再次打开目录句柄核验身份与当前是否存在子目录（防并发新建子目录导致误整删）
        let dirFD = Darwin.open(normalized, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            let msg = errno == ENOENT
                ? LocalizedMessage(key: "reclaim.error.dir_not_found", fallback: "目录已不存在")
                : LocalizedMessage(key: "reclaim.error.dir_unopenable", fallback: "无法打开目录进行安全复核")
            return SpaceReclaimRemovalOutcome(
                id: item.id, path: normalized, displayNameMessage: dirTitle,
                bytes: item.directFileBytes, succeeded: false, message: msg
            )
        }

        var st = stat()
        guard Darwin.fstat(dirFD, &st) == 0,
              (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
            _ = Darwin.close(dirFD)
            return SpaceReclaimRemovalOutcome(
                id: item.id, path: normalized, displayNameMessage: dirTitle,
                bytes: item.directFileBytes, succeeded: false,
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
                id: item.id, path: normalized, displayNameMessage: dirTitle,
                bytes: item.directFileBytes, succeeded: false,
                message: LocalizedMessage(key: "cleaner.error.toctou", fallback: "目录身份已变更（TOCTOU），已跳过")
            )
        }

        let (directRegularFiles, hasAnySubdirectory) = inspectDirectEntries(dirFD: dirFD, dirPath: normalized)
        _ = Darwin.close(dirFD)

        // 若原本计划整目录移走，但实时复核发现存在子目录或是标准用户容器，自动降级为「仅移出直属文件」
        let effectiveMode: HeavyDirectoryCleanMode =
            (preferredMode == .wholeDirectory
             && !hasAnySubdirectory
             && !Self.isProtectedContainerFolder(path: normalized, homeDirectory: homeDirectory))
            ? .wholeDirectory
            : .directFilesOnly

        if effectiveMode == .wholeDirectory {
            return trashVerifiedItem(
                id: item.id,
                path: normalized,
                displayNameMessage: dirTitle,
                expectedIdentity: item.identity,
                expectDirectory: true,
                expectedBytes: item.totalSubtreeBytes
            )
        }

        // 安全模式：仅移走该目录下的直属普通文件，保留目录本身与全部子目录
        var movedFiles = 0
        var failedFiles = 0
        var movedBytes: Int64 = 0

        for file in directRegularFiles {
            if Task.isCancelled { break }
            guard denylist.match(path: file.path, isDirectory: false) == nil else {
                failedFiles += 1
                continue
            }
            var liveStat = stat()
            guard Darwin.lstat(file.path, &liveStat) == 0,
                  (liveStat.st_mode & S_IFMT) == S_IFREG,
                  (liveStat.st_flags & UInt32(SF_DATALESS)) == 0,
                  UInt64(liveStat.st_ino) == file.inode else {
                failedFiles += 1
                continue
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: file.path, isDirectory: false))
                movedFiles += 1
                let (next, overflow) = movedBytes.addingReportingOverflow(file.bytes)
                movedBytes = overflow ? Int64.max : next
            } catch {
                failedFiles += 1
            }
        }

        if movedFiles > 0 {
            let msg: LocalizedMessage = failedFiles > 0
                ? LocalizedMessage(
                    key: "reclaim.success.direct_files_partial",
                    arguments: ["\(movedFiles)", "\(failedFiles)"],
                    fallback: "已将 \(movedFiles) 个直属文件移入废纸篓，子目录与目录本身完好保留（另有 \(failedFiles) 个跳过或失败）"
                )
                : LocalizedMessage(
                    key: "reclaim.success.direct_files",
                    arguments: ["\(movedFiles)"],
                    fallback: "已将 \(movedFiles) 个直属文件移入废纸篓，子目录与目录本身完好保留"
                )
            return SpaceReclaimRemovalOutcome(
                id: item.id,
                path: normalized,
                displayNameMessage: dirTitle,
                bytes: movedBytes,
                succeeded: true,
                message: msg
            )
        }
        return SpaceReclaimRemovalOutcome(
            id: item.id,
            path: normalized,
            displayNameMessage: dirTitle,
            bytes: 0,
            succeeded: false,
            message: failedFiles > 0
                ? LocalizedMessage(key: "reclaim.error.direct_files_failed", fallback: "直属文件移入废纸篓失败（可能权限不足）")
                : LocalizedMessage(key: "reclaim.error.direct_files_empty", fallback: "未找到可清理的直属普通文件")
        )
    }

    private struct DirectFileCandidate {
        let path: String
        let inode: UInt64
        let bytes: Int64
    }

    private func inspectDirectEntries(dirFD: Int32, dirPath: String) -> (files: [DirectFileCandidate], hasSubdirectory: Bool) {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else { return ([], true) }
        guard let stream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return ([], true)
        }
        defer { _ = Darwin.closedir(stream) }

        var files: [DirectFileCandidate] = []
        var hasSubdirectory = false

        while !Task.isCancelled {
            errno = 0
            guard let entry = Darwin.readdir(stream) else { break }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var st = stat()
            guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFDIR {
                hasSubdirectory = true
            } else if kind == S_IFREG, (st.st_flags & UInt32(SF_DATALESS)) == 0 {
                let (bytes, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
                let childPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                files.append(
                    DirectFileCandidate(
                        path: childPath,
                        inode: UInt64(st.st_ino),
                        bytes: overflow ? 0 : max(0, bytes)
                    )
                )
            }
        }
        return (files, hasSubdirectory)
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
