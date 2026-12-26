import Darwin
import Foundation
import SpaceGuardCore

/// 仅用于用户在正式单 App 页面确认的一个安装副本。不能替代通用清理适配器。
package struct SingleAppTrashAdapter: TrashAdapting {
    private let item: OperationManifestItem
    private let parent: FileIdentity
    private let deadline: ContinuousClock.Instant
    private let verifyBundle: @Sendable () throws -> Void

    /// 仅传递本次调用的失败类别与错误码（不含路径、原文、附加信息）；不改变授权、对账或重试行为。
    package enum Failure: Sendable {
        case installationChanged
        case parentAccess(Int32)
        case systemTrash(NSError)
    }

    private let onFailure: @Sendable (Failure) -> Void
    private let trash: @Sendable (URL) throws -> URL?

    package init(
        manifest: OperationManifest, parent: FileIdentity, deadline: ContinuousClock.Instant,
        onFailure: @escaping @Sendable (Failure) -> Void = { _ in },
        verifyBundle: @escaping @Sendable () throws -> Void
    ) throws {
        try self.init(manifest: manifest, parent: parent, deadline: deadline, onFailure: onFailure, verifyBundle: verifyBundle) { url in
            var destination: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
            return destination as URL?
        }
    }

    init(
        manifest: OperationManifest, parent: FileIdentity, deadline: ContinuousClock.Instant,
        onFailure: @escaping @Sendable (Failure) -> Void = { _ in },
        verifyBundle: @escaping @Sendable () throws -> Void,
        trash: @escaping @Sendable (URL) throws -> URL?
    ) throws {
        _ = try PreflightVerifier().staticPreflight(manifest: manifest)
        guard manifest.operationType == .uninstall, manifest.items.count == 1,
              let item = manifest.items.first, item.fileType == .directory, item.riskLevel == .r3,
              item.modifiedAt != nil, item.canonicalPath.lowercased().hasSuffix(".app"),
              parent.isConfirmed, parent.volumeID == item.identity.volumeID, parent != item.identity else {
            throw SpaceGuardError.invalidPath(path: "", reason: "只允许一项已核实的 R3 应用本体")
        }
        self.item = item
        self.parent = parent
        self.deadline = deadline
        self.verifyBundle = verifyBundle
        self.onFailure = onFailure
        self.trash = trash
    }

    package func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.invalidPath(path: verifiedPath, reason: "不接受按路径卸载")
    }

    /// 末次 await 之后重读安装信息及五元组。系统 URL 接口不是源身份原子比较并移动。
    package func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        let url = URL(fileURLWithPath: resolvedPath, isDirectory: true)
        guard item == verifiedItem, item.canonicalPath.utf8.elementsEqual(resolvedPath.utf8),
              verifiedItem.canonicalPath.utf8.elementsEqual(resolvedPath.utf8),
              !Task.isCancelled, ContinuousClock.now < deadline else { throw SpaceGuardError.cancelled }
        do {
            try verifyBundle()
            let current = try Self.inspect(url)
            guard current.parent == parent, item.identity == current.identity,
                  current.bytes == item.logicalBytes, current.modifiedAt == item.modifiedAt else {
                throw SpaceGuardError.toctouMismatch(path: resolvedPath, reason: "应用或其父目录已改变")
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { throw SpaceGuardError.cancelled }
        } catch {
            switch error as? SpaceGuardError {
            case .toctouMismatch: onFailure(.installationChanged)
            case let .systemCallFailed(operation, _, code) where operation == Self.parentOperation:
                onFailure(.parentAccess(code))
            default: break
            }
            throw error
        }
        let destination: URL?
        do {
            destination = try trash(url)
        } catch {
            let ns = error as NSError
            let domain = ns.domain == NSPOSIXErrorDomain || ns.domain == NSCocoaErrorDomain ? ns.domain : ""
            onFailure(.systemTrash(NSError(domain: domain, code: ns.code)))
            throw SpaceGuardError.storageError(reason: "系统未确认移动，停止并保留待核实记录")
        }
        var moved = stat()
        var original = stat()
        guard let destination, destination.isFileURL, destination.host?.isEmpty != false,
              lstat(destination.path, &moved) == 0, moved.st_mode & S_IFMT == S_IFDIR,
              PosixReadOnlyTargetProbe.fileIdentity(from: moved) == item.identity,
              lstat(resolvedPath, &original) == -1, errno == ENOENT else {
            throw SpaceGuardError.storageError(reason: "无法同时核实系统返回的对象和原位置")
        }
        return destination.path
    }

    package static let parentOperation = "uninstall.parentAccess"

    /// 供生成清单、二次确认及最终执行点共用，不读取相关数据目录。
    package static func inspect(_ url: URL) throws -> (
        parent: FileIdentity, identity: FileIdentity, bytes: Int64, modifiedAt: Date
    ) {
        let path = url.path
        let folder = url.deletingLastPathComponent().path
        var parent = stat()
        var app = stat()
        var mount = statfs()
        guard url.isFileURL, url.host?.isEmpty != false, !path.utf8.contains(0),
              let resolved = realpath(path, nil) else { throw SpaceGuardError.invalidPath(path: path, reason: "无效路径") }
        defer { free(resolved) }
        let restricted = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS | SF_RESTRICTED)
        guard String(cString: resolved).utf8.elementsEqual(path.utf8),
              lstat(folder, &parent) == 0, parent.st_mode & S_IFMT == S_IFDIR,
              parent.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw SpaceGuardError.permissionDenied(path: path, errnoCode: EPERM)
        }
        guard access(folder, W_OK | X_OK) == 0 else {
            let code = errno
            throw SpaceGuardError.systemCallFailed(operation: Self.parentOperation, path: folder, errnoCode: code)
        }
        guard statfs(path, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw SpaceGuardError.permissionDenied(path: path, errnoCode: EPERM)
        }
        guard mount.f_flags & UInt32(MNT_RDONLY) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: Self.parentOperation, path: folder, errnoCode: EROFS)
        }
        guard lstat(path, &app) == 0, app.st_mode & S_IFMT == S_IFDIR,
              app.st_uid == geteuid(), app.st_flags & restricted == 0,
              app.st_dev == parent.st_dev, app.st_ino != parent.st_ino else {
            throw SpaceGuardError.permissionDenied(path: path, errnoCode: EPERM)
        }
        return (PosixReadOnlyTargetProbe.fileIdentity(from: parent), PosixReadOnlyTargetProbe.fileIdentity(from: app),
                Int64(app.st_size), PosixReadOnlyTargetProbe.dateFromTimespec(app.st_mtimespec))
    }
}
