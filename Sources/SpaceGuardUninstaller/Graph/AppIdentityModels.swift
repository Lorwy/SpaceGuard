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
