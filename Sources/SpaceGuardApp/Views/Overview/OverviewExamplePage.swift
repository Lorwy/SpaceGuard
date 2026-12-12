import SwiftUI

/// 主窗口总览页只读示例容器（保留本机权限与覆盖范围被动说明，不提供 FDA 操作入口，并与确定性内存合成快照严格区隔）。
struct OverviewExamplePage: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let onGuideNavigate: (OverviewGuideDestination) -> Void

    @State private var showingSavedDirectory = false
    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: OverviewDashboardViewModel

    init(
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        onGuideNavigate: @escaping (OverviewGuideDestination) -> Void
    ) {
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.onGuideNavigate = onGuideNavigate
        let initial = InsightExampleDataset.payload(for: .standard)
        _viewModel = State(
            initialValue: OverviewDashboardViewModel(
                capacityBreakdown: initial.capacityBreakdown,
                coverageSummary: initial.coverageSummary,
                historicalBatches: initial.historicalBatches,
                currentBatch: initial.currentBatch,
                topGrowthWindow: .twentyFourHours,
                onRequestNavigate: onGuideNavigate
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(localization.text("growth.history.example")) { showingSavedDirectory = false }
                    .disabled(!showingSavedDirectory)
                Button(isEnglish ? "Saved folder summary" : "已存目录摘要") { showingSavedDirectory = true }
                    .disabled(showingSavedDirectory)
            }
            .padding(12)
            if showingSavedDirectory {
                SelectedDirectoryOverviewView(isEnglish: isEnglish)
            } else {
                exampleContent
            }
        }
    }

    /// 示例总览页固定使用被动只读说明模式，不暴露 FDA 操作入口。
    static let fdaPresentationMode: LocalFDAPresentationMode = .passiveNoticeOnly

    /// 生产渲染实际消费的本机权限被动说明组件。
    var fdaNoticeSection: LocalFDAGuideSection {
        LocalFDAGuideSection(
            fdaChecker: fdaChecker,
            localization: localization,
            mode: Self.fdaPresentationMode
        )
    }

    private var isEnglish: Bool { localization.effectiveLocaleIdentifier.hasPrefix("en") }

    private var exampleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            InsightExampleBanner(
                title: localization.text(AppDestination.overview.titleKey),
                scenario: $scenario
            )

            OverviewDashboardView(viewModel: viewModel, presentation: .example) {
                VStack(alignment: .leading, spacing: 14) {
                    fdaNoticeSection
                    Divider()
                }
            }
        }
        .onChange(of: scenario) { _, nextScenario in
            let payload = InsightExampleDataset.payload(for: nextScenario)
            viewModel.updateOverview(
                capacityBreakdown: payload.capacityBreakdown,
                coverageSummary: payload.coverageSummary,
                historicalBatches: payload.historicalBatches,
                currentBatch: payload.currentBatch
            )
        }
    }
}
