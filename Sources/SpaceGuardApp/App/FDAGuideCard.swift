import SwiftUI
import SpaceGuardCore

/// Full Disk Access 透明引导卡片：分离展示「授权状态」与「可观测扫描范围」，并在未确认全盘授权时展示缺口清单。
struct FDAGuideCard: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: fdaChecker.hasCoverageGap ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.title3)
                    .foregroundStyle(fdaChecker.hasCoverageGap ? Color.orange : Color.green)

                VStack(alignment: .leading, spacing: 4) {
                    Text(localization.text("fda.guide.title"))
                        .font(.headline)

                    HStack(spacing: 6) {
                        Text("\(localization.text("fda.status.label")):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(localization.text(fdaChecker.statusTitleKey))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(fdaChecker.hasCoverageGap ? Color.orange : Color.green)
                    }

                    HStack(spacing: 6) {
                        Text("\(localization.text("fda.scope.label")):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(localization.text(fdaChecker.observableScope.titleKey))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
