import Foundation
import SpaceGuardCore

public enum AppSignatureState: String, Sendable, Equatable {
    case signed, unsigned, invalid, unknown
}

/// 应用身份按安装副本区分；同 Bundle ID 的两个副本不能合成一个归属节点。
public struct AppIdentity: Sendable, Equatable {
    public let installation: FileIdentity
    public let bundleID: String
    public let teamID: String?
    public let name: String
    public let version: String?
    public let signatureState: AppSignatureState

    public init(
        installation: FileIdentity, bundleID: String, teamID: String? = nil, name: String,
        version: String? = nil, signatureState: AppSignatureState
    ) {
        self.installation = installation
        self.bundleID = bundleID
        self.teamID = teamID
        self.name = name
        self.version = version
        self.signatureState = signatureState
    }
}

/// 应用身份快照所用的真实观测时点；冲突记录只保留安装键与保守占位身份。
package struct AppIdentityObservation: Sendable {
    package let identity: AppIdentity
    package let observedAt: Date?
    package let isConflicted: Bool

    package init(identity: AppIdentity, observedAt: Date?, isConflicted: Bool = false) {
        self.identity = identity
        self.observedAt = observedAt
        self.isConflicted = isConflicted
    }

    var conservativeIdentity: AppIdentity {
        AppIdentity(
            installation: identity.installation, bundleID: identity.bundleID,
            name: identity.bundleID, signatureState: .unknown
        )
    }
}

public enum OwnershipEvidence: String, Sendable, Equatable {
    case installedBy, ownedBy, references, sharedBy, observedWith
}

/// 仅记录归属证据，不判断独占、风险或是否允许移除。
public struct OwnershipEdge: Sendable, Equatable {
    public let fileNodeID: Int64
    public let appIdentityID: Int64
    public let evidence: OwnershipEvidence
    public let confidence: Double
    public let firstSeenAt: Date
    public let lastVerifiedAt: Date

    public init(
        fileNodeID: Int64, appIdentityID: Int64, evidence: OwnershipEvidence, confidence: Double,
        firstSeenAt: Date, lastVerifiedAt: Date
    ) {
        self.fileNodeID = fileNodeID
        self.appIdentityID = appIdentityID
        self.evidence = evidence
        self.confidence = confidence
        self.firstSeenAt = firstSeenAt
        self.lastVerifiedAt = lastVerifiedAt
    }
}

public enum RulePackSource: String, Sendable, Equatable {
    case builtin, local, ota
}

/// 规则定义是只存储的 JSON 对象，规则引擎负责解释和安全校验。
public struct CleanupRule: Sendable, Equatable {
    public let id: String
    public let definitionJSON: String
    public let enabled: Bool

    public init(id: String, definitionJSON: String, enabled: Bool) {
        self.id = id
        self.definitionJSON = definitionJSON
        self.enabled = enabled
    }
}

/// 签名字节只用于留档，存储层不声称验签、校验冲突或授权应用规则。
public struct RulePackVersion: Sendable, Equatable {
    public let version: String
    public let source: RulePackSource
    public let signatureEd25519: Data?
    public let installedAt: Date
    public let isActive: Bool
    public let rollbackEligible: Bool

    public init(
        version: String, source: RulePackSource, signatureEd25519: Data? = nil, installedAt: Date,
        isActive: Bool, rollbackEligible: Bool
    ) {
        self.version = version
        self.source = source
        self.signatureEd25519 = signatureEd25519
        self.installedAt = installedAt
        self.isActive = isActive
        self.rollbackEligible = rollbackEligible
    }
}

public enum OperationStatus: String, Sendable, Equatable {
    case pending, completed, partiallyCompleted, cancelled, failed
}

/// 操作明细状态和实际废纸篓位置是记录，不是对文件操作的许可。
public struct OperationItemOutcome: Sendable, Equatable {
    public let itemID: UUID
    public let status: OperationItemStatus
    public let trashPath: String?
    public let error: String?

    public init(itemID: UUID, status: OperationItemStatus, trashPath: String? = nil, error: String? = nil) {
        self.itemID = itemID
        self.status = status
        self.trashPath = trashPath
        self.error = error
    }
}

public struct StoredOperation: Sendable, Equatable {
    public let manifest: OperationManifest
    public let status: OperationStatus
    public let actualFreedBytes: Int64?
    public let outcomes: [OperationItemOutcome]
}

public enum FileEventKind: String, Sendable, Equatable {
    case change, burstWrite
}

public enum FileEventResolution: String, Sendable, Equatable {
    case pending, resolved, needsRescan
}

/// nil 的父链表示未确认；空数组表示已确认无父节点。只记录调用者提供的证据。
public struct WritingProcess: Sendable, Equatable {
    public struct Ancestor: Sendable, Equatable, Codable {
        public let pid: Int32
        public let name: String?

        public init(pid: Int32, name: String? = nil) {
            self.pid = pid
            self.name = name
        }
    }

    public let pid: Int32
    public let name: String?
    public let parentChain: [Ancestor]?

    public init(pid: Int32, name: String? = nil, parentChain: [Ancestor]? = nil) {
        self.pid = pid
        self.name = name
        self.parentChain = parentChain
    }
}

/// 两类事件共用一张表；突发事件的进程为 nil 时表示未知，不填伪 PID。
public struct FileEvent: Sendable, Equatable {
    public enum Detail: Sendable, Equatable {
        case change(eventID: UInt64, resolution: FileEventResolution)
        case burstWrite(deltaBytes: Int64, windowStartedAt: Date, process: WritingProcess?)
    }

    public let volumeID: UInt64
    public let path: String
    public let observedAt: Date
    public let detail: Detail

    public init(volumeID: UInt64, path: String, observedAt: Date, detail: Detail) {
        self.volumeID = volumeID
        self.path = path
        self.observedAt = observedAt
        self.detail = detail
    }
}

public struct StoredFileEvent: Sendable, Equatable {
    public let id: Int64
    public let event: FileEvent
}
