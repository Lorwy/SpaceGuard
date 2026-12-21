import Darwin
import Foundation

/// 雷达私有 journal 只读冷读的结果：要么尚未建立（零创建），要么是已校验的脱敏摘要。
public enum RadarJournalColdReadResult: Equatable, Sendable {
    case notCreated
    case available(RadarColdSnapshot)
}

/// 冷读得到的脱敏只读摘要；不包含真实路径或原始事件明细，不修改雷达状态机。
public struct RadarColdSnapshot: Equatable, Sendable {
    public let generation: UUID
    public let lastEventID: UInt64?
    public let requiresRescan: RadarLossReason?
    public let pendingChangeCount: Int
    public let recentBurstCount: Int
    public let captureOpen: Bool
    public let resumeMode: RadarResumeMode?

    init(state: RadarJournalState) {
        let progress = state.progress
        generation = progress.generation
        lastEventID = progress.lastEventID
        requiresRescan = progress.requiresRescan
        pendingChangeCount = progress.pendingChanges.count
        recentBurstCount = progress.recentBursts.count
        captureOpen = state.captureOpen
        resumeMode = progress.resumeMode
    }
}

/// 纯只读的雷达私有 journal 冷读入口。
///
/// 与 `RadarPrivateJournal` 不同，这里不创建也不获取 `radar-writer.lock`，
/// 不创建任何目录或文件，也不改写 journal 内容；可用于查看已落盘的私有状态，
/// 或诊断正被 `RadarLiveTracker` 持有的 journal。任何无法确认私密性、类型、
/// 大小或范围一致性的情况都 fail-closed，且错误信息不泄露真实路径。
public enum RadarJournalColdRead {
    private static let journalName = "radar-state-v1.json"
    private static let maximumBytes = 2_097_152

    /// 读取并校验 `journalDirectory/radar-state-v1.json`，返回脱敏只读摘要。
    public static func snapshot(scope: RadarVolumeScope, journalDirectory: URL) throws -> RadarJournalColdReadResult {
        guard journalDirectory.isFileURL, RadarPath.valid(journalDirectory.path) else {
            throw radarFailure("radar cold read requires a private local directory")
        }
        let dir = open(journalDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dir < 0 {
            if errno == ENOENT { return .notCreated }
            throw radarFailure("radar cold read directory cannot be opened")
        }
        defer { close(dir) }
        _ = try validatedStat(dir, expectDirectory: true)

        let file = openat(dir, Self.journalName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if file < 0 {
            if errno == ENOENT { return .notCreated }
            throw radarFailure("radar cold read journal cannot be opened")
        }
        defer { close(file) }
        let info = try validatedStat(file, expectDirectory: false)
        guard info.st_nlink == 1, info.st_size >= 0, info.st_size <= Int64(Self.maximumBytes) else {
            throw radarFailure("radar cold read journal has an invalid link count or size")
        }

        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let data: Data
        do {
            guard let read = try handle.read(upToCount: Self.maximumBytes + 1), read.count <= Self.maximumBytes else {
                throw radarFailure("radar cold read journal exceeds byte limit")
            }
            data = read
        } catch {
            throw radarFailure("radar cold read journal cannot be read")
        }

        let state: RadarJournalState
        do {
            state = try JSONDecoder().decode(RadarJournalState.self, from: data)
        } catch {
            throw radarFailure("radar cold read journal is corrupt or unreadable")
        }
        try state.validate(against: scope)
        return .available(RadarColdSnapshot(state: state))
    }

    /// 只读 fstat 校验：必须是当前用户独占、权限位对 group/other 无任何权限的目录或普通文件。
    private static func validatedStat(_ descriptor: Int32, expectDirectory: Bool) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw radarFailure("radar cold read metadata unavailable")
        }
        let expectedType = expectDirectory ? mode_t(S_IFDIR) : mode_t(S_IFREG)
        guard (info.st_mode & mode_t(S_IFMT)) == expectedType,
              info.st_mode & 0o077 == 0,
              info.st_uid == geteuid() else {
            throw radarFailure("radar cold read target is not private or has wrong type")
        }
        return info
    }
}