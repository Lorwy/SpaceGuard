import Darwin
import Foundation
import SpaceGuardCore

/// 根目录出生时间（秒 + 纳秒），用于防止同路径同名换根及 inode 复用。
struct MonitorRootBirthTime: Codable, Equatable, Sendable {
    let seconds: Int64
    let nanoseconds: Int64

    var isValid: Bool {
        seconds >= 0 && (0..<1_000_000_000).contains(nanoseconds)
    }
}

/// 明确勾选「下次打开继续」后保存的单目录续跑配置。
/// 仅包含定位与身份核验所需的最小字段，绝不保存文件列表或文件内容。
struct SelectedDirectoryMonitorResumeRecord: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maximumBookmarkBytes = 16_384
    static let maximumPathBytes = 4_096

    let version: Int
    /// 最小书签数据（不含隐式安全作用域权限）。
    let bookmarkData: Data
    /// 用户选定根目录时的原始 UTF-8 路径字节。
    let rootPathUTF8: Data
    let volumeUUID: UUID
    let deviceID: UInt64
    let rootFileID: UInt64
    let rootBirthTime: MonitorRootBirthTime
    let baselineScanID: Int64
    /// 基线扫描完成时间（自 1970 年起的秒数，与 SQLite REAL 口径一致）。
    let baselineFinishedAtSince1970: Double

    var baselineFinishedAt: Date {
        Date(timeIntervalSince1970: baselineFinishedAtSince1970)
    }

    var isValid: Bool {
        guard version == Self.currentVersion,
              (1...Self.maximumBookmarkBytes).contains(bookmarkData.count),
              (1...Self.maximumPathBytes).contains(rootPathUTF8.count),
              rootPathUTF8.first == 0x2F,
              !rootPathUTF8.contains(0),
              String(data: rootPathUTF8, encoding: .utf8) != nil,
              deviceID != 0,
              rootFileID != 0,
              rootBirthTime.isValid,
              baselineScanID > 0,
              baselineFinishedAtSince1970.isFinite else {
            return false
        }
        return true
    }
}

/// 单目录续跑配置的私有、有界、原子本地存储。
/// 与私有历史库位于同一受保护目录 `SpaceGuard-GrowthHistory` 下，不触碰通用账本。
enum SelectedDirectoryMonitorResumeStore {
    private static let directoryName = "SpaceGuard-GrowthHistory"
    private static let fileName = "monitor-resume.v1.json"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    /// 配置文件硬上限（32 KiB）。
    static let maximumFileSize = 32_768

    enum LoadResult: Equatable, Sendable {
        case absent
        case loaded(SelectedDirectoryMonitorResumeRecord)
        case invalid
    }

    static func fileURL(in support: URL) -> URL {
        support
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// 严格只读加载续跑配置；不会创建任何目录或文件。
    static func load(in support: URL) -> LoadResult {
        guard support.isFileURL, !support.path.utf8.contains(0) else { return .invalid }
        let parent = Darwin.open(support.path, directoryFlags)
        if parent < 0 {
            return errno == ENOENT ? .absent : .invalid
        }
        defer { Darwin.close(parent) }
        guard let parentInfo = validateParentDirectory(parent) else { return .invalid }

        let directory = openat(parent, directoryName, directoryFlags)
        if directory < 0 {
            return errno == ENOENT ? .absent : .invalid
        }
        defer { Darwin.close(directory) }
        guard let dirInfo = validatePrivateDirectory(directory, parentDevice: parentInfo.st_dev) else {
            return .invalid
        }

        let fd = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .absent : .invalid
        }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              isPrivateRegularFile(info, expectedDevice: dirInfo.st_dev),
              info.st_size >= 1,
              info.st_size <= maximumFileSize else {
            return .invalid
        }

        guard let data = readBounded(from: fd, maxBytes: maximumFileSize) else {
            return .invalid
        }
        guard let record = try? JSONDecoder().decode(SelectedDirectoryMonitorResumeRecord.self, from: data),
              record.isValid else {
            return .invalid
        }
        return .loaded(record)
    }

    /// 原子写入续跑配置：先写同目录私有临时文件并 fsync，再 renameat 替换。
    static func save(_ record: SelectedDirectoryMonitorResumeRecord, in support: URL) throws {
        guard record.isValid, support.isFileURL, !support.path.utf8.contains(0) else {
            throw unavailable()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload: Data
        do {
            payload = try encoder.encode(record)
        } catch {
            throw unavailable()
        }
        guard payload.count <= maximumFileSize else { throw unavailable() }

        let parent = Darwin.open(support.path, directoryFlags)
        guard parent >= 0 else { throw unavailable() }
        defer { Darwin.close(parent) }
        guard let parentInfo = validateParentDirectory(parent) else { throw unavailable() }

        guard mkdirat(parent, directoryName, mode_t(0o700)) == 0 || errno == EEXIST else {
            throw unavailable()
        }
        let directory = openat(parent, directoryName, directoryFlags)
        guard directory >= 0 else { throw unavailable() }
        defer { Darwin.close(directory) }
        guard let dirInfo = validatePrivateDirectory(directory, parentDevice: parentInfo.st_dev) else {
            throw unavailable()
        }

        // 若目标已存在，必须为当前用户的私有普通文件，避免覆盖异常链接或硬链接。
        var existing = stat()
        if fstatat(directory, fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard isPrivateRegularFile(existing, expectedDevice: dirInfo.st_dev) else {
                throw unavailable()
            }
        } else if errno != ENOENT {
            throw unavailable()
        }

        let tempName = ".monitor-resume-\(UUID().uuidString).tmp"
        let tempFD = openat(
            directory,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard tempFD >= 0 else { throw unavailable() }
        var tempCommitted = false
        defer {
            if !tempCommitted {
                _ = unlinkat(directory, tempName, 0)
            }
        }

        let writeSucceeded = writeAll(payload, to: tempFD) && fsync(tempFD) == 0
        let closeSucceeded = Darwin.close(tempFD) == 0
        guard writeSucceeded, closeSucceeded else { throw unavailable() }

        guard renameat(directory, tempName, directory, fileName) == 0 else {
            throw unavailable()
        }
        tempCommitted = true
    }

    enum ClearResult: Equatable, Sendable {
        case cleared
        case failed
    }

    /// 撤销并删除续跑配置；将“文件已不存在”与“撤销失败”严格区分，绝不静默丢弃 unlink 失败。
    static func clear(in support: URL) -> ClearResult {
        guard support.isFileURL, !support.path.utf8.contains(0) else { return .failed }
        let parent = Darwin.open(support.path, directoryFlags)
        if parent < 0 {
            return errno == ENOENT ? .cleared : .failed
        }
        defer { Darwin.close(parent) }
        guard let parentInfo = validateParentDirectory(parent) else { return .failed }

        let directory = openat(parent, directoryName, directoryFlags)
        if directory < 0 {
            return errno == ENOENT ? .cleared : .failed
        }
        defer { Darwin.close(directory) }
        guard let dirInfo = validatePrivateDirectory(directory, parentDevice: parentInfo.st_dev) else {
            return .failed
        }

        var existing = stat()
        if fstatat(directory, fileName, &existing, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT ? .cleared : .failed
        }
        guard existing.st_mode & S_IFMT == S_IFREG,
              existing.st_uid == geteuid(),
              existing.st_dev == dirInfo.st_dev else {
            return .failed
        }
        if unlinkat(directory, fileName, 0) == 0 {
            return .cleared
        }
        return errno == ENOENT ? .cleared : .failed
    }

    /// 创建最小书签，显式禁用隐式安全作用域权限。
    static func createMinimalBookmark(for url: URL) throws -> Data {
        let data = try url.bookmarkData(
            options: [.minimalBookmark, .withoutImplicitSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        guard (1...SelectedDirectoryMonitorResumeRecord.maximumBookmarkBytes).contains(data.count) else {
            throw unavailable()
        }
        return data
    }

    /// 以不弹 UI、不挂载卷的方式解析书签；过期或异常一律返回 nil。
    static func resolveBookmark(_ data: Data) -> URL? {
        guard (1...SelectedDirectoryMonitorResumeRecord.maximumBookmarkBytes).contains(data.count) else {
            return nil
        }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        guard !isStale,
              resolved.isFileURL,
              resolved.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true else {
            return nil
        }
        return resolved
    }

    private static func validateParentDirectory(_ fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              info.st_mode & mode_t(0o022) == 0 else {
            return nil
        }
        var mount = statfs()
        guard fstatfs(fd, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else {
            return nil
        }
        return info
    }

    private static func validatePrivateDirectory(_ fd: Int32, parentDevice: dev_t) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              info.st_dev == parentDevice,
              info.st_mode & mode_t(0o077) == 0 else {
            return nil
        }
        return info
    }

    private static func isPrivateRegularFile(_ info: stat, expectedDevice: dev_t) -> Bool {
        info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == geteuid()
            && info.st_dev == expectedDevice
            && info.st_mode & mode_t(0o077) == 0
            && info.st_nlink == 1
    }

    private static func readBounded(from fd: Int32, maxBytes: Int) -> Data? {
        var result = Data()
        result.reserveCapacity(min(maxBytes, 4_096))
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count > 0 {
                if result.count + count > maxBytes { return nil }
                result.append(buffer, count: count)
            } else if count == 0 {
                return result.isEmpty ? nil : result
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func unavailable() -> SpaceGuardError {
        .storageError(reason: "private monitor resume store is unavailable")
    }
}
