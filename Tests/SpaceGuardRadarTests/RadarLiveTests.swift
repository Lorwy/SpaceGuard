import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import Testing

private struct RadarFixture {
    let directory: URL
    let watched: URL
    let journal: URL

    init() throws {
        let manager = FileManager.default
        directory = manager.temporaryDirectory
            .appendingPathComponent("SpaceGuardRadar-fixture-\(UUID().uuidString)", isDirectory: true)
        watched = directory.appendingPathComponent("watch", isDirectory: true)
        journal = directory.appendingPathComponent("journal", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for path in [watched, journal] {
            try manager.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }

    func cleanup() {
        // 仅删除当前测试随机建立的工作区。
        try? FileManager.default.removeItem(at: directory)
    }

    func syntheticScope(volume: UUID = UUID()) throws -> RadarVolumeScope {
        try RadarVolumeScope(volumeID: volume, rootPath: watched.path, deviceRelativePath: watched.path)
    }

    func byteDistinctGrowthInputs() throws -> (RadarVolumeScope, RadarWindowConfiguration, String, String) {
        let scope = try syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        return (scope, settings, scope.rootPath + "/caf\u{E9}", scope.rootPath + "/cafe\u{301}")
    }

    func nativeScope() throws -> (RadarVolumeScope, Int32) {
        guard let resolved = realpath(watched.path, nil) else {
            throw SpaceGuardError.storageError(reason: "temporary radar root cannot be resolved")
        }
        defer { free(resolved) }
        let root = String(cString: resolved)
        var metadata = stat()
        var filesystem = statfs()
        let descriptor = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be opened")
        }
        defer { close(descriptor) }
        guard fstat(descriptor, &metadata) == 0, fstatfs(descriptor, &filesystem) == 0 else {
            throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be measured")
        }
        let mount = withUnsafeBytes(of: &filesystem.f_mntonname) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let relative: String
        if mount == "/" {
            relative = root
        } else if root.hasPrefix(mount + "/") {
            relative = String(root.dropFirst(mount.count))
        } else {
            // APFS Data 卷可能以 firmlink 进入当前命名空间。仅以这一个临时目录的 inode/设备证明对应关系。
            var same = stat()
            let actualDataPath = mount + root
            guard Darwin.lstat(actualDataPath, &same) == 0, metadata.st_dev == same.st_dev, metadata.st_ino == same.st_ino else {
                throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be mapped to its device")
            }
            relative = root
        }
        let device = metadata.st_dev
        let id = try RadarFSEvents.journalID(for: device)
        return (try RadarVolumeScope(volumeID: id, rootPath: root, deviceRelativePath: relative), device)
    }
}

private let clock = Date(timeIntervalSince1970: 1_700_000_000)

private func sample(_ root: String, seconds: Int, bytes: Int64) -> RadarDirectorySample {
    RadarDirectorySample(path: root, time: clock.addingTimeInterval(Double(seconds)), allocatedBytes: bytes)
}

private func change(_ scope: RadarVolumeScope, _ id: UInt64, _ leaf: String) -> RadarChange {
    RadarChange(eventID: id, path: scope.rootPath + "/" + leaf)
}

@Suite
struct RadarLiveTests {
    @Test func pathWindowCapacityKeepsNewerBaselinesWhenOtherPathsArriveLate() throws {
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10, maximumPaths: 1)
        var window = RadarGrowthWindow(settings)
        let first = "/fixtures/a"
        let second = "/fixtures/b"

        #expect(window.add(sample(first, seconds: 10, bytes: 100), attribution: .unknown) == nil)
        #expect(window.add(sample(second, seconds: 9, bytes: 100), attribution: .unknown) == nil)
        let firstBurst = window.add(sample(first, seconds: 11, bytes: 250), attribution: .unknown)
        #expect(firstBurst?.increaseBytes == 150)
        #expect(firstBurst?.windowStartedAt == clock.addingTimeInterval(10))

        #expect(window.add(sample(second, seconds: 13, bytes: 100), attribution: .unknown) == nil)
        #expect(window.add(sample(first, seconds: 12, bytes: 600), attribution: .unknown) == nil)
        let secondBurst = window.add(sample(second, seconds: 14, bytes: 260), attribution: .unknown)
        #expect(secondBurst?.increaseBytes == 160)
        #expect(secondBurst?.windowStartedAt == clock.addingTimeInterval(13))
    }

    @Test func pathWindowCapacityTieOrderIsStableAcrossArrivalAndDeviceKinds() throws {
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10, maximumPaths: 1)
        let first = "/fixtures/a"
        let second = "/fixtures/b"
        for order in [[first, second], [second, first]] {
            var window = RadarGrowthWindow(settings)
            for path in order {
                #expect(window.add(sample(path, seconds: 10, bytes: 100), attribution: .unknown) == nil)
            }
            let burst = window.add(sample(second, seconds: 11, bytes: 250), attribution: .unknown)
            #expect(burst?.increaseBytes == 150)
        }
        for order in [[nil, Int32(0)], [Int32(0), nil]] {
            var window = RadarGrowthWindow(settings)
            for device in order {
                #expect(window.add(sample(first, seconds: 10, bytes: 100), attribution: .unknown, originalDevice: device) == nil)
            }
            let burst = window.add(sample(first, seconds: 11, bytes: 250), attribution: .unknown, originalDevice: 0)
            #expect(burst?.increaseBytes == 150)
        }
    }

    @Test("密集观测保留未过期最早基线且样本数严格有界（#294）")
    func denseObservationsKeepUnexpiredBaselineWithinSampleLimit() throws {
        var window = RadarGrowthWindow(.standard)
        let path = "/fixtures/dense"

        // 复现 #294：标准配置（120s / 64 点 / 200_000_000 B），每秒增长 3_000_000 B，持续 67 秒
        for second in 0...66 {
            let result = window.add(
                sample(path, seconds: second, bytes: Int64(second) * 3_000_000),
                attribution: .unknown
            )
            #expect(result == nil)
            #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)
        }
        let rawBurst = window.add(sample(path, seconds: 67, bytes: 67 * 3_000_000), attribution: .unknown)
        let burst = try #require(rawBurst)
        #expect(burst.increaseBytes == 201_000_000)
        #expect(burst.windowStartedAt == clock)
        #expect(burst.observedAt == clock.addingTimeInterval(67))
        #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)

        // 长时间高频滑窗：t=0...27 过期后，未缺损时精准报警；若遇被压丢弃基线则明确报覆盖不足
        var sliding = RadarGrowthWindow(.standard)
        let slidingPath = "/fixtures/dense-sliding"
        for second in 0...80 {
            #expect(sliding.add(sample(slidingPath, seconds: second, bytes: 0), attribution: .unknown) == nil)
            #expect(sliding.sampleCount(for: slidingPath) <= RadarWindowConfiguration.standard.samplesPerPath)
        }
        var sawCoverageGap = false
        for second in 81...146 {
            let bytes = Int64(second - 80) * 3_000_000
            let evaluation = sliding.evaluate(sample(slidingPath, seconds: second, bytes: bytes), attribution: .unknown)
            if case .insufficientCoverage(.evictedBaselineInWindow) = evaluation {
                sawCoverageGap = true
            }
            if case .burst = evaluation {
                Issue.record("未超过阈值前不应触发 burst")
            }
            #expect(sliding.sampleCount(for: slidingPath) <= RadarWindowConfiguration.standard.samplesPerPath)
        }
        #expect(sawCoverageGap)
        // t=147..148 时随着压缩丢弃水位滑出窗口，恢复精确基线后触发（不续用过期点）
        var triggeredBurst: RadarBurstWrite?
        for second in 147...160 {
            let bytes = Int64(second - 80) * 3_000_000
            let evaluation = sliding.evaluate(sample(slidingPath, seconds: second, bytes: bytes), attribution: .unknown)
            if case let .burst(write) = evaluation {
                triggeredBurst = write
                break
            }
        }
        let slidingBurst = try #require(triggeredBurst)
        #expect(slidingBurst.increaseBytes > 200_000_000)
        #expect(slidingBurst.windowStartedAt >= slidingBurst.observedAt.addingTimeInterval(-120))
        #expect(sliding.sampleCount(for: slidingPath) <= RadarWindowConfiguration.standard.samplesPerPath)
    }

    @Test("滚动边界下被压掉基线显式区分覆盖不足，绝不误报或冒充未超阈值（#294）")
    func rollingBoundaryDistinguishesEvictedBaselineFromBelowThresholdAndShrink() throws {
        // 1. chatgpt-dot 审查反例：t=0,1 为 0 B，此后每秒 +1,667,000 B 至 t=121 达 200,040,000 B
        var window = RadarGrowthWindow(.standard)
        let path = "/fixtures/rolling-evicted"
        #expect(window.evaluate(sample(path, seconds: 0, bytes: 0), attribution: .unknown) == .insufficientCoverage(.singleSample))
        #expect(window.evaluate(sample(path, seconds: 1, bytes: 0), attribution: .unknown) == .belowThreshold(baselineTime: clock, netIncreaseBytes: 0))
        for second in 2...119 {
            let bytes = Int64(second - 1) * 1_667_000
            let evaluation = window.evaluate(sample(path, seconds: second, bytes: bytes), attribution: .unknown)
            #expect(evaluation == .belowThreshold(baselineTime: clock, netIncreaseBytes: bytes))
            #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)
        }
        // t=120 时 cutoff=0，t=0 仍未过期，精确差值为 198_373_000
        #expect(
            window.evaluate(sample(path, seconds: 120, bytes: 119 * 1_667_000), attribution: .unknown)
                == .belowThreshold(baselineTime: clock, netIncreaseBytes: 119 * 1_667_000)
        )
        // t=121 时 cutoff=1，t=0 过期而 t=1 已被预算压缩：必须显式报告覆盖不足而非 belowThreshold
        let t121Eval = window.evaluate(sample(path, seconds: 121, bytes: 120 * 1_667_000), attribution: .unknown)
        #expect(
            t121Eval == .insufficientCoverage(
                .evictedBaselineInWindow(
                    latestEvictedAt: clock.addingTimeInterval(1),
                    retainedBaselineAt: clock.addingTimeInterval(2)
                )
            )
        )
        #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)
        // t=122 时 cutoff=2，t=1 也自然过期，恢复精确基线 t=2
        #expect(
            window.evaluate(sample(path, seconds: 122, bytes: 120 * 1_667_000), attribution: .unknown)
                == .belowThreshold(baselineTime: clock.addingTimeInterval(2), netIncreaseBytes: 119 * 1_667_000)
        )

        // 2. 先缩小再增长的滚动缺失基线：t=0,1 为 300M，t=2..64 跌至 0，t=121 升至 250M
        // 真实 [1, 121] 为净减少 50M；由于 t=1 已被压缩，必须报覆盖不足且绝不误报 burst
        var shrinkWindow = RadarGrowthWindow(.standard)
        let shrinkPath = "/fixtures/rolling-shrink-evicted"
        _ = shrinkWindow.evaluate(sample(shrinkPath, seconds: 0, bytes: 300_000_000), attribution: .unknown)
        _ = shrinkWindow.evaluate(sample(shrinkPath, seconds: 1, bytes: 300_000_000), attribution: .unknown)
        for second in 2...120 {
            _ = shrinkWindow.evaluate(sample(shrinkPath, seconds: second, bytes: 0), attribution: .unknown)
        }
        let shrinkEval = shrinkWindow.evaluate(sample(shrinkPath, seconds: 121, bytes: 250_000_000), attribution: .unknown)
        #expect(
            shrinkEval == .insufficientCoverage(
                .evictedBaselineInWindow(
                    latestEvictedAt: clock.addingTimeInterval(1),
                    retainedBaselineAt: clock.addingTimeInterval(2)
                )
            )
        )
    }

    @Test("稀疏观测严格遵守恰等阈值与过期边界（#294）")
    func sparseThresholdAndExpirationBoundariesAreExact() throws {
        let path = "/fixtures/sparse"

        var withinWindow = RadarGrowthWindow(.standard)
        #expect(withinWindow.evaluate(sample(path, seconds: 0, bytes: 0), attribution: .unknown) == .insufficientCoverage(.singleSample))
        #expect(
            withinWindow.evaluate(sample(path, seconds: 119, bytes: 200_000_000), attribution: .unknown)
                == .belowThreshold(baselineTime: clock, netIncreaseBytes: 200_000_000)
        )
        let rawExactBoundary = withinWindow.add(sample(path, seconds: 120, bytes: 200_000_001), attribution: .unknown)
        let exactBoundary = try #require(rawExactBoundary)
        #expect(exactBoundary.windowStartedAt == clock)
        #expect(exactBoundary.increaseBytes == 200_000_001)

        // 基线严格过期（121 > 120）后绝不延长旧基线，仅剩单点显式报 singleSample
        var expiredWindow = RadarGrowthWindow(.standard)
        #expect(expiredWindow.evaluate(sample(path, seconds: 0, bytes: 0), attribution: .unknown) == .insufficientCoverage(.singleSample))
        #expect(expiredWindow.evaluate(sample(path, seconds: 121, bytes: 200_000_001), attribution: .unknown) == .insufficientCoverage(.singleSample))
        #expect(expiredWindow.sampleCount(for: path) == 1)
    }

    @Test("缩小再增长不累加单次上涨且最小样本上限不延长过期基线（#294）")
    func shrinkThenGrowUsesNetBaselineAndHandlesMinimumSampleLimit() throws {
        var window = RadarGrowthWindow(.standard)
        let path = "/fixtures/shrink-grow"
        #expect(window.evaluate(sample(path, seconds: 0, bytes: 100_000_000), attribution: .unknown) == .insufficientCoverage(.singleSample))
        for second in 1...64 {
            let bytes: Int64 = second <= 30 ? 100_000_000 - Int64(second) * 3_000_000 : Int64(second - 30) * 5_000_000
            #expect(window.add(sample(path, seconds: second, bytes: max(0, bytes)), attribution: .unknown) == nil)
        }
        // 相对 t=30 的低点已涨 250M，但相对未过期最早基线 t=0（100M）仅净增 150M
        #expect(
            window.evaluate(sample(path, seconds: 65, bytes: 250_000_000), attribution: .unknown)
                == .belowThreshold(baselineTime: clock, netIncreaseBytes: 150_000_000)
        )
        #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)
        let rawNetBurst = window.add(sample(path, seconds: 67, bytes: 300_000_001), attribution: .unknown)
        let netBurst = try #require(rawNetBurst)
        #expect(netBurst.windowStartedAt == clock)
        #expect(netBurst.increaseBytes == 200_000_001)

        // t=0 过期后以未过期的 t=50 低点作为最早基线重新起算
        var rolled = RadarGrowthWindow(.standard)
        #expect(rolled.add(sample(path, seconds: 0, bytes: 100_000_000), attribution: .unknown) == nil)
        #expect(rolled.add(sample(path, seconds: 50, bytes: 0), attribution: .unknown) == nil)
        let rawRolledBurst = rolled.add(sample(path, seconds: 121, bytes: 200_000_001), attribution: .unknown)
        let rolledBurst = try #require(rawRolledBurst)
        #expect(rolledBurst.windowStartedAt == clock.addingTimeInterval(50))
        #expect(rolledBurst.increaseBytes == 200_000_001)

        // samplesPerPath == 2：未过期期间始终保留最早基线，过期后明确报 evictedBaselineInWindow
        let minSettings = try RadarWindowConfiguration(
            thresholdBytes: 200_000_000, windowSeconds: 120, maximumPaths: 4, samplesPerPath: 2
        )
        var minWindow = RadarGrowthWindow(minSettings)
        for second in 0...66 {
            #expect(minWindow.add(sample(path, seconds: second, bytes: Int64(second) * 3_000_000), attribution: .unknown) == nil)
            #expect(minWindow.sampleCount(for: path) <= 2)
        }
        let rawMinBurst = minWindow.add(sample(path, seconds: 67, bytes: 67 * 3_000_000), attribution: .unknown)
        let minBurst = try #require(rawMinBurst)
        #expect(minBurst.windowStartedAt == clock)
        #expect(minBurst.increaseBytes == 201_000_000)

        var minExpired = RadarGrowthWindow(minSettings)
        for second in 0...120 {
            #expect(minExpired.add(sample(path, seconds: second, bytes: Int64(second) * 1_500_000), attribution: .unknown) == nil)
        }
        let minExpiredEval = minExpired.evaluate(sample(path, seconds: 121, bytes: 121 * 1_500_000), attribution: .unknown)
        #expect(
            minExpiredEval == .insufficientCoverage(
                .evictedBaselineInWindow(
                    latestEvictedAt: clock.addingTimeInterval(119),
                    retainedBaselineAt: clock.addingTimeInterval(120)
                )
            )
        )
        #expect(minExpired.sampleCount(for: path) == 2)
    }

    @Test("密集观测下冷却期与设备隔离保持准确（#294）")
    func denseObservationsPreserveCooldownAndDeviceIsolation() throws {
        var window = RadarGrowthWindow(.standard)
        let path = "/fixtures/cooldown-device"

        // t=67 触发首次报警后，t=68...186 持续上涨均受 120s 冷却抑制
        for second in 0...66 {
            #expect(window.add(sample(path, seconds: second, bytes: Int64(second) * 3_000_000), attribution: .unknown) == nil)
        }
        let rawFirstBurst = window.add(sample(path, seconds: 67, bytes: 67 * 3_000_000), attribution: .unknown)
        let firstBurst = try #require(rawFirstBurst)
        #expect(firstBurst.windowStartedAt == clock)
        for second in 68...186 {
            #expect(
                window.evaluate(sample(path, seconds: second, bytes: Int64(second) * 3_000_000), attribution: .unknown)
                    == .suppressedByCooldown(lastBurst: clock.addingTimeInterval(67))
            )
            #expect(window.sampleCount(for: path) <= RadarWindowConfiguration.standard.samplesPerPath)
        }
        // 冷却到期后：若基线完整则恰好在 187 触发；若被压缩则显式报告覆盖不足
        let afterCooldown = window.evaluate(sample(path, seconds: 187, bytes: 187 * 3_000_000), attribution: .unknown)
        switch afterCooldown {
        case let .burst(write):
            #expect(write.observedAt == clock.addingTimeInterval(187))
        case .insufficientCoverage(.evictedBaselineInWindow):
            break
        default:
            Issue.record("冷却到期后应为 burst 或 evictedBaselineInWindow，实际为 \(afterCooldown)")
        }

        // 无压缩稀疏冷却：恰好 t=187 到期立即触发 burst
        var sparseCooldown = RadarGrowthWindow(.standard)
        _ = sparseCooldown.evaluate(sample(path, seconds: 0, bytes: 0), attribution: .unknown)
        let sparseFirst = sparseCooldown.add(sample(path, seconds: 67, bytes: 201_000_000), attribution: .unknown)
        #expect(sparseFirst != nil)
        #expect(
            sparseCooldown.evaluate(sample(path, seconds: 186, bytes: 500_000_000), attribution: .unknown)
                == .suppressedByCooldown(lastBurst: clock.addingTimeInterval(67))
        )
        let rawSparseSecond = sparseCooldown.add(sample(path, seconds: 187, bytes: 500_000_000), attribution: .unknown)
        let sparseSecond = try #require(rawSparseSecond)
        #expect(sparseSecond.observedAt == clock.addingTimeInterval(187))
        #expect(sparseSecond.windowStartedAt == clock.addingTimeInterval(67))

        // 设备隔离：同一路径不同 originalDevice（nil / 1 / 2）互不借用基线也不互相挤占样本上限
        var isolated = RadarGrowthWindow(.standard)
        let sharedPath = "/fixtures/shared-device-path"
        let devices: [Int32?] = [nil, 1, 2]
        for second in 0...66 {
            for device in devices {
                let factor: Int64 = device == 1 ? 3_000_000 : (device == 2 ? 1_000_000 : 0)
                let result = isolated.add(
                    sample(sharedPath, seconds: second, bytes: Int64(second) * factor),
                    attribution: .unknown,
                    originalDevice: device
                )
                #expect(result == nil)
                #expect(isolated.sampleCount(for: sharedPath, originalDevice: device) <= RadarWindowConfiguration.standard.samplesPerPath)
            }
        }
        #expect(isolated.add(sample(sharedPath, seconds: 67, bytes: 0), attribution: .unknown, originalDevice: nil) == nil)
        let rawDev1Burst = isolated.add(sample(sharedPath, seconds: 67, bytes: 67 * 3_000_000), attribution: .unknown, originalDevice: 1)
        let dev1Burst = try #require(rawDev1Burst)
        #expect(dev1Burst.windowStartedAt == clock)
        #expect(dev1Burst.increaseBytes == 201_000_000)
        #expect(isolated.add(sample(sharedPath, seconds: 67, bytes: 67 * 1_000_000), attribution: .unknown, originalDevice: 2) == nil)
    }

    @Test func sameIDFrontierResumesInclusivelyAndAckCannotRemoveNewerPendingObservation() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let one = change(scope, 7, "first")
        let two = change(scope, 7, "second")
        let replacement = change(scope, 12, "first")
        let oldGeneration: UUID
        do {
            let writer = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await writer.beginCapture()
            let result = try await writer.ingest(.changes([one]))
            oldGeneration = result.progress.generation
            #expect(result.progress.resumeMode == .after(6))
            #expect(result.progress.pendingChanges == [one])
            try await writer.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        try await reopened.beginCapture()
        let replay = try await reopened.ingest(.changes([change(scope, 6, "stale"), one, two, replacement]))
        #expect(replay.progress.lastEventID == 12 && replay.progress.resumeMode == .after(11))
        #expect(replay.progress.pendingChanges == [two, replacement])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: oldGeneration, changes: [one, two]) == 1)
        #expect(await reopened.progress().pendingChanges == [replacement])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: oldGeneration, changes: [two]) == 0)
    }

    @Test func historyLossPersistsBeforeRecoveryAndStopsUnprovenCursorMovement() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let seen = change(scope, 14, "pending")
        let restartGeneration: UUID
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await tracker.beginCapture()
            let result = try await tracker.ingest(.changes([seen]))
            restartGeneration = result.progress.generation
            _ = try await tracker.ingest(.historyLost(.nativeOverflow))
            _ = try await tracker.ingest(.changes([change(scope, 91, "unverified")]))
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        let paused = await reopened.progress()
        #expect(paused.lastEventID == 14 && paused.requiresRescan == .nativeOverflow && paused.resumeMode == nil)
        #expect(paused.pendingChanges == [seen])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: restartGeneration, changes: [seen]) == 0)
        await #expect(throws: SpaceGuardError.self) {
            try await reopened.installVerifiedRetainedBaseline(through: 13, samples: [])
        }
        try await reopened.installVerifiedRetainedBaseline(through: 17, samples: [])
        let recovered = await reopened.progress()
        #expect(recovered.generation != restartGeneration && recovered.requiresRescan == nil)
        #expect(recovered.resumeMode == .after(17) && recovered.pendingChanges.isEmpty)
        try await reopened.beginCapture()
        let boundary = try await reopened.ingest(.changes([change(scope, 17, "covered"), change(scope, 19, "next")]))
        #expect(boundary.progress.pendingChanges == [change(scope, 19, "next")])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: restartGeneration, changes: boundary.progress.pendingChanges) == 0)
    }

    @Test func missingCheckpointJournalRotationAndWrapRequireExplicitRecovery() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
            #expect(await tracker.progress().requiresRescan == .checkpointMissing)
            #expect(await tracker.progress().resumeMode == nil)
            try await tracker.installVerifiedRetainedBaseline(through: 50, samples: [])
            try await tracker.beginCapture()
            _ = try await tracker.ingest(.historyLost(.eventIDsWrapped))
        }
        let other = try fixture.syntheticScope()
        #expect(throws: SpaceGuardError.self) {
            try RadarLiveTracker(scope: other, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        #expect(await reopened.progress().requiresRescan == .eventIDsWrapped)
        try await reopened.installVerifiedRetainedBaseline(through: 3, samples: [])
        #expect(await reopened.progress().resumeMode == .after(3))
    }

    @Test func boundedBacklogStopsBeforeAcceptingMoreEventsOrSilentPathLoss() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
        try await tracker.beginCapture()
        let small = change(scope, 2, "first")
        _ = try await tracker.ingest(.changes([small]))
        let full = (3...130).map { change(scope, UInt64($0), "synthetic-\($0)") }
        let overCapacity = try await tracker.ingest(.changes(full))
        #expect(overCapacity.progress.requiresRescan == .consumerBackpressure)
        #expect(overCapacity.progress.lastEventID == 2 && overCapacity.progress.pendingChanges == [small])
        #expect(overCapacity.progress.resumeMode == nil && overCapacity.newBursts.isEmpty)
    }

    @Test func writeFailureAfterCaptureDoesNotAdvanceCursorAndUncleanRestartRequiresRescan() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let onDisk = fixture.journal.appendingPathComponent("radar-state-v1.json")
        let saved = fixture.journal.appendingPathComponent("fixture-valid-state")
        let event = change(scope, 9, "fixture")
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await tracker.beginCapture()
            #expect(throws: SpaceGuardError.self) {
                try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            }
            try FileManager.default.moveItem(at: onDisk, to: saved)
            try FileManager.default.createDirectory(at: onDisk, withIntermediateDirectories: false)
            await #expect(throws: SpaceGuardError.self) { try await tracker.ingest(.changes([event])) }
            #expect(await tracker.progress().lastEventID == nil)
            #expect(await tracker.progress().pendingChanges.isEmpty)
            #expect(await tracker.progress().requiresRescan == .checkpointUnwritable)
            try FileManager.default.removeItem(at: onDisk)
            try FileManager.default.moveItem(at: saved, to: onDisk)

            let ignored = try await tracker.ingest(.changes([change(scope, 11, "later")]))
            #expect(ignored.progress.lastEventID == nil && ignored.progress.resumeMode == nil)
            // 有意不写正常停止记录，模拟进程在 I/O 失效后退出。
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        #expect(await reopened.progress().requiresRescan == .unexpectedStop)
        #expect(await reopened.progress().resumeMode == nil)
        try await reopened.installVerifiedRetainedBaseline(through: 12, samples: [])
        #expect(await reopened.progress().resumeMode == .after(12))
    }

    @Test func burstUsesNetWindowAndKeepsMeasuredFactSeparateFromOpenHandleHint() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        let measured = scope.rootPath
        let process = try RadarProcessHint(pid: 42, name: "synthetic-fixture", ancestorPIDs: [5])
        let firstBurst: RadarBurstWrite
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
            try await tracker.beginCapture()
            try await tracker.seedGrowthBaseline([sample(measured, seconds: 0, bytes: 1_000)])
            for observation in [(1, 1_100), (2, 900), (3, 1_050)] {
                let status = try await tracker.ingest(
                    .changes([change(scope, UInt64(observation.0), "sample")]),
                    samples: [sample(measured, seconds: observation.0, bytes: Int64(observation.1))]
                )
                #expect(status.newBursts.isEmpty)
            }
            let output = try await tracker.ingest(
                .changes([change(scope, 4, "sample")]), samples: [sample(measured, seconds: 4, bytes: 1_140)],
                processHints: [measured: process]
            )
            firstBurst = try #require(output.newBursts.first)
            #expect(firstBurst.increaseBytes == 140)
            #expect(firstBurst.attribution == .openHandleObserved(process))
            let alarmRepeat = try await tracker.ingest(
                .changes([change(scope, 5, "sample")]), samples: [sample(measured, seconds: 5, bytes: 1_400)]
            )
            #expect(alarmRepeat.newBursts.isEmpty)
            try await tracker.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        #expect(await reopened.progress().recentBursts == [firstBurst])
        #expect(try await reopened.acknowledgePersistedBursts(ids: [firstBurst.id]) == 1)
        #expect(try await reopened.acknowledgePersistedBursts(ids: [firstBurst.id]) == 0)
    }

    @Test func canonicallyEquivalentButByteDistinctPathsNeverShareGrowthBaseline() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, settings, composed, decomposed) = try fixture.byteDistinctGrowthInputs()
        #expect(composed == decomposed && !composed.utf8.elementsEqual(decomposed.utf8))
        let stored: RadarBurstWrite
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
            try await tracker.beginCapture()
            try await tracker.seedGrowthBaseline([sample(composed, seconds: 0, bytes: 1_000)])
            let unmatched = try await tracker.ingest(
                .changes([RadarChange(eventID: 1, path: decomposed + "/fixture")]),
                samples: [sample(decomposed, seconds: 1, bytes: 1_350)]
            )
            #expect(unmatched.newBursts.isEmpty)
            let matched = try await tracker.ingest(
                .changes([RadarChange(eventID: 2, path: composed + "/fixture")]),
                samples: [sample(composed, seconds: 2, bytes: 1_300)]
            )
            stored = try #require(matched.newBursts.first)
            #expect(stored.path.utf8.elementsEqual(composed.utf8))
            #expect(stored.increaseBytes == 300 && stored.attribution == .unknown)
            try await tracker.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
        let afterReopen = await reopened.progress().recentBursts
        #expect(afterReopen == [stored])
        #expect(afterReopen.first?.path.utf8.elementsEqual(composed.utf8) == true)
    }

    @Test func injectedHandleHintForByteDistinctPathCannotReplaceUnknownAttribution() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, settings, composed, decomposed) = try fixture.byteDistinctGrowthInputs()
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        try await tracker.beginCapture()
        try await tracker.seedGrowthBaseline([sample(decomposed, seconds: 0, bytes: 1_000)])
        let outcome = try await tracker.ingest(
            .changes([RadarChange(eventID: 1, path: decomposed + "/fixture")]),
            samples: [sample(composed, seconds: 1, bytes: 1_100), sample(decomposed, seconds: 1, bytes: 1_300)],
            processHints: [composed: try RadarProcessHint(pid: 42, name: "synthetic-fixture")]
        )
        let burst = try #require(outcome.newBursts.first)
        #expect(burst.path.utf8.elementsEqual(decomposed.utf8) && burst.increaseBytes == 300)
        #expect(burst.attribution == .unknown)
        #expect(await tracker.progress().recentBursts == [burst])
        try await tracker.finishCapture()
    }

    @Test func nativeMailboxPublishesOneTerminalLossInsteadOfPartialBacklog() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let mailbox = RadarSignalMailbox(capacity: 1)
        #expect(mailbox.offer(.changes([change(scope, 4, "first")])))
        #expect(!mailbox.offer(.changes([change(scope, 5, "second")])))
        #expect(!mailbox.offer(.changes([change(scope, 6, "third")])))
        #expect(await mailbox.next() == .historyLost(.consumerBackpressure))
        #expect(await mailbox.next() == nil)
        mailbox.finish()
        #expect(mailbox.stoppedBecause == .consumerBackpressure)
        let stopped = RadarSignalMailbox(capacity: 1)
        #expect(stopped.offer(.changes([change(scope, 7, "still-buffered")])))
        stopped.finish()
        #expect(stopped.stoppedBecause == .stoppedWithPending)
        #expect(await stopped.next() == nil)
    }

    @Test func retainedBurstCapacityDoesNotEraseAnyUnacknowledgedRecord() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        try await tracker.beginCapture()
        var emitted: [RadarBurstWrite] = []
        for index in 0...RadarJournalState.maximumBursts {
            let startID = UInt64(2 * index + 1)
            let seconds = index * 20
            _ = try await tracker.ingest(
                .changes([change(scope, startID, "sample")]), samples: [sample(scope.rootPath, seconds: seconds, bytes: 0)]
            )
            let growth = try await tracker.ingest(
                .changes([change(scope, startID + 1, "sample")]),
                samples: [sample(scope.rootPath, seconds: seconds + 1, bytes: 200)]
            )
            if index == RadarJournalState.maximumBursts {
                #expect(growth.progress.requiresRescan == .consumerBackpressure)
                #expect(growth.progress.lastEventID == startID && growth.newBursts.isEmpty)
            } else {
                emitted.append(try #require(growth.newBursts.first))
            }
        }
        #expect(await tracker.progress().recentBursts == emitted)
    }

    @Test func nativeLocalFileChangeProducesDurableBurstWithExplicitlyUnknownProcess() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, device) = try fixture.nativeScope()
        let (produced, terminal) = try await observeNativeFixture(fixture, scope: scope, device: device)
        #expect(produced.increaseBytes >= 65_536)
        #expect(produced.attribution == .unknown)
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        let state = await reopened.progress()
        #expect(state.lastEventID != nil && state.requiresRescan == terminal)
        #expect(state.recentBursts == [produced])
        #expect(state.pendingChanges.contains { $0.path == scope.rootPath + "/native.bin" })
    }

    private func observeNativeFixture(
        _ fixture: RadarFixture, scope: RadarVolumeScope, device: Int32
    ) async throws -> (RadarBurstWrite, RadarLossReason?) {
        let threshold = try RadarWindowConfiguration(thresholdBytes: 1_024, windowSeconds: 30)
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: threshold)
        try await tracker.seedGrowthBaseline([RadarDirectorySample(path: scope.rootPath, time: Date(), allocatedBytes: 0)])
        let started = try await tracker.beginCapture()
        let resume = try #require(started.resumeMode)
        let subscription = try RadarFSEvents.start(scope: scope, device: device, resume: resume)
        defer { subscription.cancel() }
        let physical = scope.rootPath + "/native.bin"
        let observed = try await withThrowingTaskGroup(of: RadarBurstWrite.self) { group in
            group.addTask {
                for await signal in subscription.signals {
                    switch signal {
                    case let .historyLost(reason):
                        throw SpaceGuardError.storageError(reason: "native test got history loss: \(reason)")
                    case let .changes(batch):
                        guard batch.contains(where: { $0.path == physical }) else { continue }
                        var statResult = stat()
                        guard Darwin.lstat(physical, &statResult) == 0 else {
                            throw SpaceGuardError.storageError(reason: "temporary burst measurement failed")
                        }
                        let measured = RadarDirectorySample(
                            path: scope.rootPath, time: Date(), allocatedBytes: Int64(statResult.st_blocks) * 512
                        )
                        let output = try await tracker.ingest(signal, samples: [measured])
                        return try #require(output.newBursts.first)
                    }
                }
                throw SpaceGuardError.storageError(reason: "native radar stream ended before test write")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(8))
                throw SpaceGuardError.storageError(reason: "native radar did not observe the temporary write in time")
            }
            defer { group.cancelAll() }
            try await Task.sleep(for: .milliseconds(250))
            try Data(repeating: 0x53, count: 131_072).write(to: URL(fileURLWithPath: physical))
            return try #require(await group.next())
        }
        let terminal = await subscription.cancelAndWait()
        try await tracker.finishCapture(terminalLoss: terminal)
        var iterator = subscription.signals.makeAsyncIterator()
        if let remainder = await iterator.next() {
            #expect(terminal.map(RadarSignal.historyLost) == remainder)
        }
        #expect(await iterator.next() == nil)
        return (observed, terminal)
    }
}
