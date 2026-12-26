import Darwin
import Foundation

struct RadarCheckpoint: Codable {
    var eventID: UInt64
    var sealedByScan: Bool
    var frontierPaths: [String]
}

struct RadarJournalState: Codable {
    static let maximumPending = 128
    static let maximumFrontier = 64
    static let maximumBursts = 32

    var version = 1
    let scope: RadarVolumeScope
    var generation = UUID()
    var captureOpen = false
    var cursor: RadarCheckpoint?
    var loss: RadarLossReason?
    var pending: [RadarChange] = []
    var bursts: [RadarBurstWrite] = []
    // 只记录生成当刻已核实的原设备号。旧突增没有此键，不能用重开后的设备号补认。
    var burstOriginalDevices: [String: Int32]?

    var progress: RadarProgress {
        let resume: RadarResumeMode?
        if loss != nil {
            resume = nil
        } else if let cursor {
            // 原生只给 sinceWhen 之后的事件。未封口的 ID 回退一格，重放同 ID 已知/未知路径。
            resume = .after(cursor.sealedByScan ? cursor.eventID : cursor.eventID - 1)
        } else {
            resume = .fromNow
        }
        return RadarProgress(
            generation: generation, lastEventID: cursor?.eventID, pendingChanges: pending,
            requiresRescan: loss, resumeMode: resume, recentBursts: bursts
        )
    }

    func validate(against requested: RadarVolumeScope) throws {
        let sameScope = scope.volumeID == requested.volumeID
            && scope.rootPath.utf8.elementsEqual(requested.rootPath.utf8)
            && scope.deviceRelativePath.utf8.elementsEqual(requested.deviceRelativePath.utf8)
        guard version == 1, sameScope else { throw radarFailure("radar journal scope or generation is incompatible") }
        guard pending.count <= Self.maximumPending, bursts.count <= Self.maximumBursts,
              Set(pending.map { Data($0.path.utf8) }).count == pending.count,
              Set(bursts.map(\.id)).count == bursts.count else {
            throw radarFailure("radar journal exceeds record bounds")
        }
        if let cursor {
            guard cursor.eventID > 0, cursor.eventID < UInt64.max,
                  cursor.frontierPaths.count <= Self.maximumFrontier,
                  Set(cursor.frontierPaths.map { Data($0.utf8) }).count == cursor.frontierPaths.count,
                  cursor.frontierPaths.allSatisfy(scope.contains),
                  cursor.sealedByScan ? cursor.frontierPaths.isEmpty : !cursor.frontierPaths.isEmpty,
                  pending.allSatisfy({ $0.eventID > 0 && $0.eventID <= cursor.eventID && scope.contains($0.path) }) else {
                throw radarFailure("invalid radar journal cursor or pending change")
            }
        } else if !pending.isEmpty {
            throw radarFailure("radar journal pending changes have no cursor")
        }
        if let burstOriginalDevices {
            let known = Set(bursts.map { $0.id.uuidString })
            guard burstOriginalDevices.count <= known.count,
                  burstOriginalDevices.allSatisfy({ known.contains($0.key) && $0.value != 0 }) else {
                throw radarFailure("radar burst origin does not match queued observations")
            }
        }
        for burst in bursts {
            if case let .openHandleObserved(hint) = burst.attribution, !hint.isValid {
                throw radarFailure("invalid radar journal process evidence")
            }
            guard scope.contains(burst.path), burst.increaseBytes > 0,
                  burst.windowStartedAt.timeIntervalSinceReferenceDate.isFinite,
                  burst.observedAt.timeIntervalSinceReferenceDate.isFinite,
                  burst.windowStartedAt < burst.observedAt else {
                throw radarFailure("invalid radar burst record")
            }
        }
    }
}

/// 本阶段仅有这一份 Radar 暂存交接记录；不双写 FeatureLedger。
/// 目录须由应用预先创建且私有。一个范围目录只有一个持锁写者。
final class RadarPrivateJournal {
    private static let name = "radar-state-v1.json"
    static let replayStageName = "radar-replay-stage-v1.json"
    private static let maximumBytes = 2_097_152
    private let directory: Int32
    private let writerLock: Int32

    init(directoryURL: URL) throws {
        guard directoryURL.isFileURL, RadarPath.valid(directoryURL.path) else {
            throw radarFailure("radar journal requires a private local directory")
        }
        let dir = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw radarFailure("radar journal directory cannot be opened") }
        let uid = geteuid()
        guard Self.privateOwned(dir, type: mode_t(S_IFDIR), uid: uid) else {
            close(dir)
            throw radarFailure("radar journal directory is not private and owned")
        }
        let lock = openat(dir, "radar-writer.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        guard lock >= 0 else {
            close(dir)
            throw radarFailure("radar journal writer lock cannot be opened")
        }
        guard Self.privateOwned(lock, type: mode_t(S_IFREG), uid: uid), flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            close(dir)
            throw radarFailure("radar journal already in use or lock is invalid")
        }
        directory = dir
        writerLock = lock
    }

    deinit {
        close(writerLock)
        close(directory)
    }

    func load(scope: RadarVolumeScope, expectExisting: Bool) throws -> RadarJournalState {
        let file = openat(directory, Self.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if file < 0, errno == ENOENT {
            return RadarJournalState(scope: scope, loss: expectExisting ? .checkpointMissing : nil)
        }
        guard file >= 0 else { throw radarFailure("radar journal cannot be read") }
        defer { close(file) }
        guard Self.privateOwned(file, type: mode_t(S_IFREG), uid: geteuid()) else {
            throw radarFailure("radar journal file is not private and owned")
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let state: RadarJournalState
        do {
            guard let data = try handle.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes else {
                throw radarFailure("radar journal exceeds byte limit")
            }
            state = try JSONDecoder().decode(RadarJournalState.self, from: data)
        } catch {
            throw radarFailure("radar checkpoint is corrupt or unreadable; scope rescan required")
        }
        try state.validate(against: scope)
        return state
    }

    func commit(_ state: RadarJournalState) throws {
        try state.validate(against: state.scope)
        try write(Self.encoded(state), name: Self.name, synchronizeDirectory: false)
    }

    func storeReplayStage(_ stage: RadarStagedReplay) throws -> Data {
        let data = try Self.encoded(stage)
        try write(data, name: Self.replayStageName, synchronizeDirectory: true)
        return data
    }

    /// 只用于写入后的精确回读，不负责在进程启动时重建源流证据。
    func readReplayStage() throws -> Data? {
        let fd = openat(directory, Self.replayStageName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw radarFailure("radar replay stage cannot be read") }
        defer { close(fd) }
        guard Self.privateOwned(fd, type: mode_t(S_IFREG), uid: geteuid()) else {
            throw radarFailure("radar replay stage file is not private and owned")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes else {
            throw radarFailure("radar replay stage exceeds byte limit")
        }
        return data
    }

    private static func encoded(_ value: some Encodable) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(value)
        } catch {
            throw radarFailure("radar journal encoding failed")
        }
    }

    private func write(_ data: Data, name: String, synchronizeDirectory: Bool) throws {
        guard data.count <= Self.maximumBytes else { throw radarFailure("radar journal exceeds byte limit") }
        let temporary = "radar-pending-" + UUID().uuidString
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard file >= 0 else { throw radarFailure("radar journal temporary write failed") }
        var committed = false
        defer {
            close(file)
            if !committed { unlinkat(directory, temporary, 0) }
        }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            throw radarFailure("radar journal data was not saved")
        }
        guard renameat(directory, temporary, directory, name) == 0 else {
            throw radarFailure("radar checkpoint could not be atomically published")
        }
        committed = true
        // 重放候选必须额外同步目录项。失败时文件也许已可见，但绝不给收据；不能把可见等同持久化。
        if synchronizeDirectory, fsync(directory) != 0 {
            throw radarFailure("radar replay stage directory synchronization failed")
        }
    }

    private static func privateOwned(_ descriptor: Int32, type: mode_t, uid: uid_t) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == type && info.st_mode & 0o077 == 0 && info.st_uid == uid
    }
}
