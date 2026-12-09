import SwiftUI

/// 主窗口总览页只读示例容器（仅展示确定性内存合成快照，不扫描磁盘，不提供直接删除）。
struct OverviewExamplePage: View {
    let localization: LocalizationController
    let onGuideNavigate: (OverviewGuideDestination) -> Void

    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: OverviewDashboardViewModel

    init(
        localization: LocalizationController,
        onGuideNavigate: @escaping (OverviewGuideDestination) -> Void
    ) {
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
            InsightExampleBanner(
                title: localization.text(AppDestination.overview.titleKey),
                scenario: $scenario
            )

            OverviewDashboardView(viewModel: viewModel, presentation: .example)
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
