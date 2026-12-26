import SwiftUI
import SpaceGuardCore

/// Full Disk Access 透明引导卡片：未授权时提供清晰置顶引导入口，已授权后收敛为清爽的翠绿单行徽章卡。
struct FDAGuideCard: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    var onPresentFloatingGuide: (() -> Void)? = nil

    private var isAuthorizationGranted: Bool {
        fdaChecker.status == .granted
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        FreshCard(
            padding: 15,
            cornerRadius: 14,
            tint: isAuthorizationGranted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 11) {
                    FreshIconBadge(
                        systemName: isAuthorizationGranted ? "checkmark.shield.fill" : "lock.shield.fill",
                        color: isAuthorizationGranted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber,
                        size: 36,
                        iconSize: 17
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(localization.text("fda.guide.title"))
                                .font(.headline)
                            FreshPillBadge(
                                title: localization.text(fdaChecker.statusTitleKey),
                                color: isAuthorizationGranted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
                            )
                        }
                        Text(isAuthorizationGranted
                             ? (isEnglish
                                ? "Full access active for burst radar and deep app cache cleanup."
                                : "已完整解锁磁盘暴增扫描与应用深层缓存清理。")
                             : (isEnglish
                                ? "Open the floating guide and drag SpaceGuard into System Settings."
                                : "未授权时部分应用缓存与目录不可见，可呼出悬浮窗直接拖入图标授权。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        fdaChecker.refresh()
                    } label: {
                        Label(localization.text("fda.action.recheck"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !isAuthorizationGranted {
                    HStack(spacing: 10) {
                        if let onPresentFloatingGuide {
                            Button(action: onPresentFloatingGuide) {
                                Label(
                                    isEnglish ? "Open Floating Guide (Drag Icon)…" : "弹出悬浮引导（支持拖图标）…",
                                    systemImage: "hand.draw.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(SpaceGuardTheme.brandTeal)
                            .controlSize(.regular)
                        }

                        Button {
                            fdaChecker.openSystemSettings()
                        } label: {
                            Label(
                                localization.text("fda.action.open_settings"),
                                systemImage: "gearshape"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            }
        }
    }
}
