import SwiftUI

/// 主窗口增长与近期新增页只读示例容器（仅展示确定性内存合成快照，不读取本机历史账本）。
struct GrowthExamplePage: View {
    let localization: LocalizationController

    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: GrowthDiffViewModel

    init(localization: LocalizationController) {
        self.localization = localization
        let initial = InsightExampleDataset.payload(for: .standard)
        _viewModel = State(
            initialValue: GrowthDiffViewModel(
                historicalBatches: initial.historicalBatches,
                currentBatch: initial.currentBatch,
                recentItems: initial.recentItems,
                selectedWindow: .twentyFourHours,
                referenceDate: initial.referenceDate
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            InsightExampleBanner(
                title: localization.text(AppDestination.growth.titleKey),
                scenario: $scenario
            )

            GrowthDiffView(viewModel: viewModel, presentation: .example)
        }
        .onChange(of: scenario) { _, nextScenario in
            let payload = InsightExampleDataset.payload(for: nextScenario)
            viewModel.updateData(
                historicalBatches: payload.historicalBatches,
                currentBatch: payload.currentBatch,
                recentItems: payload.recentItems,
                referenceDate: payload.referenceDate
            )
        }
    }
}
