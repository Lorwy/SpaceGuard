import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 从一次受限扫描及有限的注入证据推导只读结果。不打开标志文件、查进程、运行 Git 或执行清理。
public struct DevDiscovery: Sendable {
    private let denylist: HardcodedDenylist
    private let policy: DevDiscoveryPolicy

    public init(homeDirectory: String, policy: DevDiscoveryPolicy = .standard) throws {
        let protection = HardcodedDenylist(homeDirectory: homeDirectory)
        guard protection.hasValidHomeDirectory else { throw devFailure("缺少有效的工程发现保护上下文") }
        denylist = protection
        self.policy = policy
    }

    public func discover(
        _ snapshot: DevScanSnapshot, runtime evidence: [DevRuntimeEvidence] = [], now: Date = Date()
    ) throws -> DevDiscoveryReport {
        let index = try DevScanIndex(snapshot, runtime: evidence, now: now, policy: policy)
        var markerGroups: [Data: [DevProjectMarker]] = [:]
        for entry in index.nodes.values {
            let path = entry.node.path
            guard let root = DevPaths.parent(path), index.directory(at: root) != nil,
                  let kind = Self.markerKind(DevPaths.leaf(path), type: entry.node.fileType) else { continue }
            markerGroups[Data(root.utf8), default: []].append(
                DevProjectMarker(kind: kind, path: path, verifiedObservation: index.isVerified(entry))
            )
        }

        // 有明确工程标志的构建输出下发现同名标志不意味着又发现一个独立工程。
        let projects = markerGroups.compactMap { key, markers -> DevDiscoveredProject? in
            guard let root = index.nodes[key], !isGenerated(root.node.path, markers: markerGroups) else { return nil }
            return DevDiscoveredProject(
                rootPath: root.node.path, identity: root.node.identity,
                markers: markers.sorted { DevPaths.less($0.path, $1.path) }
            )
        }.sorted { DevPaths.less($0.rootPath, $1.rootPath) }

        let byPath = Dictionary(uniqueKeysWithValues: projects.map { (Data($0.rootPath.utf8), $0) })
        var candidates: [DevCandidate] = []
        for entry in index.nodes.values where entry.node.fileType == .directory {
            if let chain = rustChain(for: entry.node.path, in: index),
               let root = chain.first,
               let project = byPath[Data(root.node.path.utf8)],
               project.markers.contains(where: { $0.kind == .cargoManifest }) {
                candidates.append(candidate(
                    .rustFingerprint, project: project, entry: entry, chain: chain, index: index, now: now
                ))
            }
            if let project = byPath[Data(entry.node.path.utf8)],
               project.markers.contains(where: { $0.kind == .gitPointer }) {
                candidates.append(candidate(
                    .gitWorktree, project: project, entry: entry, chain: [], index: index, now: now
                ))
            }
        }
        candidates.sort {
            if DevPaths.equal($0.path, $1.path) { return $0.kind.rawValue < $1.kind.rawValue }
            return DevPaths.less($0.path, $1.path)
        }
        return DevDiscoveryReport(projects: projects, candidates: candidates, skippedEntries: index.skipped)
    }

    private func candidate(
        _ kind: DevCandidateKind, project: DevDiscoveredProject, entry: DevObservedEntry,
        chain: [DevObservedEntry], index: DevScanIndex, now: Date
    ) -> DevCandidate {
        var reasons: Set<DevCandidateReason> = []
        if index.snapshot.coverage != .complete || index.skipped > 0 { reasons.insert(.scopeIncomplete) }
        if !index.isFresh(index.snapshot.completedAt) { reasons.insert(.staleSnapshot) }
        for fact in [index.scopeEntry] + chain + [entry] {
            reasons.formUnion(index.uncertainty(for: fact))
        }
        reasons.formUnion(index.ancestorUncertainty(from: project.rootPath))

        let expectedMarker: DevProjectMarkerKind = kind == .rustFingerprint ? .cargoManifest : .gitPointer
        let relevant = project.markers.filter { $0.kind == expectedMarker }
        if relevant.contains(where: { !$0.verifiedObservation }) { reasons.insert(.markerUnconfirmed) }

        if denylist.isBlocked(path: entry.node.path, resolvedPath: entry.verifiedPath, isDirectory: true) {
            reasons.insert(.protectedPath)
        }

        let build = index.runtime(at: project.rootPath)
        let freshBuild = build.map(index.isCurrentRuntime) ?? false
        if build != nil && !freshBuild { reasons.insert(.staleRuntimeEvidence) }
        let git = index.nearestGitContext(from: project.rootPath)
        let gitStatus = git.flatMap { index.runtime(at: $0.root) }
        if build?.buildActivity == .active || gitStatus?.buildActivity == .active {
            reasons.insert(.activeBuild)
        } else if build?.buildActivity != .inactive || !freshBuild {
            reasons.insert(.activityUnknown)
        }

        // 嵌套工程沿观测到的最近 Git 根继承安全上下文，不能把父工作区的脏状态当作未知或干净。
        // 过时的安全肯定不使用；已经观察到的负面事实保守保留，直到可信新观察替代。
        if build?.cleanliness == .dirty || gitStatus?.cleanliness == .dirty { reasons.insert(.dirtyWorktree) }
        if build?.commitRetention == .unpushed || gitStatus?.commitRetention == .unpushed { reasons.insert(.unpushedCommits) }
        if let git {
            let freshGit = gitStatus.map(index.isCurrentRuntime) ?? false
            if gitStatus != nil && !freshGit { reasons.insert(.staleRuntimeEvidence) }
            if !freshGit || git.registration == nil || gitStatus?.gitRegistration != git.registration {
                reasons.insert(.gitRegistrationUnconfirmed)
            }
            if !index.isVerified(git.marker) { reasons.insert(.markerUnconfirmed) }
            if !freshGit || gitStatus?.cleanliness == .unknown || gitStatus == nil { reasons.insert(.worktreeStateUnknown) }
            if !freshGit || gitStatus?.commitRetention == .unknown || gitStatus == nil { reasons.insert(.commitRetentionUnknown) }
        } else if !freshBuild || build?.gitRegistration != .noRepository {
            // 仅凭扫描范围里没看到 .git，无法确定实际工作区情况。
            reasons.insert(.gitRegistrationUnconfirmed)
        }

        let hint: Date?
        if kind == .rustFingerprint {
            let times = entry.node.timestamps
            if index.isVerified(entry), let mtime = times.modifiedAt, let atime = times.accessedAt,
               [mtime, atime].allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite && $0 <= entry.node.lastSeenAt && $0 <= now }) {
                let latest = max(mtime, atime)
                hint = latest
                if now.timeIntervalSince(latest) <= Double(policy.staleDays) * 86_400 {
                    reasons.insert(.recentFingerprint)
                }
            } else {
                hint = nil
                reasons.insert(.fingerprintTimeUnknown)
            }
        } else {
            hint = nil
        }

        let protected = !reasons.isDisjoint(with: [.protectedPath, .protectedPermission, .dataless])
        let highImpact = !reasons.isDisjoint(with: [.dirtyWorktree, .unpushedCommits])
        let keep = highImpact || !reasons.isDisjoint(with: [.activeBuild, .recentFingerprint])
        let disposition: DevCandidateDisposition = protected ? .protected : keep ? .keep :
            reasons.isEmpty ? .reviewOnly : .needsEvidence
        let safeEntryMetric = index.isVerified(entry) && entry.node.size.allocatedBytes >= 0
        return DevCandidate(
            kind: kind, projectPath: project.rootPath, path: entry.node.path, disposition: disposition,
            risk: protected ? .r4 : highImpact ? .r3 : .r2, reasons: reasons.sorted { $0.rawValue < $1.rawValue },
            fingerprintLastUseHint: hint, size: DevObservedSize(
                entryAllocatedBytes: safeEntryMetric ? entry.node.size.allocatedBytes : nil, blockSharing: entry.blockSharing
            )
        )
    }

    private func rustChain(for path: String, in index: DevScanIndex) -> [DevObservedEntry]? {
        guard let fingerprint = DevPaths.parent(path), DevPaths.leaf(fingerprint) == ".fingerprint",
              let profile = DevPaths.parent(fingerprint), let target = DevPaths.parent(profile),
              DevPaths.leaf(target) == "target", let root = DevPaths.parent(target) else { return nil }
        let ancestors = [root, target, profile, fingerprint]
        let chain = ancestors.compactMap { index.directory(at: $0) }
        return chain.count == ancestors.count ? chain : nil
    }

    private func isGenerated(_ path: String, markers: [Data: [DevProjectMarker]]) -> Bool {
        var cursor: String? = path
        while let current = cursor, let parent = DevPaths.parent(current) {
            let segment = DevPaths.leaf(current)
            let owner = markers[Data(parent.utf8)] ?? []
            if (segment == "target" && owner.contains(where: { $0.kind == .cargoManifest }))
                || (segment == "node_modules" && owner.contains(where: { $0.kind == .nodeManifest }))
                || (segment == ".git" && owner.contains(where: { $0.kind == .gitDirectory })) {
                return true
            }
            cursor = parent
        }
        return false
    }

    private static func markerKind(_ leaf: String, type: FileEntryType) -> DevProjectMarkerKind? {
        if leaf == ".git", type == .directory { return .gitDirectory }
        guard type == .regularFile else { return nil }
        switch leaf {
        case "Cargo.toml": return .cargoManifest
        case "package.json": return .nodeManifest
        case "Package.swift": return .swiftManifest
        case "pyproject.toml": return .pythonManifest
        case "go.mod": return .goModule
        case ".git": return .gitPointer
        default: return nil
        }
    }
}

private struct DevScanIndex {
    let snapshot: DevScanSnapshot
    let scopeEntry: DevObservedEntry
    let nodes: [Data: DevObservedEntry]
    let skipped: Int
    private let byProject: [Data: DevRuntimeEvidence]
    private let now: Date
    private let policy: DevDiscoveryPolicy

    init(_ snapshot: DevScanSnapshot, runtime: [DevRuntimeEvidence], now: Date, policy: DevDiscoveryPolicy) throws {
        guard DevPaths.valid(snapshot.rootPath), snapshot.entries.count <= policy.maximumEntries,
              runtime.count <= policy.maximumEntries, now.timeIntervalSinceReferenceDate.isFinite,
              snapshot.completedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw devFailure("工程扫描范围、时间或条目数量无效")
        }
        var collected: [Data: DevObservedEntry] = [:]
        var ignored = 0
        var byteBudget = 16 * 1_024 * 1_024
        for entry in snapshot.entries {
            let observed = entry.node.path
            byteBudget -= observed.utf8.count
            if let verified = entry.verifiedPath { byteBudget -= verified.utf8.count }
            guard byteBudget >= 0 else { throw devFailure("工程观察路径超过有界输入") }
            guard DevPaths.contains(observed, under: snapshot.rootPath),
                  entry.node.identity.volumeID == snapshot.rootIdentity.volumeID else {
                ignored += 1
                continue
            }
            let key = Data(observed.utf8)
            if let old = collected[key], old != entry { throw devFailure("同一路径有冲突的扫描观察") }
            collected[key] = entry
        }
        guard let root = collected[Data(snapshot.rootPath.utf8)],
              root.node.fileType == .directory, root.node.identity == snapshot.rootIdentity else {
            throw devFailure("未观察到与扫描声明一致的根目录")
        }
        var injected: [Data: DevRuntimeEvidence] = [:]
        for hint in runtime {
            byteBudget -= hint.projectPath.utf8.count
            guard byteBudget >= 0 else { throw devFailure("工程状态路径超过有界输入") }
            let key = Data(hint.projectPath.utf8)
            guard collected[key]?.node.identity == hint.projectIdentity,
                  hint.observedAt.timeIntervalSinceReferenceDate.isFinite, hint.observedAt <= now else { continue }
            if let old = injected[key], old != hint { throw devFailure("同一工程有冲突的状态观察") }
            injected[key] = hint
        }
        self.snapshot = snapshot
        scopeEntry = root
        nodes = collected
        skipped = ignored
        byProject = injected
        self.now = now
        self.policy = policy
    }

    func directory(at path: String) -> DevObservedEntry? {
        guard let found = nodes[Data(path.utf8)], found.node.fileType == .directory else { return nil }
        return found
    }

    func runtime(at root: String) -> DevRuntimeEvidence? { byProject[Data(root.utf8)] }

    func nearestGitContext(from path: String) -> (root: String, marker: DevObservedEntry, registration: DevGitRegistration?)? {
        var cursor: String? = path
        while let current = cursor, DevPaths.contains(current, under: snapshot.rootPath) {
            let administrativePath = current == "/" ? "/.git" : current + "/.git"
            if let marker = nodes[Data(administrativePath.utf8)] {
                let registration: DevGitRegistration? = switch marker.node.fileType {
                case .regularFile: .linkedWorktree
                case .directory: .standalone
                default: nil
                }
                return (current, marker, registration)
            }
            cursor = DevPaths.parent(current)
        }
        return nil
    }

    func isFresh(_ time: Date) -> Bool {
        let age = now.timeIntervalSince(time)
        return age.isFinite && (0...policy.evidenceMaxAge).contains(age)
    }

    func isCurrentRuntime(_ evidence: DevRuntimeEvidence) -> Bool {
        guard let root = directory(at: evidence.projectPath) else { return false }
        return isFresh(evidence.observedAt) && evidence.observedAt >= root.node.lastSeenAt
            && evidence.observedAt >= snapshot.completedAt
    }

    func ancestorUncertainty(from path: String) -> Set<DevCandidateReason> {
        var reasons: Set<DevCandidateReason> = []
        var cursor = DevPaths.parent(path)
        while let parent = cursor, !DevPaths.equal(parent, snapshot.rootPath),
              DevPaths.contains(parent, under: snapshot.rootPath) {
            if let ancestor = directory(at: parent) {
                reasons.formUnion(uncertainty(for: ancestor))
            } else {
                reasons.insert(.scopeIncomplete)
            }
            cursor = DevPaths.parent(parent)
        }
        return reasons
    }

    func isVerified(_ entry: DevObservedEntry) -> Bool { uncertainty(for: entry).isEmpty }

    func uncertainty(for entry: DevObservedEntry) -> Set<DevCandidateReason> {
        var reasons: Set<DevCandidateReason> = []
        if entry.node.permissionState == .sipProtected { reasons.insert(.protectedPermission) }
        if entry.node.permissionState != .accessible { reasons.insert(.permissionUnconfirmed) }
        if entry.residency == .dataless { reasons.insert(.dataless) }
        if entry.residency != .local { reasons.insert(.residencyUnconfirmed) }
        if entry.verifiedPath.map({ DevPaths.equal($0, entry.node.path) }) != true { reasons.insert(.pathUnconfirmed) }
        if !isFresh(entry.node.lastSeenAt) || entry.node.lastSeenAt > snapshot.completedAt { reasons.insert(.staleSnapshot) }
        return reasons
    }
}

private enum DevPaths {
    static func valid(_ path: String) -> Bool { path == "/" || boundedPath(path) != nil }

    static func contains(_ path: String, under root: String) -> Bool {
        if root == "/" { return valid(path) }
        guard let target = boundedPath(path), let base = boundedPath(root) else { return false }
        return target.distance(from: base) != nil
    }

    private static func boundedPath(_ path: String) -> RulePath? {
        guard let key = RulePath(path), key.components.count <= 128 else { return nil }
        return key
    }

    static func parent(_ path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    static func leaf(_ path: String) -> String { String(path.split(separator: "/").last ?? "") }
    static func equal(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
    static func less(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.lexicographicallyPrecedes(rhs.utf8) }
}

private func devFailure(_ message: String) -> SpaceGuardError { .invalidRulePack(reason: message) }
