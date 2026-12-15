import Darwin
import Foundation
import SpaceGuardCore

/// 只枚举 Xcode 标准目录。候选包含本次扫描的完整元数据，不包含文件内容或执行权限。
package struct XcodeCacheInventory: Sendable {
    package enum Kind: Sendable, Equatable {
        case moduleCache, projectIndex, buildObjects
    }

    package struct Row: Identifiable, Sendable {
        package let id = UUID()
        package let path: String
        package let kind: Kind
        package let evidence: Evidence?
    }

    package struct ScanOutput: Sendable {
        package let rows: [Row]
        package let buildObjectsIncomplete: Bool
    }

    package struct Evidence: Sendable, Equatable {
        package let item: OperationManifestItem
        package let parent: FileIdentity
        package let allocated: Int64
        fileprivate let kind: Kind
        fileprivate let root: FileIdentity
        fileprivate let ancestors: [FileIdentity]
        fileprivate let tree: [Data: Stamp]
    }

    fileprivate struct Stamp: Sendable, Equatable {
        let inode: UInt64
        let mode: mode_t
        let size, blocks: Int64
        let mtime, mnano, ctime, cnano: Int

        init(_ s: stat) {
            inode = s.st_ino
            mode = s.st_mode
            size = s.st_size
            blocks = s.st_blocks
            mtime = s.st_mtimespec.tv_sec
            mnano = s.st_mtimespec.tv_nsec
            ctime = s.st_ctimespec.tv_sec
            cnano = s.st_ctimespec.tv_nsec
        }
    }

    package let home: String
    private let age: TimeInterval
    private let objectRowLimit: Int
    private let objectScanLimit: Int
    private let objectTreeLimit: Int
    private var root: String { home + "/Library/Developer/Xcode/DerivedData" }
    private static let flags = O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RDONLY

    package init() {
        home = FileManager.default.homeDirectoryForCurrentUser.path
        age = 900
        objectRowLimit = 128
        objectScanLimit = 2048
        objectTreeLimit = 120_000
    }

    #if DEBUG
    package init?(
        fixture: URL, age: TimeInterval = 900,
        objectRowLimit: Int = 128, objectScanLimit: Int = 2048, objectTreeLimit: Int = 120_000
    ) {
        let prefix = "/private/tmp/SG471-"
        guard fixture.path.hasPrefix(prefix), UUID(uuidString: String(fixture.path.dropFirst(prefix.count))) != nil,
              age >= 0, objectRowLimit >= 1, objectScanLimit >= 1, objectTreeLimit >= 1 else { return nil }
        home = fixture.path
        self.age = age
        self.objectRowLimit = objectRowLimit
        self.objectScanLimit = objectScanLimit
        self.objectTreeLimit = objectTreeLimit
    }
    #endif

    /// 根读取不全、超预算时不交付任何可执行清单。新增编译对象类别独立预算，不拖垮原有模块和索引清理。
    package func scan() throws -> [Row] {
        try scanDetailed().rows
    }

    package func scanDetailed() throws -> ScanOutput {
        try DatalessPolicyGuard.withMaterializationDisabled {
            var legacyRows: [Row] = []
            var objectRows: [Row] = []
            var legacyRemaining = 120_000
            var objectTreeRemaining = objectTreeLimit
            var objectScanCount = 0
            var objectsIncomplete = false
            let fd = Darwin.open(root, Self.flags)
            guard fd >= 0 else { throw SpaceGuardError.permissionDenied(path: root, errnoCode: errno) }
            defer { _ = Darwin.close(fd) }
            guard let original = Self.directory(fd, path: root) else { throw SpaceGuardError.cancelled }
            var legacyCount = 0
            let ok = Self.enumerate(fd) { name, _ in
                legacyCount += 1
                guard legacyCount <= 2048 else { return false }
                var legacyCandidates: [(String, Kind)] = []
                var objectCandidates: [String] = []
                if name == "ModuleCache.noindex" {
                    legacyCandidates.append((root + "/" + name, .moduleCache))
                } else if Self.project(name) {
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
                    let projectPath = root + "/" + name
                    let indexTarget = projectPath + "/Index.noindex"
                    if info.st_mode & S_IFMT == S_IFDIR {
                        guard info.st_dev == original.st_dev, Self.safe(info) else {
                            guard legacyRows.count < 128 else { return false }
                            legacyRows.append(Row(path: indexTarget, kind: .projectIndex, evidence: nil))
                            return legacyRows.count <= 128
                        }
                        let project = openat(fd, name, Self.flags)
                        if project >= 0 {
                            defer { _ = Darwin.close(project) }
                            var childInfo = stat()
                            if fstatat(project, "Index.noindex", &childInfo, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                                legacyCandidates.append((indexTarget, .projectIndex))
                            }
                            if !objectsIncomplete {
                                collectBuildObjects(
                                    projectFD: project, projectPath: projectPath, rootDev: original.st_dev,
                                    candidates: &objectCandidates, rows: &objectRows,
                                    scanCount: &objectScanCount, incomplete: &objectsIncomplete
                                )
                            }
                        } else {
                            legacyCandidates.append((indexTarget, .projectIndex))
                        }
                    } else {
                        legacyCandidates.append((indexTarget, .projectIndex))
                    }
                } else { return true }
                for (target, kind) in legacyCandidates {
                    guard legacyRows.count < 128 else { return false }
                    let proof = capture(target, kind: kind, rootID: Self.identity(original),
                                        itemID: UUID(), remaining: &legacyRemaining)
                    legacyRows.append(Row(path: target, kind: kind, evidence: proof))
                    guard legacyRemaining > 0 else { return false }
                }
                for target in objectCandidates where !objectsIncomplete {
                    guard objectRows.count < objectRowLimit, objectTreeRemaining > 0 else {
                        objectsIncomplete = true
                        break
                    }
                    let proof = capture(target, kind: .buildObjects, rootID: Self.identity(original),
                                        itemID: UUID(), remaining: &objectTreeRemaining)
                    if objectTreeRemaining <= 0 { objectsIncomplete = true }
                    objectRows.append(Row(path: target, kind: .buildObjects, evidence: proof))
                }
                return legacyRows.count <= 128
            }
            guard ok, let final = Self.directory(fd, path: root), Stamp(final) == Stamp(original) else {
                throw SpaceGuardError.cancelled
            }
            let sorted = (legacyRows + objectRows).sorted {
                ($0.evidence?.allocated ?? -1) > ($1.evidence?.allocated ?? -1)
            }
            return ScanOutput(rows: sorted, buildObjectsIncomplete: objectsIncomplete)
        }
    }

    package func unchanged(_ evidence: Evidence) -> Bool {
        (try? DatalessPolicyGuard.withMaterializationDisabled {
            var remaining = 120_000
            return capture(evidence.item.canonicalPath, kind: evidence.kind, rootID: evidence.root,
                           itemID: evidence.item.id, remaining: &remaining) == evidence
        }) == true
    }

    private static func project(_ name: String) -> Bool {
        let pieces = name.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count >= 2, let hash = pieces.last, hash.utf8.count == 28,
              hash.utf8.allSatisfy({ (97...122).contains($0) }), !name.hasPrefix("."), !name.hasPrefix("-")
        else { return false }
        return name.utf8.allSatisfy { alphaNumeric($0) || [32, 45, 46, 95].contains($0) }
    }

    private static func identity(_ s: stat) -> FileIdentity {
        FileIdentity(volumeID: UInt64(UInt32(bitPattern: s.st_dev)), fileID: s.st_ino)
    }

    private static func safe(_ s: stat) -> Bool {
        s.st_uid == geteuid() && (s.st_mode & S_IFMT != S_IFREG || s.st_mode & 0o111 == 0) && s.st_size >= 0 && s.st_ino != 0 && s.st_mode & 0o022 == 0 &&
            s.st_flags & UInt32(SF_DATALESS | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | UF_IMMUTABLE | UF_APPEND) == 0
    }

    private static func directory(_ fd: Int32, path: String) -> stat? {
        var info = stat()
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fd >= 0, fstat(fd, &info) == 0, safe(info), info.st_mode & S_IFMT == S_IFDIR,
              bytes.withUnsafeMutableBufferPointer({ buffer -> Int32 in
                  guard let base = buffer.baseAddress else { return -1 }
                  return fcntl(fd, F_GETPATH, base)
              }) == 0,
              bytes.prefix(while: { $0 != 0 }).map({ UInt8(bitPattern: $0) }).elementsEqual(path.utf8) else { return nil }
        return info
    }

    private enum SubdirOpenResult {
        case absent
        case opened(Int32)
        case unsafe
        case error
    }

    private func openSafeSubdir(parentFD: Int32, name: String, rootDev: dev_t) -> SubdirOpenResult {
        var info = stat()
        if fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT ? .absent : .error
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == rootDev, Self.safe(info) else {
            return .unsafe
        }
        let childFD = openat(parentFD, name, Self.flags)
        return childFD >= 0 ? .opened(childFD) : .unsafe
    }

    private func appendUnsafeObjectRow(_ path: String, rows: inout [Row], incomplete: inout Bool) -> Bool {
        guard rows.count < objectRowLimit else {
            incomplete = true
            return false
        }
        rows.append(Row(path: path, kind: .buildObjects, evidence: nil))
        return true
    }

    private func collectBuildObjects(
        projectFD: Int32, projectPath: String, rootDev: dev_t,
        candidates: inout [String], rows: inout [Row], scanCount: inout Int, incomplete: inout Bool
    ) {
        let buildPath = projectPath + "/Build"
        let buildFD: Int32
        switch openSafeSubdir(parentFD: projectFD, name: "Build", rootDev: rootDev) {
        case .absent: return
        case .error: incomplete = true; return
        case .unsafe:
            _ = appendUnsafeObjectRow(buildPath + "/Intermediates.noindex", rows: &rows, incomplete: &incomplete)
            return
        case .opened(let fd): buildFD = fd
        }
        defer { _ = Darwin.close(buildFD) }

        let interPath = buildPath + "/Intermediates.noindex"
        let interFD: Int32
        switch openSafeSubdir(parentFD: buildFD, name: "Intermediates.noindex", rootDev: rootDev) {
        case .absent: return
        case .error: incomplete = true; return
        case .unsafe:
            _ = appendUnsafeObjectRow(interPath, rows: &rows, incomplete: &incomplete)
            return
        case .opened(let fd): interFD = fd
        }
        defer { _ = Darwin.close(interFD) }

        let finished = Self.enumerate(interFD) { buildName, _ in
            scanCount += 1
            guard scanCount <= objectScanLimit else { incomplete = true; return false }
            guard Tree.safeBuildComponent(buildName, requireBuildSuffix: true),
                  !Tree.blockedNames.contains(buildName) else { return true }
            let buildFolderPath = interPath + "/" + buildName
            let cfgParentFD: Int32
            switch openSafeSubdir(parentFD: interFD, name: buildName, rootDev: rootDev) {
            case .absent: return true
            case .error: incomplete = true; return false
            case .unsafe:
                return appendUnsafeObjectRow(buildFolderPath, rows: &rows, incomplete: &incomplete)
            case .opened(let fd): cfgParentFD = fd
            }
            defer { _ = Darwin.close(cfgParentFD) }

            return Self.enumerate(cfgParentFD) { configName, _ in
                scanCount += 1
                guard scanCount <= objectScanLimit else { incomplete = true; return false }
                guard Tree.safeBuildComponent(configName, requireBuildSuffix: false),
                      !Tree.blockedNames.contains(configName) else { return true }
                let configPath = buildFolderPath + "/" + configName
                let targetParentFD: Int32
                switch openSafeSubdir(parentFD: cfgParentFD, name: configName, rootDev: rootDev) {
                case .absent: return true
                case .error: incomplete = true; return false
                case .unsafe:
                    return appendUnsafeObjectRow(configPath, rows: &rows, incomplete: &incomplete)
                case .opened(let fd): targetParentFD = fd
                }
                defer { _ = Darwin.close(targetParentFD) }

                return Self.enumerate(targetParentFD) { targetName, _ in
                    scanCount += 1
                    guard scanCount <= objectScanLimit else { incomplete = true; return false }
                    guard Tree.safeBuildComponent(targetName, requireBuildSuffix: true),
                          !Tree.blockedNames.contains(targetName) else { return true }
                    let targetPath = configPath + "/" + targetName
                    let targetFD: Int32
                    switch openSafeSubdir(parentFD: targetParentFD, name: targetName, rootDev: rootDev) {
                    case .absent: return true
                    case .error: incomplete = true; return false
                    case .unsafe:
                        return appendUnsafeObjectRow(targetPath + "/Objects-normal", rows: &rows, incomplete: &incomplete)
                    case .opened(let fd): targetFD = fd
                    }
                    defer { _ = Darwin.close(targetFD) }

                    var objInfo = stat()
                    if fstatat(targetFD, "Objects-normal", &objInfo, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                        if rows.count + candidates.count >= objectRowLimit {
                            incomplete = true
                            return false
                        }
                        candidates.append(targetPath + "/Objects-normal")
                    }
                    return true
                }
            }
        }
        if !finished { incomplete = true }
    }

    private func ancestorPaths(for path: String, kind: Kind) -> [String]? {
        var current = (path as NSString).deletingLastPathComponent
        var paths: [String] = []
        while current != root {
            guard current.utf8.starts(with: (root + "/").utf8) else { return nil }
            paths.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        paths.reverse()
        switch kind {
        case .moduleCache: return paths.isEmpty ? paths : nil
        case .projectIndex: return paths.count == 1 ? paths : nil
        case .buildObjects: return paths.count == 6 ? paths : nil
        }
    }

    private func capture(
        _ path: String, kind: Kind, rootID: FileIdentity, itemID: UUID, remaining: inout Int
    ) -> Evidence? {
        guard let midPaths = ancestorPaths(for: path, kind: kind) else { return nil }
        let rootFD = Darwin.open(root, Self.flags)
        guard rootFD >= 0 else { return nil }
        defer { _ = Darwin.close(rootFD) }
        var fs = statfs()
        guard let base = Self.directory(rootFD, path: root), Self.identity(base) == rootID else { return nil }

        var openedAncestors: [(fd: Int32, path: String, identity: FileIdentity)] = []
        defer { for entry in openedAncestors { _ = Darwin.close(entry.fd) } }
        for midPath in midPaths {
            let ancFD = Darwin.open(midPath, Self.flags)
            guard ancFD >= 0 else { return nil }
            openedAncestors.append((ancFD, midPath, FileIdentity(volumeID: 0, fileID: 0)))
            guard let ancInfo = Self.directory(ancFD, path: midPath), ancInfo.st_dev == base.st_dev else { return nil }
            openedAncestors[openedAncestors.count - 1].identity = Self.identity(ancInfo)
        }

        let directParentFD = openedAncestors.last?.fd ?? rootFD
        let directParentID = openedAncestors.last?.identity ?? rootID
        let fd = Darwin.open(path, Self.flags)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        guard faccessat(directParentFD, ".", W_OK | X_OK, 0) == 0,
              let info = Self.directory(fd, path: path), info.st_dev == base.st_dev,
              fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL)
        else { return nil }

        var tree = Tree(kind: kind, cutoff: Date().timeIntervalSince1970 - age)
        guard tree.visit(fd, info, path, [], &remaining), tree.files > 0,
              let end = Self.directory(fd, path: path), Stamp(end) == Stamp(info),
              Self.directory(rootFD, path: root).map(Self.identity) == rootID else { return nil }
        for entry in openedAncestors {
            guard Self.directory(entry.fd, path: entry.path).map(Self.identity) == entry.identity else { return nil }
        }
        let item = OperationManifestItem(id: itemID, identity: Self.identity(info), canonicalPath: path,
            fileType: .directory, logicalBytes: info.st_size,
            modifiedAt: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
            riskLevel: .r3)
        return Evidence(item: item, parent: directParentID, allocated: tree.bytes,
                        kind: kind, root: rootID, ancestors: openedAncestors.map(\.identity), tree: tree.facts)
    }

    private static func enumerate(_ fd: Int32, _ visit: (String, UInt64) -> Bool) -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { return false }
        guard let stream = fdopendir(copy) else { _ = Darwin.close(copy); return false }
        defer { _ = closedir(stream) }
        while !Task.isCancelled {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 }
            let raw = entry.pointee
            guard let name = withUnsafeBytes(of: raw.d_name, {
                String(bytes: $0.prefix(Int(raw.d_namlen)), encoding: .utf8)
            }) else { return false }
            if name != ".", name != "..", !visit(name, raw.d_ino) { return false }
        }
        return false
    }

    private static func alphaNumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 只接受已知模块产物、v5 索引记录与编译对象目录形状。未知后代使整个候选不可选。
    private struct Tree {
        let kind: Kind
        let cutoff: Double
        let deny = HardcodedDenylist()
        var facts: [Data: Stamp] = [:]
        var bytes: Int64 = 0
        var files = 0

        static let blockedNames: Set<String> = [
            "SourcePackages", "checkouts", "Archives", "ArchiveIntermediates",
            "Settings", "Pods", "Products", "Carthage", "node_modules"
        ]

        func allowed(_ segments: [String], directory: Bool) -> Bool {
            guard let name = segments.last, !name.isEmpty, !name.hasPrefix("."),
                  !name.utf8.contains(0), !name.utf8.contains(47), !Self.blockedNames.contains(name)
            else { return false }
            switch kind {
            case .moduleCache:
                return allowedModule(name, depth: segments.count, directory: directory)
            case .projectIndex:
                return allowedIndex(segments, name: name, directory: directory)
            case .buildObjects:
                return allowedBuildObjects(segments, name: name, directory: directory)
            }
        }

        private func allowedModule(_ name: String, depth: Int, directory: Bool) -> Bool {
            guard name.utf8.allSatisfy({ alphaNumeric($0) || [45, 46, 95].contains($0) }) else { return false }
            if directory { return depth == 1 && (6...32).contains(name.count) && Self.upperHexOrAlnum(name) }
            if depth == 1 && name == "Session.modulevalidation" { return true }
            guard name.hasSuffix(".pcm") || name.hasSuffix(".swiftmodule"),
                  let dot = name.lastIndex(of: "."), let dash = name[..<dot].lastIndex(of: "-"),
                  dash != name.startIndex else { return false }
            let suffix = name[name.index(after: dash)..<dot]
            return (6...32).contains(suffix.count) && Self.upperHexOrAlnum(String(suffix))
        }

        private func allowedIndex(_ segments: [String], name: String, directory: Bool) -> Bool {
            guard name.utf8.allSatisfy({ alphaNumeric($0) || [45, 46, 95].contains($0) }) else { return false }
            switch segments.count {
            case 1: return directory && name == "DataStore"
            case 2: return directory && name == "v5"
            case 3: return directory && ["records", "units"].contains(name)
            case 4 where segments[2] == "records":
                return directory && name.count == 2 && Self.upperHexOrAlnum(name)
            case 4, 5:
                guard !directory, let dash = name.lastIndex(of: "-"), dash != name.startIndex else { return false }
                let suffix = name[name.index(after: dash)...]
                guard (6...32).contains(suffix.count), Self.upperHexOrAlnum(String(suffix)) else { return false }
                return segments.count == 4 || name.hasSuffix(segments[3])
            default: return false
            }
        }

        private func allowedBuildObjects(_ segments: [String], name: String, directory: Bool) -> Bool {
            switch segments.count {
            case 1:
                return directory && Self.supportedArchitectures.contains(name)
            case 2:
                guard !directory, Self.safeBuildArtifactName(name) else { return false }
                if Self.isDependenciesJSON(name) { return true }
                return Self.objectArtifactSuffixes.contains { name.hasSuffix($0) && name.count > $0.count }
            default:
                return false
            }
        }

        private static func isDependenciesJSON(_ name: String) -> Bool {
            let marker = "-dependencies-"
            let ext = ".json"
            guard name.hasSuffix(ext), let range = name.range(of: marker, options: .backwards),
                  range.lowerBound != name.startIndex else { return false }
            let digits = name[range.upperBound..<name.index(name.endIndex, offsetBy: -ext.count)]
            return (1...6).contains(digits.count) && digits.utf8.allSatisfy { (48...57).contains($0) }
        }

        private static let supportedArchitectures: Set<String> = [
            "arm64", "arm64e", "x86_64", "armv7", "arm64_32", "i386"
        ]

        private static let objectArtifactSuffixes: [String] = [
            ".o", ".d", ".dia", ".bc", ".pcm", ".pch",
            ".swiftdeps", ".swiftdeps~", ".swiftmodule", ".swiftdoc", ".swiftsourceinfo",
            ".abi.json", ".const.json", ".swiftconstvalues", ".stringsdata",
            ".LinkFileList", ".SwiftFileList", ".SwiftConstValuesFileList",
            ".OutputFileMap.json", "-OutputFileMap.json",
            "_const_extract_protocols.json", "_dependency_info.dat",
            ".resp", ".yaml", ".priors",
            ".swiftinterface", ".emit-module.d", ".emit-module.dia", "-Swift.h", ".dep", ".scan"
        ]

        private static func upperHexOrAlnum(_ word: String) -> Bool {
            word.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
        }

        static func safeBuildComponent(_ name: String, requireBuildSuffix: Bool) -> Bool {
            guard !name.isEmpty, !name.hasPrefix("."), !name.hasPrefix("-"),
                  name.utf8.allSatisfy({ alphaNumeric($0) || [32, 43, 45, 46, 95].contains($0) })
            else { return false }
            if requireBuildSuffix {
                return name.hasSuffix(".build") && name.count > ".build".count
            }
            return true
        }

        private static func safeBuildArtifactName(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix(".") && !name.hasPrefix("-")
                && name.utf8.allSatisfy { alphaNumeric($0) || [32, 43, 45, 46, 95, 126].contains($0) }
        }

        mutating func record(_ s: stat, _ path: String, _ remaining: inout Int) -> Bool {
            guard remaining > 0, safe(s), s.st_blocks >= 0, s.st_blocks <= (Int64.max - bytes) / 512,
                  Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9 <= cutoff,
                  Double(s.st_ctimespec.tv_sec) + Double(s.st_ctimespec.tv_nsec) / 1e9 <= cutoff,
                  !deny.isBlocked(path: path, isDirectory: s.st_mode & S_IFMT == S_IFDIR) else { return false }
            remaining -= 1
            facts[Data(path.utf8)] = Stamp(s)
            bytes += s.st_blocks * 512
            return true
        }

        mutating func visit(_ fd: Int32, _ initial: stat, _ path: String, _ segments: [String],
                            _ remaining: inout Int) -> Bool {
            guard record(initial, path, &remaining) else { return false }
            var live = stat()
            return enumerate(fd) { name, inode in
                let key = path + "/" + name
                let parts = segments + [name]
                var s = stat()
                guard key.utf8.count < Int(MAXPATHLEN), fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0,
                      s.st_dev == initial.st_dev, s.st_ino == inode, safe(s) else { return false }
                if s.st_mode & S_IFMT == S_IFREG {
                    guard s.st_nlink == 1, allowed(parts, directory: false), record(s, key, &remaining) else { return false }
                    files += 1
                    return true
                }
                guard s.st_mode & S_IFMT == S_IFDIR, allowed(parts, directory: true) else { return false }
                let child = openat(fd, name, flags)
                guard child >= 0 else { return false }
                defer { _ = Darwin.close(child) }
                guard fstat(child, &live) == 0, live.st_dev == s.st_dev, Stamp(live) == Stamp(s) else { return false }
                return visit(child, s, key, parts, &remaining)
            } && fstat(fd, &live) == 0 && Stamp(live) == Stamp(initial)
        }
    }
}
