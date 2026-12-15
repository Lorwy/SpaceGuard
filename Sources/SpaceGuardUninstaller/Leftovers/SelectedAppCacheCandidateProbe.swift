import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 仅检查用户缓存根下一个精确名称的目录。结果是显示线索，不是归属、清理或遍历许可。
package struct SelectedAppCacheCandidateProbe: Sendable {
    package enum Outcome: Sendable, Equatable {
        case unavailable, protected, missing, readDenied
        case unverified(path: String)
    }

    private let denylist: HardcodedDenylist

    package init() { self.init(denylist: HardcodedDenylist()) }

    init(denylist: HardcodedDenylist) { self.denylist = denylist }

    package func observe(installation: AppInstallationKey) -> Outcome {
        observe(installation: installation, evidence: nil)
    }

    /// 仅正式列表详情请求受限的后代元数据核对。线索显示与安全操作资格互不替代。
    package func manualCandidate(installation: AppInstallationKey) -> (Outcome, ManualCacheEvidence?) {
        var proof: ManualCacheEvidence?
        let outcome = observe(installation: installation) { proof = $0 }
        guard case .unverified = outcome else { return (outcome, nil) }
        return (outcome, proof)
    }

    /// 只读复核已由调用方验证的规则叶名；不会生成可用于清理的证据。
    package func observeRuleCandidate(installation: AppInstallationKey, leafName: String) -> Outcome {
        let bundle = installation.bundleID
        let bytes = Array(leafName.utf8)
        let prefix = Array((bundle + ".").utf8)
        guard bytes.count <= 255,
              bytes.elementsEqual(bundle.utf8) ||
              (bytes.starts(with: prefix) && Self.isSafeSegment(bytes.dropFirst(prefix.count)))
        else { return .unavailable }
        return observe(installation: installation, leafName: leafName, evidence: nil)
    }

    private static func isSafeSegment(_ bytes: some Collection<UInt8>) -> Bool {
        !bytes.isEmpty && bytes.allSatisfy {
            switch $0 {
            case 45, 48...57, 65...90, 97...122: true
            default: false
            }
        }
    }

    private func observe(
        installation: AppInstallationKey, leafName: String? = nil,
        evidence: ((ManualCacheEvidence?) -> Void)?
    ) -> Outcome {
        let bundle = installation.bundleID
        guard !Task.isCancelled, installation.isValid, bundle.utf8.count <= 255,
              bundle.contains("."),
              bundle.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ Self.isSafeSegment($0.utf8) }),
              let home = denylist.homeDirectory else { return .unavailable }
        let name = leafName ?? bundle
        let parent = home + "/Library/Caches"
        let path = parent + "/" + name
        guard !denylist.isBlocked(path: parent), !denylist.isBlocked(path: path) else { return .protected }
        let url = URL(fileURLWithPath: parent, isDirectory: true)
        do {
            return try DatalessPolicyGuard.withMaterializationDisabled {
                let sampler = try SelectedDirectorySampler(selectedDirectoryURL: url)
                guard let anchor = sampler.historyVolumeIdentity(), !Task.isCancelled else { return .unavailable }
                // 不先 realpath：即使任一祖先在观测后被替换成链接，也不跟随。
                let fd = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                guard fd >= 0 else { return readFailure(errno) }
                defer { _ = Darwin.close(fd) }
                guard identity(fd) == anchor.rootIdentity, exactPath(fd, parent) else { return .unavailable }
                let result = check(name, path: path, parent: fd, root: anchor.rootIdentity,
                                   installation: installation, evidence: evidence)
                // 持有的句柄不能证明名字仍指向同一对象；重新从根验证命名空间。
                guard !Task.isCancelled,
                      try SelectedDirectorySampler(selectedDirectoryURL: url).historyVolumeIdentity() == anchor,
                      exactPath(fd, parent),
                      !Task.isCancelled else { return .unavailable }
                return result
            }
        } catch SpaceGuardError.permissionDenied(_, let code) {
            return readFailure(code)
        } catch { return .unavailable }
    }

    private func readFailure(_ code: Int32) -> Outcome {
        code == EACCES || code == EPERM ? .readDenied : .unavailable
    }

    private func check(_ name: String, path: String, parent: Int32, root: FileIdentity,
                       installation: AppInstallationKey, evidence: ((ManualCacheEvidence?) -> Void)?) -> Outcome {
        var entry = stat()
        guard fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            guard code == ENOENT else { return readFailure(code) }
            guard !Task.isCancelled,
                  fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
            else { return .unavailable }
            return .missing
        }
        guard let expected = directory(entry), expected.volumeID == root.volumeID,
              expected != root, !Task.isCancelled else { return .unavailable }
        let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard child >= 0 else { return readFailure(errno) }
        defer { _ = Darwin.close(child) }
        var volume = statfs()
        guard identity(child) == expected,
              fstatfs(child, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              exactPath(child, path),
              fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, directory(entry) == expected,
              !Task.isCancelled else { return .unavailable }
        evidence?(ManualCacheEvidence(installation: installation, parent: root, identity: expected, path: path,
                                      parentFD: parent, childFD: child, denylist: denylist))
        guard exactPath(child, path), fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              directory(entry) == expected else { return .unavailable }
        return .unverified(path: path)
    }

    private func exactPath(_ fd: Int32, _ path: String) -> Bool {
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let status = bytes.withUnsafeMutableBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return fcntl(fd, F_GETPATH, base)
        }
        guard status == 0, let end = bytes.firstIndex(of: 0) else { return false }
        return bytes[..<end].elementsEqual(path.utf8)
    }

    private func identity(_ fd: Int32) -> FileIdentity? {
        var info = stat()
        return Darwin.fstat(fd, &info) == 0 ? directory(info) : nil
    }

    private func directory(_ info: stat) -> FileIdentity? {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_dev != 0, info.st_ino != 0 else { return nil }
        return FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
    }
}
