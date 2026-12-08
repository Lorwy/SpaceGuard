import Foundation
import SpaceGuardCore

/// 单一、已验证的非根目录范围。UUID 必须来自该设备的 FSEvents 日志，而非 APFS 卷 UUID。
public struct RadarVolumeScope: Codable, Equatable, Sendable {
    public let volumeID: UUID
    public let rootPath: String
    public let deviceRelativePath: String

    public init(volumeID: UUID, rootPath: String, deviceRelativePath: String) throws {
        guard RadarPath.valid(rootPath), RadarPath.valid(deviceRelativePath),
              rootPath.utf8.suffix(deviceRelativePath.utf8.count).elementsEqual(deviceRelativePath.utf8) else {
            throw radarFailure("invalid restricted radar scope")
        }
        self.volumeID = volumeID
        self.rootPath = rootPath
        self.deviceRelativePath = deviceRelativePath
    }

    private enum CodingKeys: String, CodingKey { case volumeID, rootPath, deviceRelativePath }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            volumeID: values.decode(UUID.self, forKey: .volumeID),
            rootPath: values.decode(String.self, forKey: .rootPath),
            deviceRelativePath: values.decode(String.self, forKey: .deviceRelativePath)
        )
    }

    public func contains(_ path: String) -> Bool {
        RadarPath.valid(path) && RadarPath.contains(path, under: rootPath)
    }
}

enum RadarPath {
    static func valid(_ string: String) -> Bool {
        guard string.hasPrefix("/"), string.utf8.count <= 4_096 else { return false }
        return string.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
                && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        } && string.utf8.count > 1
    }

    static func contains(_ path: String, under root: String) -> Bool {
        path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root + "/").utf8)
    }
}

public enum RadarResumeMode: Equatable, Sendable {
    case fromNow
    /// 直接用于 FSEvents 的排除式 sinceWhen；必要时由检查点回退一格以补全同 ID 的事件。
    case after(UInt64)
}

public enum RadarLossReason: String, Codable, Equatable, Sendable {
    case nativeOverflow, eventIDsWrapped, rootChanged, volumeInterrupted
    case consumerBackpressure, invalidEvent, checkpointMissing, checkpointUnwritable, unexpectedStop
    case stoppedWithPending
}

/// 仅表示待复核路径，不表达创建、移动或删除这些未经快照确认的结论。
public struct RadarChange: Codable, Equatable, Hashable, Sendable {
    public let eventID: UInt64
    public let path: String

    public init(eventID: UInt64, path: String) {
        self.eventID = eventID
        self.path = path
    }
}

public enum RadarSignal: Equatable, Sendable {
    case changes([RadarChange])
    case historyLost(RadarLossReason)
}

/// 由调用方从已确认范围和同一物理字节口径取得的快照，不是把事件按数量估算写入。
public struct RadarDirectorySample: Equatable, Sendable {
    public let path: String
    public let time: Date
    public let allocatedBytes: Int64

    public init(path: String, time: Date, allocatedBytes: Int64) {
        self.path = path
        self.time = time
        self.allocatedBytes = allocatedBytes
    }
}

public struct RadarWindowConfiguration: Equatable, Sendable {
    public static let standard = Self(threshold: 200_000_000, duration: 120, maximumPaths: 128, samplesPerPath: 64)

    let threshold: Int64
    let duration: TimeInterval
    let maximumPaths: Int
    let samplesPerPath: Int

    public init(thresholdBytes: Int64, windowSeconds: TimeInterval, maximumPaths: Int = 128, samplesPerPath: Int = 64) throws {
        guard thresholdBytes > 0, windowSeconds.isFinite, (1...86_400).contains(windowSeconds),
              (1...256).contains(maximumPaths), (2...128).contains(samplesPerPath) else {
            throw radarFailure("invalid radar sampling bounds")
        }
        self.init(threshold: thresholdBytes, duration: windowSeconds, maximumPaths: maximumPaths, samplesPerPath: samplesPerPath)
    }

    private init(threshold: Int64, duration: TimeInterval, maximumPaths: Int, samplesPerPath: Int) {
        self.threshold = threshold
        self.duration = duration
        self.maximumPaths = maximumPaths
        self.samplesPerPath = samplesPerPath
    }
}

/// 注入的本机观测；持有句柄只算线索，不等同写入者。无证据时保留未知，不主动扫描任何进程。
public struct RadarProcessHint: Codable, Equatable, Sendable {
    public let pid: Int32
    public let name: String?
    public let ancestorPIDs: [Int32]?

    public init(pid: Int32, name: String? = nil, ancestorPIDs: [Int32]? = nil) throws {
        self.pid = pid
        self.name = name
        self.ancestorPIDs = ancestorPIDs
        guard isValid else { throw radarFailure("invalid local radar process evidence") }
    }

    var isValid: Bool {
        pid > 0 && (name.map { !$0.isEmpty && $0.utf8.count <= 256 && !$0.utf8.contains(0) } ?? true)
            && (ancestorPIDs.map { $0.count <= 16 && $0.allSatisfy { $0 > 0 } } ?? true)
    }
}

public enum RadarAttribution: Codable, Equatable, Sendable {
    case unknown
    case openHandleObserved(RadarProcessHint)
}

/// 持久的事件 ID 用于将来幂等交给正式账本；不要在扫描确认前依据雷达记录更新文件存在性。
public struct RadarBurstWrite: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let observedAt: Date
    public let windowStartedAt: Date
    public let increaseBytes: Int64
    public let attribution: RadarAttribution
}

public struct RadarProgress: Equatable, Sendable {
    public let generation: UUID
    public let lastEventID: UInt64?
    public let pendingChanges: [RadarChange]
    public let requiresRescan: RadarLossReason?
    public let resumeMode: RadarResumeMode?
    public let recentBursts: [RadarBurstWrite]
}

public struct RadarIngestResult: Equatable, Sendable {
    public let progress: RadarProgress
    public let newBursts: [RadarBurstWrite]
}

func radarFailure(_ reason: String) -> SpaceGuardError { .storageError(reason: reason) }
