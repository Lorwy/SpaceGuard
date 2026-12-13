import Foundation
import SpaceGuardStorage

/// 明确选中的目录能力只能用于一次历史采集。采集阶段不持有或打开数据库。
package actor SelectedDirectoryHistoryCapture {
    package enum Preparation: Sendable {
        case unavailable
        case cancelled
        case failed(SelectedDirectoryVolumeIdentity, startedAt: Date, finishedAt: Date)
        case ready(Observation)
    }

    package struct Observation: Sendable {
        package let scope: SelectedDirectoryVolumeIdentity
        package let startedAt: Date
        package let finishedAt: Date
        package let coverage: ScanSnapshotCoverage
        package let directories: [FileNode]
        package let snapshots: [DirectorySnapshot]
    }

    private let url: URL
    private let sampler: SelectedDirectorySampler
    private var consumed = false
    private let configuration = ScanConfiguration(followMountPoints: false, maxDepth: 64)

    package init(selectedDirectoryURL: URL) throws {
        url = selectedDirectoryURL
        // 根另计一条；与账本及有界历史读取的预算相容。
        sampler = try SelectedDirectorySampler(selectedDirectoryURL: selectedDirectoryURL, maximumEntries: 8_191)
    }

    package func prepare(expectedScope: SelectedDirectoryVolumeIdentity? = nil) async -> Preparation {
        guard !consumed else { return .unavailable }
        consumed = true
        guard !Task.isCancelled else { return .cancelled }
        guard let scope = sampler.historyVolumeIdentity() else { return Task.isCancelled ? .cancelled : .unavailable }

        if let expectedScope, scope != expectedScope { return .unavailable }
        let startedAt = Date()
        do {
            let result = try await ScannerActor(sampler: sampler).scan(
                rootURL: url, configuration: configuration, storage: nil
            )
            guard !Task.isCancelled, result.status != .cancelled else { return .cancelled }
            guard sampler.historyVolumeIdentity() == scope else { return Task.isCancelled ? .cancelled : .unavailable }
            guard let coverage = result.storageSnapshotCoverage(
                configuration: configuration, volumeUUID: scope.volumeUUID,
                sampleRoot: { sampler.sampleMetadata(at: scope.rootPath, observedAt: Date()) },
                readVolumeUUID: { scope.volumeUUID }
            ), coverage.rootIdentity == scope.rootIdentity else {
                guard !Task.isCancelled else { return .cancelled }
                guard sampler.historyVolumeIdentity() == scope else { return Task.isCancelled ? .cancelled : .unavailable }
                return .failed(scope, startedAt: startedAt, finishedAt: max(startedAt, result.finishedAt))
            }
            guard !Task.isCancelled else { return .cancelled }
            return .ready(Observation(
                scope: scope, startedAt: result.startedAt, finishedAt: result.finishedAt, coverage: coverage,
                directories: Array(result.entries.lazy.map(\.node).filter { $0.fileType == .directory }),
                snapshots: result.snapshots
            ))
        } catch {
            guard !Task.isCancelled else { return .cancelled }
            guard sampler.historyVolumeIdentity() == scope else { return Task.isCancelled ? .cancelled : .unavailable }
            return .failed(scope, startedAt: startedAt, finishedAt: max(startedAt, Date()))
        }
    }
}
