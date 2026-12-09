import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 上游观测记号，不是恢复日志的票据。重扫后还要核对它未被停机状态或新代次替换。
struct RadarRecoveryContext: Equatable, Sendable {
    let generation: UUID
    let loss: RadarLossReason
    let lastEventID: UInt64?
}

/// 上游此前已经核实的原监视范围及同一目录对象。仅用于调用方控制、不会被并发替换的范围。
/// 这里的设备/文件 ID 不等于 FSEvents 日志 UUID；两者不能相互替代。
struct RadarRecoveryRoot: Sendable {
    let scope: RadarVolumeScope
    let identity: FileIdentity

    init(scope: RadarVolumeScope, identity: FileIdentity) throws {
        guard identity.volumeID != 0, identity.fileID != 0 else {
            throw radarFailure("radar recovery requires a known root identity")
        }
        self.scope = scope
        self.identity = identity
    }
}

struct RadarScopedObservation: Equatable, Sendable {
    let context: RadarRecoveryContext
    let rootIdentity: FileIdentity
    let scope: RadarVolumeScope
    let startedAt: Date
    let finishedAt: Date
    let observedAllocatedBytes: Int64
    let observedEntries: Int
}

enum RadarLocalRecoveryResult: Equatable, Sendable {
    enum Unavailable: Equatable, Sendable {
        case noStoppedLoss, alreadyRunning, wrongScope, rootUnverified, scannerFailed, coverageUnknown, stale
    }

    /// 只代表扫描时间段内看到了局部元数据，不代表无竞态、事件已回放、缺席条目已删除或可推进游标。
    case observed(RadarScopedObservation)
    case unknown(Unavailable)
}

/// #10 第一段丢失恢复：显式请求、只读和本地。没有正式账本写入、没有重开事件订阅、不解除未知。
actor RadarLocalRecovery {
    private let tracker: RadarLiveTracker
    private let root: RadarRecoveryRoot
    private let sampler: any FileSystemSampling
    private var running = false

    /// 采样器必须来自已授权、稳定的只读目录环境，默认不创建或使用系统采样器。
    /// 现有路径式 Scanner 不能凭前后两次身份检查防住扫描期间的目录改名替换。
    init(tracker: RadarLiveTracker, validatedRoot root: RadarRecoveryRoot, sampler: any FileSystemSampling) {
        self.tracker = tracker
        self.root = root
        self.sampler = sampler
    }

    func rescan(onProgress: (@Sendable () async -> Void)? = nil) async throws -> RadarLocalRecoveryResult {
        try Task.checkCancellation()
        guard !running else { return .unknown(.alreadyRunning) }
        running = true
        defer { running = false }

        guard matchesTrackerScope else { return .unknown(.wrongScope) }
        let stoppedContext = await tracker.stoppedRecoveryContext()
        try Task.checkCancellation()
        guard let context = stoppedContext else { return .unknown(.noStoppedLoss) }
        guard rootStillMatches() else { return .unknown(.rootUnverified) }

        let scannerProgress: ScannerActor.ProgressHandler?
        if let onProgress { scannerProgress = { _ in await onProgress() } }
        else { scannerProgress = nil }

        let result: ScanResult
        do {
            result = try await ScannerActor(sampler: sampler).rescanSubtree(
                at: URL(fileURLWithPath: root.scope.rootPath, isDirectory: true),
                configuration: ScanConfiguration(followMountPoints: false, maxDepth: 16, yieldIntervalDirectories: 1),
                storage: nil,
                onProgress: scannerProgress
            )
        } catch {
            try Task.checkCancellation()
            return .unknown(.scannerFailed)
        }
        try Task.checkCancellation()
        guard rootStillMatches() else { return .unknown(.rootUnverified) }
        let currentContext = await tracker.stoppedRecoveryContext()
        try Task.checkCancellation()
        guard currentContext == context else { return .unknown(.stale) }
        guard result.status == .completed else { return .unknown(.scannerFailed) }
        guard Self.hasKnownCoverage(result, root: root) else { return .unknown(.coverageUnknown) }

        // 本方法从不调用 installVerifiedRetainedBaseline。日志历史是否保留、导入与回放完成仍未核实。
        return .observed(RadarScopedObservation(
            context: context, rootIdentity: root.identity, scope: root.scope, startedAt: result.startedAt,
            finishedAt: result.finishedAt, observedAllocatedBytes: result.deduplicatedAllocatedBytes,
            observedEntries: result.entries.count
        ))
    }

    private var matchesTrackerScope: Bool {
        let expected = tracker.scope
        return expected.volumeID == root.scope.volumeID
            && expected.rootPath.utf8.elementsEqual(root.scope.rootPath.utf8)
            && expected.deviceRelativePath.utf8.elementsEqual(root.scope.deviceRelativePath.utf8)
    }

    private func rootStillMatches() -> Bool {
        let path = root.scope.rootPath
        guard sampler.canonicalizeRootPath(path).utf8.elementsEqual(path.utf8),
              case let .success(sample) = sampler.sampleMetadata(at: path, observedAt: Date()) else { return false }
        return sample.path.utf8.elementsEqual(path.utf8) && sample.identity == root.identity
            && sample.fileType == .directory && sample.permissionState == .accessible && sample.datalessState == .local
    }

    private static func hasKnownCoverage(_ result: ScanResult, root: RadarRecoveryRoot) -> Bool {
        guard result.rootPath.utf8.elementsEqual(root.scope.rootPath.utf8),
              result.rootVolumeID == root.identity.volumeID,
              result.scanID == nil, result.snapshots.isEmpty,
              result.coverageScope == .subtreeOnly, result.coverageReasons == [.subtreeOnly], result.gaps.isEmpty,
              result.inaccessibleCount == 0, result.datalessSkippedCount == 0, result.datalessUnknownCount == 0,
              result.datalessFileCount == 0, result.volumeBoundaryCount == 0, result.symlinkSkippedCount == 0,
              result.deduplicatedAllocatedBytes >= 0,
              result.startedAt.timeIntervalSinceReferenceDate.isFinite,
              result.finishedAt.timeIntervalSinceReferenceDate.isFinite, result.startedAt <= result.finishedAt,
              let origin = result.entries.first(where: { $0.node.path.utf8.elementsEqual(root.scope.rootPath.utf8) }),
              origin.node.identity == root.identity, origin.node.fileType == .directory else { return false }
        return result.entries.allSatisfy { entry in
            let node = entry.node
            return root.scope.contains(node.path) && node.identity.volumeID == root.identity.volumeID
                && node.permissionState == .accessible && entry.datalessState == .local
        }
    }
}
