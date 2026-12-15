import AppKit
import Darwin
import Foundation
import SpaceGuardCore

/// 仅能经 #21 账本执行的单个 R3 清理事务。不给宿主暴露可单独调用的移动器。
package enum XcodeCacheTransaction {
    package enum Result: Sendable { case retained, unknown, moved(String) }

    package static func execute(
        manifest: OperationManifest, confirmation: RiskConfirmation, parent: FileIdentity,
        deadline: ContinuousClock.Instant, home: String, support: URL,
        verifyTree: @escaping @Sendable () -> Bool
    ) async -> Result {
        guard manifest.operationType == .cleanup, manifest.items.count == 1, let item = manifest.items.first,
              item.fileType == .directory, item.riskLevel == .r3, item.modifiedAt != nil,
              parent.isConfirmed, parent.volumeID == item.identity.volumeID,
              allowed(item.canonicalPath, home: home, support: support),
              deadline <= ContinuousClock.now.advanced(by: .seconds(60)),
              !Task.isCancelled, ContinuousClock.now < deadline, verifyTree() else { return .retained }
        let authority = AuthorizationAuthority()
        let adapter = XcodeCacheTrashAdapter(item: item, parent: parent, deadline: deadline, verifyTree: verifyTree)
        let authorization: DeletionAuthorization
        let executor: DeletionExecutorActor
        do {
            authorization = try await authority.issue(manifest: manifest, confirmation: confirmation, ttl: 60)
            let database = try databaseURL(support)
            let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: database))
            guard try journal.allRecordsSnapshot().isEmpty else { return .unknown }
            executor = try DeletionExecutorActor(databaseURL: database, authority: authority,
                                                  trashAdapter: adapter, reconciliationJournal: journal)
        } catch { return .retained }
        do {
            let result = try await executor.execute(manifest: manifest, authorization: authorization)
            try await executor.close()
            guard result.pendingReconciliationRecords.isEmpty, result.operation.manifest.id == manifest.id,
                  result.operation.manifest.fingerprint == manifest.fingerprint,
                  result.operation.outcomes.count == 1, let outcome = result.operation.outcomes.first,
                  outcome.itemID == item.id else { return .unknown }
            if outcome.status == .skipped || outcome.status == .toctouMismatch { return .retained }
            guard result.operation.status == .completed, outcome.status == .completed,
                  let destination = outcome.trashPath else { return .unknown }
            return .moved(destination)
        } catch {
            try? await executor.close()
            return .unknown
        }
    }

    private static func allowed(_ path: String, home: String, support: URL) -> Bool {
        let fm = FileManager.default
        if !home.utf8.elementsEqual(fm.homeDirectoryForCurrentUser.path.utf8) {
            #if DEBUG
            let prefix = "/private/tmp/SG471-"
            guard home.hasPrefix(prefix), UUID(uuidString: String(home.dropFirst(prefix.count))) != nil,
                  support.path == home + "/Support" else { return false }
            #else
            return false
            #endif
        } else {
            guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  appSupport.path.utf8.elementsEqual(support.path.utf8) else { return false }
        }
        let root = home + "/Library/Developer/Xcode/DerivedData/"
        guard path.utf8.starts(with: root.utf8), !path.utf8.contains(0) else { return false }
        let parts = path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false)
        if parts == ["ModuleCache.noindex"] { return true }
        if parts.count == 2, parts[1] == "Index.noindex" { return isProjectFolder(parts[0]) }
        if parts.count == 7,
           parts[1] == "Build",
           parts[2] == "Intermediates.noindex",
           parts[6] == "Objects-normal" {
            return isProjectFolder(parts[0])
                && isSafeBuildComponent(parts[3], requireBuildSuffix: true)
                && isSafeBuildComponent(parts[4], requireBuildSuffix: false)
                && isSafeBuildComponent(parts[5], requireBuildSuffix: true)
        }
        return false
    }

    private static let blockedNames: Set<Substring> = [
        "SourcePackages", "checkouts", "Archives", "ArchiveIntermediates",
        "Settings", "Pods", "Products", "Carthage", "node_modules"
    ]

    private static func isSafeBuildComponent(_ name: Substring, requireBuildSuffix: Bool) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasPrefix("-"), !blockedNames.contains(name),
              name.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || [32, 43, 45, 46, 95].contains($0)
              })
        else { return false }
        if requireBuildSuffix {
            return name.hasSuffix(".build") && name.count > ".build".count
        }
        return true
    }

    private static func isProjectFolder(_ name: Substring) -> Bool {
        guard !name.hasPrefix("."), !name.hasPrefix("-"),
              let separator = name.lastIndex(of: "-"), separator != name.startIndex else { return false }
        let suffix = name[name.index(after: separator)...]
        guard suffix.utf8.count == 28, suffix.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
        return name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [32, 45, 46, 95].contains($0)
        }
    }

    /// 只在最后确认后建私有账本；不接受软链、共享目录和外部硬链接。
    private static func databaseURL(_ support: URL) throws -> URL {
        let error = SpaceGuardError.storageError(reason: "无法核实开发缓存操作账本")
        let folder = support.appendingPathComponent("SpaceGuard-XcodeCache", isDirectory: true)
        let db = folder.appendingPathComponent("operations.sqlite3")
        let fd = Darwin.open(support.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw error }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              mkdirat(fd, folder.lastPathComponent, 0o700) == 0 || errno == EEXIST,
              fstatat(fd, folder.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0, info.st_uid == geteuid()
        else { throw error }
        for suffix in ["", "-wal", "-shm", "-journal", ".reconciliation.json", ".reconciliation.json.lock"] {
            if lstat(db.path + suffix, &info) < 0 {
                guard errno == ENOENT else { throw error }
            } else {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw error }
            }
        }
        return db
    }
}

private struct XcodeCacheTrashAdapter: TrashAdapting {
    let item: OperationManifestItem
    let parent: FileIdentity
    let deadline: ContinuousClock.Instant
    let verifyTree: @Sendable () -> Bool

    func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.invalidPath(path: "", reason: "不允许按路径清理")
    }

    /// 在最后一次挂起之后重核树、目录、父身份及五元组。系统 URL 移动不是原子身份比较。
    func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        guard verifiedItem == item, item.canonicalPath.utf8.elementsEqual(resolvedPath.utf8),
              verifiedItem.canonicalPath.utf8.elementsEqual(resolvedPath.utf8),
              ContinuousClock.now < deadline, !Task.isCancelled, verifyTree() else { throw SpaceGuardError.cancelled }
        let url = URL(fileURLWithPath: resolvedPath, isDirectory: true)
        let live = try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            try SingleAppTrashAdapter.inspect(url)
        }
        guard live.identity == item.identity, live.parent == parent,
              live.bytes == item.logicalBytes, live.modifiedAt == item.modifiedAt,
              NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dt.Xcode").isEmpty,
              ContinuousClock.now < deadline, !Task.isCancelled else { throw SpaceGuardError.cancelled }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        var moved = stat()
        var source = stat()
        guard let target = destination as URL?, target.isFileURL, target.host?.isEmpty != false,
              lstat(target.path, &moved) == 0, moved.st_mode & S_IFMT == S_IFDIR,
              PosixReadOnlyTargetProbe.fileIdentity(from: moved) == item.identity,
              lstat(resolvedPath, &source) == -1, errno == ENOENT else {
            throw SpaceGuardError.storageError(reason: "系统废纸篓去向或原址待核实")
        }
        return target.path
    }
}
