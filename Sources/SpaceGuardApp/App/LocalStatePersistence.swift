import Darwin
import Foundation
import os
import SpaceGuardCore
import SpaceGuardScanner

/// SpaceGuard 本地状态落盘路径与测试环境判定工具。
enum LocalStateStorageLayout {
    static let defaultDirectoryName = "SpaceGuard"
    static let stateSubdirectoryName = "State"
    static let burstRadarFilename = "burst-radar-state.v1.lzfse"
    static let spaceReclaimFilename = "space-reclaim-state.v1.lzfse"

    /// 是否处于 XCTest 单元测试运行环境；测试环境下默认不触碰真实用户 Application Support。
    static var isRunningUnderUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// 构造默认状态持久化目录：`~/Library/Application Support/SpaceGuard/State`。
    static func defaultStateDirectory(
        supportURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> URL? {
        supportURL?
            .appendingPathComponent(defaultDirectoryName, isDirectory: true)
            .appendingPathComponent(stateSubdirectoryName, isDirectory: true)
    }
}

/// 原生 LZFSE 压缩 + 原子写盘（0700 目录 / 0600 文件 / 防符号链接 / 上限保护）存储引擎。
final class AtomicCompressedFileStore<Payload: Codable & Sendable>: @unchecked Sendable {
    private static var maxCompressedFileBytes: Int { 16 * 1024 * 1024 }
    private static var maxDecompressedBytes: Int { 64 * 1024 * 1024 }

    let fileURL: URL
    private let writeQueue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock<Void>(initialState: ())

    init(fileURL: URL, labelSuffix: String) {
        self.fileURL = fileURL
        self.writeQueue = DispatchQueue(
            label: "com.lorwy.spaceguard.persistence.\(labelSuffix)",
            qos: .utility
        )
    }

    /// 同步读取并反序列化落盘快照；文件不存在、损坏、为符号链接或超大小上限时安全返回 `nil`。
    func load() -> Payload? {
        stateLock.withLock {
            Self.readPayload(from: fileURL)
        }
    }

    /// 后台串行压缩并原子写入磁盘，不阻塞主线程 UI。
    func saveAsync(_ payload: Payload) {
        let targetURL = fileURL
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                Self.writePayload(payload, to: targetURL)
            }
        }
    }

    /// 同步刷盘（用于应用退出前或单元测试确定性验证，等待队列中历史写入后再写入最新状态）。
    func saveSynchronously(_ payload: Payload) {
        let targetURL = fileURL
        writeQueue.sync {
            stateLock.withLock {
                Self.writePayload(payload, to: targetURL)
            }
        }
    }

    /// 后台串行删除持久化文件。
    func clearAsync() {
        let targetURL = fileURL
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                Self.removeFileIfRegular(at: targetURL)
            }
        }
    }

    /// 同步删除持久化文件（供单元测试或显式重置调用）。
    func clearSynchronously() {
        let targetURL = fileURL
        writeQueue.sync {
            stateLock.withLock {
                Self.removeFileIfRegular(at: targetURL)
            }
        }
    }

    // MARK: - 底层原子 I/O

    private static func readPayload(from url: URL) -> Payload? {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return nil }
        // 拒绝符号链接与非普通文件，防止状态目录被外部替换
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard info.st_size > 0, info.st_size <= maxCompressedFileBytes else { return nil }

        guard let compressed = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return nil
        }
        guard compressed.count <= maxCompressedFileBytes else { return nil }

        guard let decompressedNS = try? (compressed as NSData).decompressed(using: .lzfse) else {
            return nil
        }
        let decompressed = decompressedNS as Data
        guard decompressed.count <= maxDecompressedBytes else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(Payload.self, from: decompressed)
    }

    private static func writePayload(_ payload: Payload, to url: URL) {
        let directory = url.deletingLastPathComponent()
        guard ensureSecureDirectory(directory) else { return }

        // 若目标路径已存在且不是普通文件（如被恶意改为符号链接），直接拒绝写入
        var existingStat = stat()
        if Darwin.lstat(url.path, &existingStat) == 0,
           (existingStat.st_mode & S_IFMT) != S_IFREG {
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let jsonData = try? encoder.encode(payload),
              jsonData.count <= maxDecompressedBytes,
              let compressedNS = try? (jsonData as NSData).compressed(using: .lzfse) else {
            return
        }
        let compressed = compressedNS as Data
        guard compressed.count <= maxCompressedFileBytes else { return }

        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }

        var succeeded = false
        defer {
            _ = Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        let writtenOK = compressed.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if wrote <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += wrote
            }
            return true
        }
        guard writtenOK else { return }
        _ = Darwin.fsync(fd)

        if Darwin.rename(tempURL.path, url.path) == 0 {
            succeeded = true
        }
    }

    static func ensureSecureDirectory(_ directory: URL) -> Bool {
        let fm = FileManager.default
        let parent = directory.deletingLastPathComponent()
        var parentStat = stat()
        if Darwin.lstat(parent.path, &parentStat) == 0,
           (parentStat.st_mode & S_IFMT) != S_IFDIR {
            return false
        }
        if !fm.fileExists(atPath: directory.path) {
            do {
                try fm.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return false
            }
        }
        var dirStat = stat()
        guard Darwin.lstat(directory.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        if Darwin.lstat(parent.path, &parentStat) != 0 || (parentStat.st_mode & S_IFMT) != S_IFDIR {
            return false
        }
        return true
    }

    static func removeFileIfRegular(at url: URL) {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        _ = Darwin.unlink(url.path)
    }
}

// MARK: - 暴增雷达持久化契约

/// 暴增雷达可落盘快照（保存原始基线、最新快照、已确认低水位标记、告警历史与退出前监控态）。
struct PersistedBurstRadarState: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let savedAt: Date
    let targetRootPath: String
    let targetVolumeUUID: UUID?
    let targetRootIdentity: FileIdentity
    let activeDepth: Int
    let baselineSnapshot: CompactVolumeSnapshot
    let latestSnapshot: CompactVolumeSnapshot
    let acknowledgedBaselineByPath: [String: Int64]
    let alertTimeline: [BurstAlertRecord]
    let lastAlertDeltaByPath: [String: Int64]
    let wasMonitoring: Bool

    init(
        schemaVersion: Int = PersistedBurstRadarState.currentSchemaVersion,
        savedAt: Date = Date(),
        targetRootPath: String,
        targetVolumeUUID: UUID?,
        targetRootIdentity: FileIdentity,
        activeDepth: Int,
        baselineSnapshot: CompactVolumeSnapshot,
        latestSnapshot: CompactVolumeSnapshot,
        acknowledgedBaselineByPath: [String: Int64],
        alertTimeline: [BurstAlertRecord],
        lastAlertDeltaByPath: [String: Int64],
        wasMonitoring: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.targetRootPath = targetRootPath
        self.targetVolumeUUID = targetVolumeUUID
        self.targetRootIdentity = targetRootIdentity
        self.activeDepth = activeDepth
        self.baselineSnapshot = baselineSnapshot
        self.latestSnapshot = latestSnapshot
        self.acknowledgedBaselineByPath = acknowledgedBaselineByPath
        self.alertTimeline = alertTimeline
        self.lastAlertDeltaByPath = lastAlertDeltaByPath
        self.wasMonitoring = wasMonitoring
    }
}

protocol BurstRadarStateStoring: Sendable {
    func load() -> PersistedBurstRadarState?
    func saveAsync(_ state: PersistedBurstRadarState)
    func saveSynchronously(_ state: PersistedBurstRadarState)
    func clear()
}

final class DiskBurstRadarStateStore: BurstRadarStateStoring, @unchecked Sendable {
    private let fileStore: AtomicCompressedFileStore<PersistedBurstRadarState>

    init(fileURL: URL) {
        self.fileStore = AtomicCompressedFileStore(fileURL: fileURL, labelSuffix: "burst-radar")
    }

    func load() -> PersistedBurstRadarState? {
        guard let decoded = fileStore.load(),
              decoded.schemaVersion == PersistedBurstRadarState.currentSchemaVersion else {
            return nil
        }
        return decoded
    }

    func saveAsync(_ state: PersistedBurstRadarState) {
        fileStore.saveAsync(state)
    }

    func saveSynchronously(_ state: PersistedBurstRadarState) {
        fileStore.saveSynchronously(state)
    }

    func clear() {
        fileStore.clearAsync()
    }
}

final class InMemoryBurstRadarStateStore: BurstRadarStateStoring, @unchecked Sendable {
    private let stateLock = OSAllocatedUnfairLock<PersistedBurstRadarState?>(initialState: nil)

    init(initial: PersistedBurstRadarState? = nil) {
        stateLock.withLock { $0 = initial }
    }

    func load() -> PersistedBurstRadarState? {
        stateLock.withLock { $0 }
    }

    func saveAsync(_ state: PersistedBurstRadarState) {
        stateLock.withLock { $0 = state }
    }

    func saveSynchronously(_ state: PersistedBurstRadarState) {
        stateLock.withLock { $0 = state }
    }

    func clear() {
        stateLock.withLock { $0 = nil }
    }
}

// MARK: - 空间释放持久化契约

/// 空间释放可落盘快照（保存完整扫描结果、冻结直属文件清单、阈值与分类折叠偏好；历史恢复仅供只读预览，清理前需重新扫描）。
/// - v1 → v2 迁移：v2 要求冻结清单与大文件均携带逻辑长度及纳秒修改戳；旧 v1 快照在读取时显式失效并异步清除，绝不把旧缓存当实时证据使用。
struct PersistedSpaceReclaimState: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let savedAt: Date
    let thresholdBytes: Int64
    let customLargeScanRootPath: String?
    let collapsedCategories: [ReclaimCategory]
    let scanResult: SpaceReclaimScanResult

    init(
        schemaVersion: Int = PersistedSpaceReclaimState.currentSchemaVersion,
        savedAt: Date = Date(),
        thresholdBytes: Int64,
        customLargeScanRootPath: String?,
        collapsedCategories: [ReclaimCategory],
        scanResult: SpaceReclaimScanResult
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.thresholdBytes = thresholdBytes
        self.customLargeScanRootPath = customLargeScanRootPath
        self.collapsedCategories = collapsedCategories
        self.scanResult = scanResult
    }
}

protocol SpaceReclaimStateStoring: Sendable {
    func load() -> PersistedSpaceReclaimState?
    func saveAsync(_ state: PersistedSpaceReclaimState)
    func saveSynchronously(_ state: PersistedSpaceReclaimState)
    func clear()
}

final class DiskSpaceReclaimStateStore: SpaceReclaimStateStoring, @unchecked Sendable {
    private let history: ReclaimHistory
    private let queue = DispatchQueue(label: "com.lorwy.spaceguard.reclaim-history", qos: .utility)
    private let legacy: AtomicCompressedFileStore<PersistedSpaceReclaimState>

    init(fileURL: URL) {
        history = ReclaimHistory(url: fileURL.appendingPathExtension("sqlite"))
        legacy = AtomicCompressedFileStore(fileURL: fileURL, labelSuffix: "space-reclaim")
    }

    func load() -> PersistedSpaceReclaimState? {
        queue.sync {
            let value = FileManager.default.fileExists(atPath: history.url.path) ? try? history.load() : legacy.load()
            return value?.schemaVersion == PersistedSpaceReclaimState.currentSchemaVersion ? value : nil
        }
    }

    private func save(_ state: PersistedSpaceReclaimState) {
        do {
            try history.save(state)
            legacy.clearSynchronously()
        } catch { NSLog("[Reclaim] history write failed: %@", String(describing: error)) }
    }

    func saveAsync(_ state: PersistedSpaceReclaimState) {
        queue.async { self.save(state) }
    }

    func saveSynchronously(_ state: PersistedSpaceReclaimState) {
        queue.sync { save(state) }
    }

    func clear() {
        queue.async {
            self.legacy.clearSynchronously()
            AtomicCompressedFileStore<PersistedSpaceReclaimState>.removeFileIfRegular(at: self.history.url)
        }
    }
}

final class InMemorySpaceReclaimStateStore: SpaceReclaimStateStoring, @unchecked Sendable {
    private let stateLock = OSAllocatedUnfairLock<PersistedSpaceReclaimState?>(initialState: nil)

    init(initial: PersistedSpaceReclaimState? = nil) {
        stateLock.withLock { $0 = initial }
    }

    func load() -> PersistedSpaceReclaimState? {
        stateLock.withLock { $0 }
    }

    func saveAsync(_ state: PersistedSpaceReclaimState) {
        stateLock.withLock { $0 = state }
    }

    func saveSynchronously(_ state: PersistedSpaceReclaimState) {
        stateLock.withLock { $0 = state }
    }

    func clear() {
        stateLock.withLock { $0 = nil }
    }
}

extension LocalStateStorageLayout {
    static func defaultBurstRadarStore(supportURL: URL?) -> any BurstRadarStateStoring {
        guard !isRunningUnderUnitTests,
              let dir = defaultStateDirectory(supportURL: supportURL) else {
            return InMemoryBurstRadarStateStore()
        }
        return DiskBurstRadarStateStore(fileURL: dir.appendingPathComponent(burstRadarFilename))
    }

    static func defaultSpaceReclaimStore(supportURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first) -> any SpaceReclaimStateStoring {
        guard !isRunningUnderUnitTests,
              let dir = defaultStateDirectory(supportURL: supportURL) else {
            return InMemorySpaceReclaimStateStore()
        }
        return DiskSpaceReclaimStateStore(fileURL: dir.appendingPathComponent(spaceReclaimFilename))
    }
}
