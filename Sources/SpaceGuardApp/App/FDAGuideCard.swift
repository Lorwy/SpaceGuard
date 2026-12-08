import SwiftUI
import SpaceGuardCore

/// Full Disk Access 透明引导卡片：在未授权时明确展示覆盖缺口与系统设置直达按钮。
struct FDAGuideCard: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: fdaChecker.hasCoverageGap ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.title3)
                    .foregroundStyle(fdaChecker.hasCoverageGap ? Color.orange : Color.green)

                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text("fda.guide.title"))
                        .font(.headline)
                    Text(localization.text(fdaChecker.statusTitleKey))
                        .font(.subheadline)
                        .foregroundStyle(fdaChecker.hasCoverageGap ? Color.orange : Color.green)
                }

                Spacer()

                Button(localization.text("fda.action.recheck")) {
                    fdaChecker.refresh()
                }
                .buttonStyle(.bordered)
            }

            if fdaChecker.hasCoverageGap {
                Text(localization.text("fda.coverage.limited_banner"))
                    .font(.callout)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(fdaChecker.coverageGaps) { gap in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 3)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(localization.text(gap.titleKey))
                                    .font(.subheadline.weight(.medium))
                                Text(localization.text(gap.descriptionKey))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

                Button {
                    fdaChecker.openSystemSettings()
                } label: {
                    Label(
                        localization.text("fda.action.open_settings"),
                        systemImage: "gearshape.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text(localization.text("fda.coverage.full"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    fdaChecker.hasCoverageGap ? Color.orange.opacity(0.45) : Color.green.opacity(0.35),
                    lineWidth: 1
                )
        )
    }
}
