import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardRules
import SpaceGuardStorage
import Testing

private let now = Date(timeIntervalSince1970: 1_730_000_000)
private let old = now.addingTimeInterval(-20 * 86_400)
private let base = "/fixture/scope"
private let rustRoot = base + "/rust"
private let target = rustRoot + "/target"
private let profile = target + "/debug"
private let fingerprintRoot = profile + "/.fingerprint"
private let fingerprint = fingerprintRoot + "/pkg-hash"

private func observed(
    _ path: String, id: UInt64, type: FileEntryType = .directory, volume: UInt64 = 7,
    permission: PermissionState = .accessible, residency: DevResidency = .local,
    verified: Bool = true, sharing: DevBlockSharing = .unknown,
    modifiedAt: Date? = old, accessedAt: Date? = old, observedAt: Date = now,
    allocated: Int64 = 4_096
) -> DevObservedEntry {
    DevObservedEntry(
        node: FileNode(
            name: String(path.split(separator: "/").last ?? ""), path: path,
            identity: FileIdentity(volumeID: volume, fileID: id), fileType: type,
            size: SizeMetrics(logicalBytes: 7, allocatedBytes: allocated, estimatedReclaimableBytes: allocated),
            timestamps: TimestampSet(modifiedAt: modifiedAt, accessedAt: accessedAt, firstSeenAt: observedAt),
            lastSeenAt: observedAt, permissionState: permission
        ),
        verifiedPath: verified ? path : nil, residency: residency, blockSharing: sharing
    )
}

private func standardRust(
    under root: String = rustRoot, firstID: UInt64 = 2, entry leaf: DevObservedEntry? = nil
) -> [DevObservedEntry] {
    let output = root + "/target"
    let debug = output + "/debug"
    let fingerprints = debug + "/.fingerprint"
    return [
        observed(root, id: firstID), observed(root + "/Cargo.toml", id: firstID + 1, type: .regularFile),
        observed(output, id: firstID + 2, allocated: 9_000_000),
        observed(debug, id: firstID + 3), observed(fingerprints, id: firstID + 4),
        leaf ?? observed(fingerprints + "/pkg-hash", id: firstID + 5, sharing: .mayShare)
    ]
}

private func snapshot(
    _ items: [DevObservedEntry], coverage: DevScanCoverage = .complete, root: String = base
) -> DevScanSnapshot {
    let anchor = observed(root, id: 1)
    return DevScanSnapshot(
        rootPath: root, rootIdentity: anchor.node.identity, completedAt: now, coverage: coverage, entries: [anchor] + items
    )
}

private func status(
    root: String = rustRoot, id: UInt64 = 2, time: Date = now, activity: DevBuildActivity = .inactive,
    registration: DevGitRegistration = .noRepository, clean: DevWorktreeCleanliness = .clean,
    commits: DevCommitRetention = .retained
) -> DevRuntimeEvidence {
    DevRuntimeEvidence(
        projectPath: root, projectIdentity: FileIdentity(volumeID: 7, fileID: id), observedAt: time,
        buildActivity: activity, gitRegistration: registration, cleanliness: clean, commitRetention: commits
    )
}

private func discovery(policy: DevDiscoveryPolicy = .standard) throws -> DevDiscovery {
    try DevDiscovery(homeDirectory: "/Users/DeveloperFixture", policy: policy)
}

@Suite
struct DevDiscoveryTests {
    @Test func staleRustHintIsOnlyForItsExactChildAndReclaimabilityRemainsUnknown() throws {
        let engine = try discovery()
        let report = try engine.discover(snapshot(standardRust()), runtime: [status()], now: now)
        #expect(report.projects.map(\.rootPath) == [rustRoot])
        #expect(report.projects.first?.markers.map(\.kind) == [.cargoManifest])
        let record = try #require(report.candidates.first)
        #expect(report.candidates.count == 1 && record.path == fingerprint && record.kind == .rustFingerprint)
        #expect(record.disposition == .reviewOnly && record.risk == .r2 && !record.defaultSelected)
        #expect(record.fingerprintLastUseHint == old)
        #expect(record.size.entryAllocatedBytes == 4_096 && record.size.blockSharing == .mayShare)
        #expect(record.size.estimatedReclaimableBytes == nil)
        let withoutLeaf = try engine.discover(snapshot(Array(standardRust().dropLast())), runtime: [status()], now: now)
        #expect(withoutLeaf.candidates.isEmpty)

        let threshold = now.addingTimeInterval(-14 * 86_400)
        let aged = observed(fingerprint, id: 7, modifiedAt: old, accessedAt: threshold)
        let atBoundary = try engine.discover(snapshot(standardRust(entry: aged)), runtime: [status()], now: now)
        #expect(atBoundary.candidates.first?.reasons.contains(.recentFingerprint) == true)
        #expect(atBoundary.candidates.first?.disposition == .keep)

        let shorter = try discovery(policy: DevDiscoveryPolicy(staleDays: 7))
        let custom = try shorter.discover(snapshot(standardRust(entry: aged)), runtime: [status()], now: now)
        #expect(custom.candidates.first?.disposition == .reviewOnly)
    }

    @Test func liveBuildUnknownStaleAndDifferentIdentityCannotPromoteRustHint() throws {
        let engine = try discovery()
        let bounded = snapshot(standardRust())
        let scenarios: [(DevRuntimeEvidence?, DevCandidateReason, DevCandidateDisposition)] = [
            (nil, .activityUnknown, .needsEvidence),
            (status(activity: .active), .activeBuild, .keep),
            (status(activity: .unknown), .activityUnknown, .needsEvidence),
            (status(time: now.addingTimeInterval(-301)), .staleRuntimeEvidence, .needsEvidence),
            (status(time: now.addingTimeInterval(-1)), .staleRuntimeEvidence, .needsEvidence),
            (status(id: 999), .activityUnknown, .needsEvidence),
            (status(registration: .unknown), .gitRegistrationUnconfirmed, .needsEvidence)
        ]
        for (evidence, reason, disposition) in scenarios {
            let report = try engine.discover(bounded, runtime: [evidence].compactMap { $0 }, now: now)
            let record = try #require(report.candidates.first)
            #expect(record.reasons.contains(reason))
            #expect(record.disposition == disposition && !record.defaultSelected)
        }
    }

    @Test func futureOrMissingTimeNeverLooksOldAndAtimePreventsStaleClassification() throws {
        let engine = try discovery()
        let cases: [(Date?, Date?, DevCandidateReason)] = [
            (old, nil, .fingerprintTimeUnknown),
            (nil, old, .fingerprintTimeUnknown),
            (old, now.addingTimeInterval(60), .fingerprintTimeUnknown),
            (old, now.addingTimeInterval(-60), .recentFingerprint)
        ]
        for (modified, accessed, reason) in cases {
            let entry = observed(fingerprint, id: 7, modifiedAt: modified, accessedAt: accessed)
            let sample = try engine.discover(snapshot(standardRust(entry: entry)), runtime: [status()], now: now)
            let item = try #require(sample.candidates.first)
            #expect(item.reasons.contains(reason) && item.disposition != .reviewOnly && !item.defaultSelected)
        }
    }

    @Test func incompleteCoverageAndUnprovenPermissionResidencyOrPathFailClosed() throws {
        let engine = try discovery()
        let cases: [(DevObservedEntry, DevScanCoverage, DevCandidateReason, DevCandidateDisposition)] = [
            (observed(fingerprint, id: 7), .partial, .scopeIncomplete, .needsEvidence),
            (observed(fingerprint, id: 7, permission: .denied), .complete, .permissionUnconfirmed, .needsEvidence),
            (observed(fingerprint, id: 7, residency: .unknown), .complete, .residencyUnconfirmed, .needsEvidence),
            (observed(fingerprint, id: 7, verified: false), .complete, .pathUnconfirmed, .needsEvidence),
            (observed(fingerprint, id: 7, residency: .dataless), .complete, .dataless, .protected)
        ]
        for (entry, coverage, reason, disposition) in cases {
            let report = try engine.discover(snapshot(standardRust(entry: entry), coverage: coverage), runtime: [status()], now: now)
            let candidate = try #require(report.candidates.first)
            #expect(candidate.reasons.contains(reason) && candidate.disposition == disposition && !candidate.defaultSelected)
            #expect(candidate.size.estimatedReclaimableBytes == nil)
            if entry.residency != .local || entry.node.permissionState != .accessible || entry.verifiedPath == nil {
                #expect(candidate.size.entryAllocatedBytes == nil && candidate.fingerprintLastUseHint == nil)
            }
        }
    }

    @Test func hardProtectionWinsOverOtherwiseReviewableSyntheticMetadata() throws {
        // 仅生成内存值；没有创建、枚举或访问该路径。
        let protectedRoot = "/Users/DeveloperFixture/Library/Keychains"
        let rust = protectedRoot + "/synthetic-project"
        let report = try discovery().discover(
            snapshot(standardRust(under: rust), root: protectedRoot),
            runtime: [status(root: rust)], now: now
        )
        let candidate = try #require(report.candidates.first)
        #expect(candidate.reasons.contains(.protectedPath))
        #expect(candidate.disposition == .protected && candidate.risk == .r4 && !candidate.defaultSelected)
    }

    @Test func gitPointerIsOnlyAHintAndDirtyOrUnpushedWorktreeIsAtLeastR3() throws {
        let root = base + "/linked"
        let linked = snapshot([observed(root, id: 100), observed(root + "/.git", id: 101, type: .regularFile)])
        let engine = try discovery()
        let cases: [(DevRuntimeEvidence?, DevCandidateDisposition, RiskLevel)] = [
            (nil, .needsEvidence, .r2),
            (status(root: root, id: 100, registration: .unregistered), .needsEvidence, .r2),
            (status(root: root, id: 100, registration: .linkedWorktree, commits: .unknown), .needsEvidence, .r2),
            (status(root: root, id: 100, registration: .linkedWorktree, clean: .unknown), .needsEvidence, .r2),
            (status(root: root, id: 100, registration: .linkedWorktree, clean: .dirty), .keep, .r3),
            (status(root: root, id: 100, registration: .linkedWorktree, commits: .unpushed), .keep, .r3),
            (status(root: root, id: 100, registration: .linkedWorktree), .reviewOnly, .r2)
        ]
        for (evidence, expected, risk) in cases {
            let report = try engine.discover(linked, runtime: [evidence].compactMap { $0 }, now: now)
            #expect(report.projects.first?.markers.map(\.kind) == [.gitPointer])
            let result = try #require(report.candidates.first)
            #expect(result.path == root && result.kind == .gitWorktree)
            #expect(result.disposition == expected && result.risk == risk && !result.defaultSelected)
            #expect(result.size.estimatedReclaimableBytes == nil)
        }
    }

    @Test func nestedProjectDoesNotLoseDirtyGitContextOfItsObservedParent() throws {
        let repo = base + "/linked"
        let nested = repo + "/component"
        let items = [observed(repo, id: 100), observed(repo + "/.git", id: 101, type: .regularFile)]
            + standardRust(under: nested, firstID: 102)
        let engine = try discovery()
        let values = [
            status(root: nested, id: 102),
            status(root: repo, id: 100, registration: .linkedWorktree, clean: .dirty)
        ]
        let report = try engine.discover(snapshot(items), runtime: values, now: now)
        let child = try #require(report.candidates.first { $0.kind == .rustFingerprint })
        #expect(child.projectPath == nested && child.risk == .r3 && child.disposition == .keep)
        #expect(child.reasons.contains(.dirtyWorktree) && !child.defaultSelected)
    }

    @Test func preSnapshotRuntimeOrMissingInterveningDirectoryDoesNotClearUncertainty() throws {
        let workspace = base + "/workspace"
        let project = workspace + "/component"
        var entries = standardRust(under: project, firstID: 60)
        entries[0] = observed(project, id: 60, observedAt: now.addingTimeInterval(-30))
        let matching = status(root: project, id: 60)
        let tooEarly = status(root: project, id: 60, time: now.addingTimeInterval(-15))
        let engine = try discovery()
        let freshScope = snapshot([observed(workspace, id: 50)] + entries)
        let old = try engine.discover(freshScope, runtime: [tooEarly], now: now)
        #expect(old.candidates.first?.reasons.contains(.staleRuntimeEvidence) == true)
        #expect(old.candidates.first?.disposition == .needsEvidence)

        let missing = try engine.discover(snapshot(entries), runtime: [matching], now: now)
        #expect(missing.candidates.first?.reasons.contains(.scopeIncomplete) == true)
        #expect(missing.candidates.first?.disposition == .needsEvidence)

        let confirmed = try engine.discover(freshScope, runtime: [matching], now: now)
        #expect(confirmed.candidates.first?.disposition == .reviewOnly)
    }

    @Test func nearestBoundariesDoNotMistakeGeneratedMarkersOrOtherVolumesForProjects() throws {
        let engine = try discovery()
        let nodeRoot = base + "/node"
        let nested = rustRoot + "/workspace-addon"
        let observations = standardRust()
            + [observed(target + "/exported", id: 30),
               observed(target + "/exported/Cargo.toml", id: 31, type: .regularFile),
               observed(nodeRoot, id: 42),
               observed(nodeRoot + "/package.json", id: 43, type: .regularFile),
               observed(nodeRoot + "/node_modules", id: 44),
               observed(nodeRoot + "/node_modules/borrowed", id: 45),
               observed(nodeRoot + "/node_modules/borrowed/package.json", id: 46, type: .regularFile),
               observed(nested, id: 65), observed(nested + "/Package.swift", id: 66, type: .regularFile),
               observed(base + "/mount", id: 70, volume: 8),
               observed(base + "/mount/Cargo.toml", id: 71, type: .regularFile, volume: 8),
               observed(base + "-neighbor", id: 80),
               observed(base + "-neighbor/go.mod", id: 81, type: .regularFile)]
        let report = try engine.discover(snapshot(observations), runtime: [status()], now: now)
        #expect(report.projects.map(\.rootPath) == [nodeRoot, rustRoot, nested])
        #expect(report.skippedEntries == 4)
        #expect(report.candidates.first?.reasons.contains(.scopeIncomplete) == true)
        #expect(report.candidates.allSatisfy { !$0.defaultSelected })
    }

    @Test func inputLimitsAndConflictingSnapshotsDoNotYieldPartialRecommendations() throws {
        let strict = try discovery(policy: DevDiscoveryPolicy(maximumEntries: 2))
        #expect(throws: SpaceGuardError.self) {
            try strict.discover(snapshot(standardRust()), runtime: [status()], now: now)
        }
        let ordinary = try discovery()
        let conflicting = standardRust() + [observed(fingerprint, id: 123)]
        #expect(throws: SpaceGuardError.self) {
            try ordinary.discover(snapshot(conflicting), runtime: [status()], now: now)
        }
    }

    @Test func nativeDisposableMetadataFixtureFindsMultipleProjectKindsWithoutReadingAnyMarker() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent("SpaceGuard-DevDiscovery-\(UUID())", isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: dir) } // 只清理本用例随机创建的夹具。
        let resolved = try #require(realpath(dir.path, nil))
        defer { free(resolved) }
        let root = String(cString: resolved)
        let directories = ["project-a", "project-b", "project-a/target", "project-a/target/debug",
                           "project-a/target/debug/.fingerprint", "project-a/target/debug/.fingerprint/example"]
        let markerFiles = ["project-a/Cargo.toml", "project-b/package.json"]
        for relative in directories {
            try files.createDirectory(atPath: root + "/" + relative, withIntermediateDirectories: false)
        }
        for relative in markerFiles {
            // 空占位标志即可；引擎从来不接收或读取其内容。
            try Data().write(to: URL(fileURLWithPath: root + "/" + relative))
        }
        let sampledAt = Date()
        let relativePaths = directories + markerFiles
        let entries = try ([root] + relativePaths.map { root + "/" + $0 }).map {
            try nativeMetadata($0, at: sampledAt)
        }
        let anchor = try #require(entries.first)
        let project = try #require(entries.first { $0.node.path == root + "/project-a" })
        let input = DevScanSnapshot(
            rootPath: root, rootIdentity: anchor.node.identity, completedAt: sampledAt, coverage: .complete, entries: entries
        )
        let injected = DevRuntimeEvidence(
            projectPath: project.node.path, projectIdentity: project.node.identity, observedAt: sampledAt,
            buildActivity: .inactive, gitRegistration: .noRepository
        )
        let report = try discovery().discover(input, runtime: [injected], now: sampledAt)
        #expect(report.projects.map(\.markers).map { $0.map(\.kind) } == [[.cargoManifest], [.nodeManifest]])
        let recent = try #require(report.candidates.first)
        #expect(recent.disposition == .keep && recent.reasons.contains(.recentFingerprint) && !recent.defaultSelected)
        #expect(recent.size.estimatedReclaimableBytes == nil)
    }

    private func nativeMetadata(_ path: String, at instant: Date) throws -> DevObservedEntry {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "fixture lstat", path: "synthetic fixture", errnoCode: errno)
        }
        func timestamp(_ value: timespec) -> Date {
            Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000)
        }
        let type: FileEntryType = (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) ? .directory : .regularFile
        let node = FileNode(
            name: String(path.split(separator: "/").last ?? ""), path: path,
            identity: FileIdentity(volumeID: UInt64(bitPattern: Int64(info.st_dev)), fileID: UInt64(info.st_ino)),
            fileType: type, size: SizeMetrics(logicalBytes: Int64(info.st_size), allocatedBytes: Int64(info.st_blocks) * 512),
            timestamps: TimestampSet(modifiedAt: timestamp(info.st_mtimespec), accessedAt: timestamp(info.st_atimespec),
                                     firstSeenAt: instant),
            lastSeenAt: instant, permissionState: .accessible
        )
        return DevObservedEntry(node: node, verifiedPath: path, residency: .local)
    }
}
