import Foundation
import SpaceGuardCore

/// 独立应用安装副本复合唯一键，严格按 `(volumeID, fileID, bundleID)` 区分副本。
public struct AppInstallationKey: Sendable, Hashable, Codable {
    public let volumeID: UInt64
    public let fileID: UInt64
    public let bundleID: String

    public var isValid: Bool {
        volumeID != 0 && fileID != 0 && !bundleID.isEmpty
    }

    public init(volumeID: UInt64, fileID: UInt64, bundleID: String) {
        self.volumeID = volumeID
        self.fileID = fileID
        self.bundleID = bundleID
    }

    public init(installation: FileIdentity, bundleID: String) {
        self.volumeID = installation.volumeID
        self.fileID = installation.fileID
        self.bundleID = bundleID
    }
}

/// 本地 `.app` 经安全核实后的基础元数据。
public struct SelectedLocalAppInfo: Sendable, Equatable, Hashable {
    public let name: String
    public let bundleID: String
    public let version: String?

    public init(name: String, bundleID: String, version: String?) {
        self.name = name
        self.bundleID = bundleID
        self.version = version
    }
}

/// 经 `PosixScopedSignalRoot` 单次绑定读取后的应用观测快照。
public struct SelectedLocalAppObservation: Sendable, Equatable {
    public let path: String
    public let installation: AppInstallationKey
    public let info: SelectedLocalAppInfo

    public init(path: String, installation: AppInstallationKey, info: SelectedLocalAppInfo) {
        self.path = path
        self.installation = installation
        self.info = info
    }
}

/// 未核验 `.app` 条目的有界物理身份与状态证据：
/// 用于在扫描阶段与清理执行阶段之间校验同路径未核验应用包是否发生覆盖安装、更新、权限变化或失败类型变化；
/// 仅当物理身份可取得且观测过程无竞态（`hasVerifiableIdentity == true`）时，才允许与扫描期已确认证据比对放行。
public struct UnverifiedAppEvidence: Sendable, Hashable {
    /// 单个本地节点经无跟随 `fstatat`/`fstat` 采集的物理身份与变更戳。
    public struct StatStamp: Sendable, Hashable {
        public let identity: FileIdentity
        public let mode: UInt16
        public let flags: UInt32
        public let size: Int64
        public let ctimeSeconds: Int
        public let ctimeNanoseconds: Int
        public let mtimeSeconds: Int
        public let mtimeNanoseconds: Int

        public init(
            identity: FileIdentity,
            mode: UInt16,
            flags: UInt32,
            size: Int64,
            ctimeSeconds: Int,
            ctimeNanoseconds: Int,
            mtimeSeconds: Int,
            mtimeNanoseconds: Int
        ) {
            self.identity = identity
            self.mode = mode
            self.flags = flags
            self.size = size
            self.ctimeSeconds = ctimeSeconds
            self.ctimeNanoseconds = ctimeNanoseconds
            self.mtimeSeconds = mtimeSeconds
            self.mtimeNanoseconds = mtimeNanoseconds
        }
    }

    /// 导致 `.app` 条目未能核验身份的分类原因。
    public enum Reason: Sendable, Hashable {
        /// `fstatat` 失败，无法取得物理身份证据（不可沿用旧确认）。
        case statFailed(errnoCode: Int32)
        /// 非本地直属实体目录（未核实的符号链接、普通文件替身或云端占位）。
        case nonDirectoryOrDataless
        /// 应用包或内部目录权限受限。
        case bundlePermissionDenied
        /// 应用包结构无效、存在多内包歧义或超过安全枚举上限。
        case bundleInvalidStructure
        /// 读取应用包元数据时底层系统调用返回具体错误码。
        case bundleSystemError(operation: String, errnoCode: Int32)
        /// 其他未能归类的读取错误。
        case bundleUnknownError
        /// 观测前后目录物理身份或状态不一致（疑似并发替换，不可沿用旧确认）。
        case identityMismatch
    }

    public let path: String
    public let reason: Reason
    /// `.app` 入口自身的物理身份与变更戳；为 `nil` 时视为证据不可取得。
    public let entryStamp: StatStamp?
    /// 当 `.app` 为可读本地目录且存在 `Contents` 时的无跟随节点变更戳。
    public let contentsStamp: StatStamp?
    /// 当 `Contents` 为可读本地目录且存在 `Info.plist` 时的无跟随节点变更戳。
    public let infoPlistStamp: StatStamp?
    /// 当 `.app` 为可读本地目录且存在 `Wrapper` 时的无跟随节点变更戳。
    public let wrapperStamp: StatStamp?
    /// 当 `Wrapper` 为可读本地目录且包含唯一内包 `.app` 时的内包文件名。
    public let wrapperInnerAppName: String?
    /// 当 `Wrapper` 包含唯一内包 `.app` 时的无跟随节点变更戳。
    public let wrapperInnerAppStamp: StatStamp?
    /// 当 `Wrapper` 唯一内包为可读本地目录且存在 `Info.plist` 时的无跟随节点变更戳。
    public let wrapperInfoPlistStamp: StatStamp?
    /// 关键身份节点（例如不可读的 `.app`/`Contents`/`Wrapper`/内包，或 `Wrapper` 歧义/超限截断）无法完整取证时为 `true`。
    public let hasIncompleteEvidence: Bool

    /// 仅当取得完整物理身份、关键节点无取证缺口且未发生 `statFailed`/`identityMismatch` 时，才允许与扫描期已确认证据比对。
    public var hasVerifiableIdentity: Bool {
        guard entryStamp != nil, !hasIncompleteEvidence else { return false }
        switch reason {
        case .statFailed, .identityMismatch:
            return false
        case .nonDirectoryOrDataless,
             .bundlePermissionDenied,
             .bundleInvalidStructure,
             .bundleSystemError,
             .bundleUnknownError:
            return true
        }
    }

    public init(
        path: String,
        reason: Reason,
        entryStamp: StatStamp? = nil,
        contentsStamp: StatStamp? = nil,
        infoPlistStamp: StatStamp? = nil,
        wrapperStamp: StatStamp? = nil,
        wrapperInnerAppName: String? = nil,
        wrapperInnerAppStamp: StatStamp? = nil,
        wrapperInfoPlistStamp: StatStamp? = nil,
        hasIncompleteEvidence: Bool = false
    ) {
        self.path = path
        self.reason = reason
        self.entryStamp = entryStamp
        self.contentsStamp = contentsStamp
        self.infoPlistStamp = infoPlistStamp
        self.wrapperStamp = wrapperStamp
        self.wrapperInnerAppName = wrapperInnerAppName
        self.wrapperInnerAppStamp = wrapperInnerAppStamp
        self.wrapperInfoPlistStamp = wrapperInfoPlistStamp
        self.hasIncompleteEvidence = hasIncompleteEvidence
    }
}
