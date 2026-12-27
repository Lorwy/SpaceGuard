import Darwin
import Foundation
import SpaceGuardCore

/// 统一的废纸篓前安全路径复核器：
/// 1. 词法路径规范化 + `HardcodedDenylist` 与额外容器保护规则校验；
/// 2. 打开父目录描述符并通过 `fcntl(F_GETPATH)` 取得内核真实无符号链接父路径，拦截任何中间父目录符号链接逃逸或替换；
/// 3. 将真实父路径拼接末级文件名后的真实目标路径再次执行 `HardcodedDenylist` 与容器保护复核；
/// 4. 通过 `fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW)` 在同一打开的父目录上原子复核末端非符号链接、非云占位（`SF_DATALESS`）、类型匹配及 `(volumeID, fileID)` 物理身份一致。
enum SafeTrashPathVerifier {
    struct VerifiedTarget: Sendable, Equatable {
        let realPath: String
        let identity: FileIdentity
        let isDirectory: Bool
        let logicalBytes: Int64
        let allocatedBytes: Int64
    }

    enum VerificationResult: Sendable, Equatable {
        case verified(VerifiedTarget)
        case blocked(LocalizedMessage)
    }

    static func verify(
        path rawPath: String,
        expectedIdentity: FileIdentity?,
        expectDirectory: Bool,
        denylist: HardcodedDenylist,
        allowLeafSymlink: Bool = false,
        expectedLogicalSize: Int64? = nil,
        expectedModifiedStamp: FileModificationStamp? = nil,
        expectedModifiedAt: Date? = nil,
        requireRegularFileContentEvidence: Bool = false,
        extraProtectionCheck: ((String) -> LocalizedMessage?)? = nil
    ) -> VerificationResult {
        guard let normalized = denylist.normalizePath(rawPath), normalized != "/" else {
            return .blocked(LocalizedMessage(key: "cleaner.error.invalid_path", fallback: "路径非法，已跳过"))
        }

        if let denied = denylist.match(path: normalized, isDirectory: expectDirectory) {
            return .blocked(denied.message)
        }
        if let extra = extraProtectionCheck?(normalized) {
            return .blocked(extra)
        }

        // 拆分父目录与末级组件，拒绝非法组件名
        let nsPath = normalized as NSString
        let parentLexical = nsPath.deletingLastPathComponent
        let leafName = nsPath.lastPathComponent
        guard !parentLexical.isEmpty,
              !leafName.isEmpty,
              leafName != ".",
              leafName != "..",
              !leafName.contains("/") else {
            return .blocked(LocalizedMessage(key: "cleaner.error.invalid_path", fallback: "路径非法，已跳过"))
        }

        // 打开父目录并从内核查询真实物理路径（防止中间某级父目录被替换为符号链接）
        let parentFD = Darwin.open(parentLexical, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else {
            let code = errno
            if code == ENOENT {
                return .blocked(LocalizedMessage(key: "cleaner.error.not_found", fallback: "目标已不存在"))
            }
            return .blocked(
                LocalizedMessage(
                    key: "cleaner.error.metadata_errno",
                    arguments: ["\(code)"],
                    fallback: "无法读取目标元数据（errno \(code)）"
                )
            )
        }
        defer { _ = Darwin.close(parentFD) }

        guard let realParentPath = resolveRealPath(forFD: parentFD) else {
            return .blocked(LocalizedMessage(key: "cleaner.error.metadata_unreadable", fallback: "无法读取目标元数据"))
        }

        // 校验父路径链不存在意外符号链接（仅允许 macOS 系统根软链 /tmp -> /private/tmp, /var -> /private/var, /etc -> /private/etc）
        let expectedCanonicalParent = canonicalizeMacOSSystemPrefix(parentLexical)
        guard realParentPath == expectedCanonicalParent else {
            return .blocked(
                LocalizedMessage(
                    key: "cleaner.error.parent_symlink_blocked",
                    fallback: "父目录路径包含符号链接或已发生替换，已阻断移除"
                )
            )
        }

        let realTargetPath = realParentPath == "/" ? "/" + leafName : realParentPath + "/" + leafName
        guard let normalizedRealTarget = denylist.normalizePath(realTargetPath) else {
            return .blocked(LocalizedMessage(key: "cleaner.error.invalid_path", fallback: "路径非法，已跳过"))
        }

        // 对真实物理目标路径再次执行 Denylist 与容器保护校验
        if let denied = denylist.match(path: normalizedRealTarget, isDirectory: expectDirectory) {
            return .blocked(denied.message)
        }
        if let extra = extraProtectionCheck?(normalizedRealTarget) {
            return .blocked(extra)
        }

        // 在已核验的父目录 FD 上执行 AT_SYMLINK_NOFOLLOW 复核末端对象
        var st = stat()
        guard Darwin.fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT {
                return .blocked(LocalizedMessage(key: "cleaner.error.not_found", fallback: "目标已不存在"))
            }
            return .blocked(
                LocalizedMessage(
                    key: "cleaner.error.metadata_errno",
                    arguments: ["\(code)"],
                    fallback: "无法读取目标元数据（errno \(code)）"
                )
            )
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            guard allowLeafSymlink else {
                return .blocked(LocalizedMessage(key: "cleaner.error.symlink_blocked", fallback: "目标已变为符号链接，已阻断移除"))
            }
        } else {
            let expectedType: mode_t = expectDirectory ? S_IFDIR : S_IFREG
            guard fileType == expectedType else {
                return .blocked(LocalizedMessage(key: "cleaner.error.file_type_changed", fallback: "目标文件类型已变化，已阻断移除"))
            }
        }

        guard (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
            return .blocked(LocalizedMessage(key: "cleaner.error.cloud_placeholder", fallback: "目标为云端占位文件，已阻断移除"))
        }

        let liveIdentity = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
        if let expectedIdentity, liveIdentity != expectedIdentity {
            return .blocked(LocalizedMessage(key: "cleaner.error.toctou", fallback: "文件身份已变更（TOCTOU），已跳过"))
        }

        let liveLogicalBytes = max(0, Int64(st.st_size))
        let (rawAllocated, allocOverflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
        let liveAllocatedBytes = (allocOverflow || rawAllocated < 0) ? liveLogicalBytes : rawAllocated

        // 对普通文件额外核验逻辑长度与高精度修改时间，拦截扫描后原地覆盖/追加写入的数据；
        // 当要求完整新鲜证据（requireRegularFileContentEvidence）时，缺失逻辑长度或修改戳一律拒绝放行，绝不退回仅查 inode。
        if fileType == S_IFREG {
            if requireRegularFileContentEvidence,
               (expectedLogicalSize == nil || expectedModifiedStamp == nil) {
                return .blocked(
                    LocalizedMessage(
                        key: "cleaner.error.incomplete_scan_evidence",
                        fallback: "缺少扫描期文件长度或精确修改时间证据，已按安全原则拒绝清理，请重新扫描"
                    )
                )
            }
            if let expectedLogicalSize, liveLogicalBytes != expectedLogicalSize {
                return .blocked(
                    LocalizedMessage(
                        key: "cleaner.error.file_modified_since_scan",
                        fallback: "文件大小或内容在扫描后已变化，请重新扫描后再确认清理"
                    )
                )
            }
            if let expectedModifiedStamp {
                let liveStamp = FileModificationStamp(
                    seconds: st.st_mtimespec.tv_sec,
                    nanoseconds: st.st_mtimespec.tv_nsec
                )
                if liveStamp != expectedModifiedStamp {
                    return .blocked(
                        LocalizedMessage(
                            key: "cleaner.error.file_modified_since_scan",
                            fallback: "文件大小或内容在扫描后已变化，请重新扫描后再确认清理"
                        )
                    )
                }
            } else if let expectedModifiedAt {
                let liveModifiedAt = Date(
                    timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
                )
                if abs(liveModifiedAt.timeIntervalSince(expectedModifiedAt)) >= 0.001 {
                    return .blocked(
                        LocalizedMessage(
                            key: "cleaner.error.file_modified_since_scan",
                            fallback: "文件大小或内容在扫描后已变化，请重新扫描后再确认清理"
                        )
                    )
                }
            }
        }

        return .verified(
            VerifiedTarget(
                realPath: normalizedRealTarget,
                identity: liveIdentity,
                isDirectory: expectDirectory,
                logicalBytes: liveLogicalBytes,
                allocatedBytes: liveAllocatedBytes
            )
        )
    }

    /// 通过 `fcntl(F_GETPATH)` 获取已打开描述符的内核真实无符号链接路径。
    static func resolveRealPath(forFD fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func canonicalizeMacOSSystemPrefix(_ path: String) -> String {
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        if path == "/etc" || path.hasPrefix("/etc/") {
            return "/private" + path
        }
        return path
    }
}
