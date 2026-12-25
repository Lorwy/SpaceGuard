import SwiftUI
import SpaceGuardCore

/// Full Disk Access 透明引导卡片：支持实时状态检测、一键呼出置顶可拖拽浮窗及直达系统设置。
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: isAuthorizationGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.title3)
                    .foregroundStyle(isAuthorizationGranted ? Color.green : Color.orange)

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
                }

                Spacer()

                Button(localization.text("fda.action.recheck")) {
                    fdaChecker.refresh()
                }
                .buttonStyle(.bordered)
            }

            if isAuthorizationGranted {
                Text(isEnglish
                     ? "Full Disk Access is active. SpaceGuard can scan protected system/user directories for burst radar and deep cache cleanup."
                     : "已获得系统完全磁盘访问权限。暴增雷达与软件彻底卸载均可完整扫描受保护目录与缓存。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(isEnglish
                     ? "Without Full Disk Access, macOS hides protected app caches and system folders. Open the floating guide to drag SpaceGuard directly into System Settings."
                     : "未开启完全磁盘访问权限时，macOS 会拦截部分应用缓存与目录扫描。点击下方弹出置顶引导窗，直接把 SpaceGuard 图标拖进系统设置即可。")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if let onPresentFloatingGuide {
                        Button(action: onPresentFloatingGuide) {
                            Label(
                                isEnglish ? "Open Floating Guide (Drag Icon)…" : "弹出悬浮引导（支持拖图标）…",
                                systemImage: "hand.draw.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button {
                        fdaChecker.openSystemSettings()
                    } label: {
                        Label(
                            localization.text("fda.action.open_settings"),
                            systemImage: "gearshape.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isAuthorizationGranted ? Color.green.opacity(0.4) : Color.orange.opacity(0.45),
                    lineWidth: 1
                )
        )
    }
}
