import SwiftUI

/// 主窗口增长与近期新增页只读示例容器（在存在权限/覆盖缺口时保留本机 FDA 权限引导，并与合成快照区隔）。
struct GrowthExamplePage: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: GrowthDiffViewModel

    init(
        fdaChecker: FDAChecker,
        localization: LocalizationController
    ) {
        self.fdaChecker = fdaChecker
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

            if MainWindowView.shouldShowFDAGuide(for: .growth, fdaChecker: fdaChecker) {
                LocalFDAGuideSection(
                    fdaChecker: fdaChecker,
                    localization: localization
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
                Divider()
                    .padding(.top, 10)
            }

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
