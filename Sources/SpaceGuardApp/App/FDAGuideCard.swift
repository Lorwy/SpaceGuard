import SwiftUI
import SpaceGuardCore

/// Full Disk Access 透明引导卡片：严格分离展示「授权状态」与「实际扫描覆盖证据」。
struct FDAGuideCard: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    private var isAuthorizationGranted: Bool {
        fdaChecker.status == .granted
    }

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
                            .foregroundStyle(isAuthorizationGranted ? Color.green : Color.orange)
                    }

                    HStack(spacing: 6) {
                        Text("\(localization.text("fda.scope.label")):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(localization.text(fdaChecker.observableScope.titleKey))
                            .font(.caption)
                            .foregroundStyle(fdaChecker.isFullCoverageConfirmed ? Color.green : Color.secondary)
                    }
                }

                Spacer()

                Button(localization.text("fda.action.recheck")) {
                    fdaChecker.refresh()
                }
                .buttonStyle(.bordered)
            }

            Text(localization.text(fdaChecker.coverageBannerKey))
                .font(.callout)
                .foregroundStyle(.secondary)

            if fdaChecker.hasCoverageGap {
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
            }

            if !isAuthorizationGranted {
                Button {
                    fdaChecker.openSystemSettings()
                } label: {
                    Label(
                        localization.text("fda.action.open_settings"),
                        systemImage: "gearshape.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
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
