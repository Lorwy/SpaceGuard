import Foundation
import SpaceGuardCore
import SpaceGuardStorage
import SwiftUI

/// 总览与增长视图的数据呈现模式（区分真实扫描与纯内存示例）。
public enum InsightPresentation: String, Sendable, Hashable {
    /// 真实扫描或历史账本模式
    case scan
    /// 确定性内存合成示例模式（不访问磁盘或本机历史账本）
    case example
}

/// 主窗口总览与增长页的示例场景枚举。
public enum InsightExampleScenario: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// 标准同卷同根完整示例（含四口径、四窗口、Top 5、跨阈值未知条目与三时间口径近期新增）
    case standard
    /// 未知覆盖与权限缺口示例（验证缺口拦截与保守未知口径）
    case unknownCoverage
    /// 空数据示例（验证无合成快照时的只读空态）
    case empty

    public var id: String { rawValue }

    /// 分段选择器展示名称
    public var title: String {
        switch self {
        case .standard:
            return "标准示例"
        case .unknownCoverage:
            return "未知覆盖"
        case .empty:
            return "空数据"
        }
    }
}

/// 单个示例场景下的完整只读数据载荷。
public struct InsightExamplePayload: Sendable {
    /// 四口径容量拆解（空数据场景为 `nil`）
    public let capacityBreakdown: OverviewCapacityBreakdown?
    /// 覆盖率与权限缺口摘要（空数据场景为 `nil`）
    public let coverageSummary: OverviewCoverageSummary?
    /// 同卷同根历史快照批次
    public let historicalBatches: [SnapshotBatch]
    /// 当前最新快照批次（空数据场景为 `nil`）
    public let currentBatch: SnapshotBatch?
    /// 近期新增文件列表（三时间口径分离）
    public let recentItems: [RecentAdditionItem]
    /// 固定参考时刻（保证多轮测试与展示确定性）
    public let referenceDate: Date

    /// 创建示例数据载荷。
    public init(
        capacityBreakdown: OverviewCapacityBreakdown?,
        coverageSummary: OverviewCoverageSummary?,
        historicalBatches: [SnapshotBatch],
        currentBatch: SnapshotBatch?,
        recentItems: [RecentAdditionItem],
        referenceDate: Date
    ) {
        self.capacityBreakdown = capacityBreakdown
        self.coverageSummary = coverageSummary
        self.historicalBatches = historicalBatches
        self.currentBatch = currentBatch
        self.recentItems = recentItems
        self.referenceDate = referenceDate
    }
}

/// 确定性内存合成数据集（全部使用虚拟路径 `spaceguard-example:/DemoRoot`，绝不访问磁盘或真实账本）。
public enum InsightExampleDataset {
    /// 示例虚拟根目录路径
    public static let rootPath = "spaceguard-example:/DemoRoot"

    /// 固定示例卷 UUID（用于同卷校验）
    public static let volumeUUID = UUID(
        uuid: (0x53, 0x50, 0x41, 0x43, 0x45, 0x47, 0x55, 0x41, 0x52, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01)
    )

    /// 固定示例卷设备号
    public static let volumeID: UInt64 = 7_001

    /// 固定参考时刻（2025-12-08T16:00:00Z / 北京时间 2025-12-09T00:00:00+08:00）
    public static let referenceDate = Date(timeIntervalSince1970: 1_765_209_600)

    private struct DirectorySeries {
        let fileID: UInt64
        let name: String
        let path: String
        let bytes30d: Int64?
        let bytes7d: Int64?
        let bytes24h: Int64?
        let bytes1h: Int64?
        let bytesCurrent: Int64?
        let fileCount: Int64
    }

    private static let directorySeries: [DirectorySeries] = [
        DirectorySeries(
            fileID: 101,
            name: "DerivedData",
            path: "\(rootPath)/Developer/DerivedData",
            bytes30d: 4_000_000_000,
            bytes7d: 7_200_000_000,
            bytes24h: 9_600_000_000,
            bytes1h: 11_400_000_000,
            bytesCurrent: 12_500_000_000,
            fileCount: 4_820
        ),
        DirectorySeries(
            fileID: 102,
            name: "ModelCache",
            path: "\(rootPath)/AI/ModelCache",
            bytes30d: 1_500_000_000,
            bytes7d: 2_800_000_000,
            bytes24h: 5_100_000_000,
            bytes1h: 6_800_000_000,
            bytesCurrent: 7_600_000_000,
            fileCount: 164
        ),
        DirectorySeries(
            fileID: 103,
            name: "BuildArtifacts",
            path: "\(rootPath)/Projects/BuildArtifacts",
            bytes30d: 1_200_000_000,
            bytes7d: 2_400_000_000,
            bytes24h: 3_100_000_000,
            bytes1h: 3_750_000_000,
            bytesCurrent: 4_350_000_000,
            fileCount: 2_190
        ),
        DirectorySeries(
            fileID: 104,
            name: "RenderScratch",
            path: "\(rootPath)/Studio/RenderScratch",
            bytes30d: 800_000_000,
            bytes7d: 1_600_000_000,
            bytes24h: 2_200_000_000,
            bytes1h: 2_650_000_000,
            bytesCurrent: 3_100_000_000,
            fileCount: 640
        ),
        DirectorySeries(
            fileID: 105,
            name: "PackageCache",
            path: "\(rootPath)/Caches/PackageCache",
            bytes30d: 900_000_000,
            bytes7d: 1_300_000_000,
            bytes24h: 1_700_000_000,
            bytes1h: 2_050_000_000,
            bytesCurrent: 2_350_000_000,
            fileCount: 1_520
        ),
        DirectorySeries(
            fileID: 106,
            name: "LogsArchive",
            path: "\(rootPath)/Library/LogsArchive",
            bytes30d: 400_000_000,
            bytes7d: 600_000_000,
            bytes24h: 850_000_000,
            bytes1h: 1_020_000_000,
            bytesCurrent: 1_180_000_000,
            fileCount: 910
        ),
        DirectorySeries(
            fileID: 107,
            name: "TempExports",
            path: "\(rootPath)/Exports/TempExports",
            bytes30d: 2_900_000_000,
            bytes7d: 2_500_000_000,
            bytes24h: 2_200_000_000,
            bytes1h: 1_900_000_000,
            bytesCurrent: 1_720_000_000,
            fileCount: 38
        ),
        // 仅在历史批次存在、当前批次缺席（用于验证在 snapshotsOnly 证据下不把缺失误判为已移除）
        DirectorySeries(
            fileID: 108,
            name: "ThresholdArchive",
            path: "\(rootPath)/Archives/ThresholdArchive",
            bytes30d: 280_000_000,
            bytes7d: 280_000_000,
            bytes24h: 280_000_000,
            bytes1h: 280_000_000,
            bytesCurrent: nil,
            fileCount: 45
        )
    ]

    /// 按指定示例场景生成确定性数据载荷。
    public static func payload(for scenario: InsightExampleScenario) -> InsightExamplePayload {
        switch scenario {
        case .standard:
            return standardPayload()
        case .unknownCoverage:
            return unknownCoveragePayload()
        case .empty:
            return emptyPayload()
        }
    }

    private static func standardPayload() -> InsightExamplePayload {
        let t0 = referenceDate
        let batch30d = makeBatch(
            scanID: 1,
            capturedAt: t0.addingTimeInterval(-GrowthTimeWindow.thirtyDays.timeInterval),
            verifiedRootBytes: 15_200_000_000,
            bytesSelector: { $0.bytes30d }
        )
        let batch7d = makeBatch(
            scanID: 2,
            capturedAt: t0.addingTimeInterval(-GrowthTimeWindow.sevenDays.timeInterval),
            verifiedRootBytes: 21_400_000_000,
            bytesSelector: { $0.bytes7d }
        )
        let batch24h = makeBatch(
            scanID: 3,
            capturedAt: t0.addingTimeInterval(-GrowthTimeWindow.twentyFourHours.timeInterval),
            verifiedRootBytes: 27_900_000_000,
            bytesSelector: { $0.bytes24h }
        )
        let batch1h = makeBatch(
            scanID: 4,
            capturedAt: t0.addingTimeInterval(-GrowthTimeWindow.oneHour.timeInterval),
            verifiedRootBytes: 32_800_000_000,
            bytesSelector: { $0.bytes1h }
        )
        let currentBatch = makeBatch(
            scanID: 5,
            capturedAt: t0,
            verifiedRootBytes: 36_200_000_000,
            bytesSelector: { $0.bytesCurrent }
        )

        let capacity = OverviewCapacityBreakdown(
            logicalBytes: 42_800_000_000,
            allocatedBytes: 36_200_000_000,
            estimatedReclaimableBytes: 4_800_000_000,
            actualFreedBytes: nil
        )
        let coverage = OverviewCoverageSummary(
            coverageScope: .complete,
            coverageReasons: [],
            scannedCount: 12_480,
            inaccessibleCount: 0,
            datalessSkippedCount: 0,
            volumeBoundaryCount: 0
        )

        return InsightExamplePayload(
            capacityBreakdown: capacity,
            coverageSummary: coverage,
            historicalBatches: [batch30d, batch7d, batch24h, batch1h],
            currentBatch: currentBatch,
            recentItems: standardRecentItems(referenceDate: t0),
            referenceDate: t0
        )
    }

    private static func unknownCoveragePayload() -> InsightExamplePayload {
        let t0 = referenceDate
        let baseline = makeBatch(
            scanID: 11,
            capturedAt: t0.addingTimeInterval(-GrowthTimeWindow.twentyFourHours.timeInterval),
            verifiedRootBytes: 27_900_000_000,
            bytesSelector: { $0.bytes24h }
        )

        let currentSnapshots: [DirectorySnapshot] = directorySeries.compactMap { item in
            guard let bytes = item.bytesCurrent else { return nil }
            return DirectorySnapshot(
                identity: FileIdentity(volumeID: volumeID, fileID: item.fileID),
                path: item.path,
                capturedAt: t0,
                allocatedBytes: bytes,
                fileCount: item.fileCount
            )
        }

        let partialCurrent = SnapshotBatch(
            scanID: 12,
            rootPath: rootPath,
            volumeUUID: volumeUUID,
            volumeID: volumeID,
            capturedAt: t0,
            coverageScope: .partialWithGaps,
            coverageReasons: [.hasInaccessiblePaths, .hasSkippedDataless, .hasVolumeBoundary],
            inaccessibleCount: 12,
            gapPaths: ["\(rootPath)/ProtectedVault"],
            snapshots: currentSnapshots,
            verifiedRootAllocatedBytes: nil,
            existenceEvidence: .snapshotsOnly
        )

        let capacity = OverviewCapacityBreakdown(
            logicalBytes: 34_600_000_000,
            allocatedBytes: 29_400_000_000,
            estimatedReclaimableBytes: nil,
            actualFreedBytes: nil
        )
        let coverage = OverviewCoverageSummary(
            coverageScope: .partialWithGaps,
            coverageReasons: [.hasInaccessiblePaths, .hasSkippedDataless, .hasVolumeBoundary],
            scannedCount: 8_640,
            inaccessibleCount: 12,
            datalessSkippedCount: 2,
            volumeBoundaryCount: 1
        )

        return InsightExamplePayload(
            capacityBreakdown: capacity,
            coverageSummary: coverage,
            historicalBatches: [baseline],
            currentBatch: partialCurrent,
            recentItems: [],
            referenceDate: t0
        )
    }

    private static func emptyPayload() -> InsightExamplePayload {
        InsightExamplePayload(
            capacityBreakdown: nil,
            coverageSummary: nil,
            historicalBatches: [],
            currentBatch: nil,
            recentItems: [],
            referenceDate: referenceDate
        )
    }

    private static func makeBatch(
        scanID: Int64,
        capturedAt: Date,
        verifiedRootBytes: Int64,
        bytesSelector: (DirectorySeries) -> Int64?
    ) -> SnapshotBatch {
        let snapshots: [DirectorySnapshot] = directorySeries.compactMap { item in
            guard let bytes = bytesSelector(item) else { return nil }
            return DirectorySnapshot(
                identity: FileIdentity(volumeID: volumeID, fileID: item.fileID),
                path: item.path,
                capturedAt: capturedAt,
                allocatedBytes: bytes,
                fileCount: item.fileCount
            )
        }

        return SnapshotBatch(
            scanID: scanID,
            rootPath: rootPath,
            volumeUUID: volumeUUID,
            volumeID: volumeID,
            capturedAt: capturedAt,
            coverageScope: .complete,
            coverageReasons: [],
            inaccessibleCount: 0,
            gapPaths: [],
            snapshots: snapshots,
            verifiedRootAllocatedBytes: verifiedRootBytes,
            existenceEvidence: .snapshotsOnly
        )
    }

    private static func standardRecentItems(referenceDate: Date) -> [RecentAdditionItem] {
        [
            RecentAdditionItem(
                identity: FileIdentity(volumeID: volumeID, fileID: 501),
                name: "build-index-2026.db",
                path: "\(rootPath)/Developer/DerivedData/build-index-2026.db",
                logicalBytes: 620_000_000,
                allocatedBytes: 624_000_000,
                firstSeenAt: referenceDate,
                createdAt: referenceDate.addingTimeInterval(-300),
                dateAddedAt: nil,
                isFirstSeenBackedByPersistentLedger: false
            ),
            RecentAdditionItem(
                identity: FileIdentity(volumeID: volumeID, fileID: 502),
                name: "qwen-weights-part2.safetensors",
                path: "\(rootPath)/AI/ModelCache/qwen-weights-part2.safetensors",
                logicalBytes: 1_900_000_000,
                allocatedBytes: 1_920_000_000,
                firstSeenAt: referenceDate.addingTimeInterval(-3 * 86_400),
                createdAt: referenceDate.addingTimeInterval(-3 * 86_400 - 1_800),
                dateAddedAt: referenceDate.addingTimeInterval(-3 * 86_400),
                isFirstSeenBackedByPersistentLedger: false
            ),
            RecentAdditionItem(
                identity: FileIdentity(volumeID: volumeID, fileID: 503),
                name: "release-archive-14.zip",
                path: "\(rootPath)/Projects/BuildArtifacts/release-archive-14.zip",
                logicalBytes: 840_000_000,
                allocatedBytes: 844_000_000,
                firstSeenAt: referenceDate.addingTimeInterval(-15 * 86_400),
                createdAt: referenceDate.addingTimeInterval(-15 * 86_400),
                dateAddedAt: nil,
                isFirstSeenBackedByPersistentLedger: false
            ),
            RecentAdditionItem(
                identity: FileIdentity(volumeID: volumeID, fileID: 504),
                name: "legacy-sdk-archive.tar",
                path: "\(rootPath)/Caches/PackageCache/legacy-sdk-archive.tar",
                logicalBytes: 1_150_000_000,
                allocatedBytes: 1_160_000_000,
                firstSeenAt: referenceDate.addingTimeInterval(-60),
                createdAt: referenceDate.addingTimeInterval(-120 * 86_400),
                dateAddedAt: referenceDate.addingTimeInterval(-60),
                isFirstSeenBackedByPersistentLedger: false
            ),
            // 超过 30 天边界，仅用于验证默认分组自动排除
            RecentAdditionItem(
                identity: FileIdentity(volumeID: volumeID, fileID: 505),
                name: "old-baseline-snapshot.bin",
                path: "\(rootPath)/Archives/old-baseline-snapshot.bin",
                logicalBytes: 300_000_000,
                allocatedBytes: 300_000_000,
                firstSeenAt: referenceDate.addingTimeInterval(-45 * 86_400),
                createdAt: referenceDate.addingTimeInterval(-45 * 86_400),
                dateAddedAt: nil,
                isFirstSeenBackedByPersistentLedger: false
            )
        ]
    }
}

/// 总览页与增长页共用的只读示例横幅（显式标示「示例数据」并提供场景切换）。
struct InsightExampleBanner: View {
    let title: String
    @Binding var scenario: InsightExampleScenario

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title2.bold())
                    Label("示例数据", systemImage: "flask.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.tint)
                }

                Spacer()

                Picker("示例场景", selection: $scenario) {
                    ForEach(InsightExampleScenario.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
            }

            Text("仅展示同卷同根确定性内存合成快照，未扫描本机磁盘，未读取真实历史账本，不提供直接删除。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.22))
    }
}

/// 本机权限卡片展示模式：显式区分「被动只读说明」与「可操作引导」，由生产渲染唯一消费。
enum LocalFDAPresentationMode: Sendable, Equatable {
    /// 仅展示本机权限状态、扫描范围与覆盖缺口，不暴露任何操作按钮或权限副作用入口。
    case passiveNoticeOnly
    /// 展示完整引导与受控操作按钮（重新检测 / 未授权时前往系统设置）。
    case interactiveGuide
}

/// 本机权限卡片允许暴露的操作动作。
enum LocalFDAAction: String, Sendable, Equatable, Hashable, Identifiable {
    case recheck
    case openSystemSettings

    var id: String { rawValue }
}

/// 本机权限卡片已本地化的覆盖缺口条目。
struct LocalFDACoverageGapItem: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let description: String
}

/// 本机权限卡片生产渲染快照（唯一事实来源，便于跨平台/无 AX 依赖验证）。
struct LocalFDAPresentation: Sendable, Equatable {
    let mode: LocalFDAPresentationMode
    let headerTitle: String
    let passiveScopeDisclosure: String
    let statusLabel: String
    let statusText: String
    let scopeLabel: String
    let scopeText: String
    let coverageBanner: String
    let coverageGaps: [LocalFDACoverageGapItem]
    let actions: [LocalFDAAction]
    let hasCoverageGap: Bool
    let isAuthorizationGranted: Bool
    let isFullCoverageConfirmed: Bool
}

/// 本机权限与覆盖范围说明容器：严格区分本机 FDA 权限状态与下方内存合成示例数据。
/// 在 `.passiveNoticeOnly` 模式下唯一消费空的 `actions` 集合，不渲染任何权限跳转或重新检测操作入口。
struct LocalFDAGuideSection: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let mode: LocalFDAPresentationMode

    init(
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        mode: LocalFDAPresentationMode = .passiveNoticeOnly
    ) {
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.mode = mode
    }

    /// 是否当前界面使用英文文案。
    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    /// 示例页被动只读范围说明（明确无需启用完全磁盘访问权限）。
    var passiveScopeDisclosure: String {
        if isEnglish {
            return "Full Disk Access is not required. Sample data below is in-memory and independent of local permissions; selected-folder history and saved summaries only read folders you explicitly choose."
        }
        return "无需开启「完全磁盘访问权限」。下方仅展示内存合成示例数据，与本机权限状态独立；手选目录历史和已存目录摘要仅读取你显式选择的本地目录。"
    }

    var headerTitle: String {
        isEnglish
            ? "Local Permission & Coverage Notice (Read-Only)"
            : "本机权限与覆盖范围说明（只读）"
    }

    /// 生产 `body` 唯一消费的渲染模型。
    var presentation: LocalFDAPresentation {
        let isGranted = fdaChecker.status == .granted
        let hasGap = fdaChecker.hasCoverageGap
        let actions: [LocalFDAAction]
        switch mode {
        case .passiveNoticeOnly:
            actions = []
        case .interactiveGuide:
            actions = isGranted ? [.recheck] : [.recheck, .openSystemSettings]
        }
        let gaps: [LocalFDACoverageGapItem] = hasGap
            ? fdaChecker.coverageGaps.map { gap in
                LocalFDACoverageGapItem(
                    id: gap.id,
                    title: localization.text(gap.titleKey),
                    description: localization.text(gap.descriptionKey)
                )
            }
            : []

        return LocalFDAPresentation(
            mode: mode,
            headerTitle: headerTitle,
            passiveScopeDisclosure: passiveScopeDisclosure,
            statusLabel: localization.text("fda.status.label"),
            statusText: localization.text(fdaChecker.statusTitleKey),
            scopeLabel: localization.text("fda.scope.label"),
            scopeText: localization.text(fdaChecker.observableScope.titleKey),
            coverageBanner: localization.text(fdaChecker.coverageBannerKey),
            coverageGaps: gaps,
            actions: actions,
            hasCoverageGap: hasGap,
            isAuthorizationGranted: isGranted,
            isFullCoverageConfirmed: fdaChecker.isFullCoverageConfirmed
        )
    }

    /// 显式副作用边界：仅允许执行当前 `presentation.actions` 中已开放的动作。
    @MainActor
    @discardableResult
    func perform(_ action: LocalFDAAction) -> Bool {
        guard presentation.actions.contains(action) else {
            return false
        }
        switch action {
        case .recheck:
            fdaChecker.refresh()
            return true
        case .openSystemSettings:
            fdaChecker.openSystemSettings()
            return true
        }
    }

    var body: some View {
        let model = presentation
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: model.hasCoverageGap ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.title3)
                    .foregroundStyle(model.hasCoverageGap ? Color.orange : Color.green)

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.headerTitle)
                        .font(.headline)

                    Text(model.passiveScopeDisclosure)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        Text("\(model.statusLabel):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(model.statusText)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(model.isAuthorizationGranted ? Color.green : Color.orange)
                    }

                    HStack(spacing: 6) {
                        Text("\(model.scopeLabel):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(model.scopeText)
                            .font(.caption)
                            .foregroundStyle(model.isFullCoverageConfirmed ? Color.green : Color.secondary)
                    }
                }
            }

            Text(model.coverageBanner)
                .font(.callout)
                .foregroundStyle(.secondary)

            if model.hasCoverageGap {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.coverageGaps) { gap in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 3)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(gap.title)
                                    .font(.subheadline.weight(.medium))
                                Text(gap.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if !model.actions.isEmpty {
                HStack(spacing: 10) {
                    ForEach(model.actions) { action in
                        switch action {
                        case .recheck:
                            Button(localization.text("fda.action.recheck")) {
                                perform(.recheck)
                            }
                            .buttonStyle(.bordered)
                        case .openSystemSettings:
                            Button {
                                perform(.openSystemSettings)
                            } label: {
                                Label(
                                    localization.text("fda.action.open_settings"),
                                    systemImage: "gearshape.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    model.hasCoverageGap ? Color.orange.opacity(0.45) : Color.green.opacity(0.35),
                    lineWidth: 1
                )
        )
    }
}
