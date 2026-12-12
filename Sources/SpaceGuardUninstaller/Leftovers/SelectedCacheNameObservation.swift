import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 未来只由用户分别确认 App 与目录的宿主创建；实例只观察一次，不授予权限或归属。
package actor SelectedCacheNameObservation {
    package struct RootObservation: Equatable, Sendable {
        package let path: String
        package let identity: FileIdentity
        package let volumeUUID: UUID

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity == rhs.identity && lhs.volumeUUID == rhs.volumeUUID
                && lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }
    }

    package struct NameObservation: Equatable, Sendable {
        package let generation: UUID
        package let root: RootObservation
        /// 本次单层枚举实际返回的子目录身份；不能当作后续操作的授权。
        package let identity: FileIdentity
        /// 这些标签仅描述观测时的名字与范围，不绑定未来对该路径的操作。
        package let name: String
        package let path: String
    }

    package enum Outcome: Equatable, Sendable {
        case unavailable, incomplete, invalidated, cancelled, empty, protected
        case unverifiedNameMatch(NameObservation)
    }

    struct ListingEntry: Sendable {
        let name: String
        let path: String
        let identity: FileIdentity
        let fileType: FileEntryType
        let isLocalAccessible: Bool
    }

    struct Session: Sendable {
        let observeRoot: @Sendable () -> RootObservation?
        let listDirectChildren: @Sendable () -> [ListingEntry]?
    }

    private let bundleID: String?
    private let directory: URL?
    private let denylist: HardcodedDenylist
    private let open: @Sendable (URL) throws -> Session
    private var consumed = false

    package init(confirmedBundleID: String?, confirmedDirectory: URL?) {
        self.init(
            bundleID: confirmedBundleID, directory: confirmedDirectory,
            denylist: HardcodedDenylist(), open: Self.openDefaultSampler
        )
    }

    init(
        bundleID: String?, directory: URL?, denylist: HardcodedDenylist,
        open: @escaping @Sendable (URL) throws -> Session
    ) {
        self.bundleID = bundleID
        self.directory = directory
        self.denylist = denylist
        self.open = open
    }

    package func observe() -> Outcome {
        guard !consumed else { return .invalidated }
        consumed = true
        guard !Task.isCancelled else { return .cancelled }
        guard let bundleID, Self.isBundleIdentifier(bundleID), let directory, directory.isFileURL,
              directory.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true,
              let home = denylist.homeDirectory else { return .unavailable }
        let rootPath = home + "/Library/Caches"
        guard directory.path.utf8.elementsEqual(rootPath.utf8),
              !denylist.isBlocked(path: rootPath, isDirectory: true) else { return .unavailable }
        // 在打开目录或枚举前仅用硬编码保护规则对预期候选路径做词法拦截，命中时不携带路径或存在性证据。
        let expectedCandidatePath = rootPath + "/" + bundleID
        guard !denylist.isBlocked(path: expectedCandidatePath, isDirectory: true) else {
            return .protected
        }

        let session: Session
        do { session = try open(directory) } catch { return Task.isCancelled ? .cancelled : .unavailable }
        guard !Task.isCancelled else { return .cancelled }
        guard let before = session.observeRoot(), before.path.utf8.elementsEqual(rootPath.utf8),
              before.identity.volumeID != 0, before.identity.fileID != 0 else {
            return Task.isCancelled ? .cancelled : .unavailable
        }

        let entries = session.listDirectChildren()
        guard !Task.isCancelled else { return .cancelled }
        let after = session.observeRoot()
        guard !Task.isCancelled else { return .cancelled }
        guard let after, after == before else { return .invalidated }
        // 采信上限；先前底层单层枚举拥有自己的硬上限。
        guard let entries, entries.count <= 4_096 else { return .incomplete }

        var match: ListingEntry?
        for entry in entries {
            guard !Task.isCancelled else { return .cancelled }
            guard entry.identity.volumeID == before.identity.volumeID else { return .incomplete }
            guard entry.name.utf8.elementsEqual(bundleID.utf8) else { continue }
            guard match == nil, entry.path.utf8.elementsEqual((rootPath + "/" + bundleID).utf8) else {
                return .incomplete
            }
            match = entry
        }
        guard !Task.isCancelled else { return .cancelled }
        guard let match else { return .empty }
        guard !denylist.isBlocked(path: match.path, isDirectory: true) else { return .protected }
        guard match.isLocalAccessible, match.identity.fileID != 0,
              match.identity != before.identity, match.fileType != .unknown else { return .incomplete }
        guard match.fileType == .directory else { return .empty }
        return .unverifiedNameMatch(.init(
            generation: UUID(), root: before, identity: match.identity, name: match.name, path: match.path
        ))
    }

    static func openDefaultSampler(_ directory: URL) throws -> Session {
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: directory)
        return Session(
            observeRoot: {
                sampler.historyVolumeIdentity().map {
                    RootObservation(path: $0.rootPath, identity: $0.rootIdentity, volumeUUID: $0.volumeUUID)
                }
            },
            listDirectChildren: {
                guard let entries = try? sampler.listDirectory(at: directory.path, observedAt: Date()).get() else {
                    return nil
                }
                return entries.map {
                    ListingEntry(
                        name: $0.name, path: $0.path, identity: $0.identity, fileType: $0.fileType,
                        isLocalAccessible: $0.datalessState == .local && $0.permissionState == .accessible
                    )
                }
            }
        )
    }

    private static func isBundleIdentifier(_ value: String) -> Bool {
        let bytes = value.utf8
        guard (1...255).contains(bytes.count) else { return false }
        let parts = bytes.split(separator: 46, omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }
    }
}
