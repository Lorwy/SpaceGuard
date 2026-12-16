import SwiftUI

/// 总览页顶部真实磁盘卷守护只读横幅（复用菜单栏投影视图，无任何删除入口）。
struct OverviewVolumeGrowthBannerView: View {
    let summary: MenuBarVolumeGrowthSummary
    let english: Bool
    let onOpenUninstall: (() -> Void)?
    let onOpenMonitor: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void

    static func titleText(english: Bool) -> String {
        english ? "Live Disk Volume Monitor" : "实时磁盘卷守护"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(Self.titleText(english: english))
                    .font(.headline)
                    .accessibilityIdentifier("overview.volumeGrowth.title")
                Spacer()
                if let onOpenUninstall {
                    Button(english ? "Uninstall App" : "卸载 App", action: onOpenUninstall)
                        .controlSize(.small)
                        .accessibilityIdentifier("overview.uninstall")
                }
            }
            MenuBarVolumeGrowthSectionView(
                summary: summary,
                english: english,
                onOpenMonitor: onOpenMonitor,
                onPause: onPause,
                onResume: onResume,
                onStop: onStop,
                showHeader: false
            )
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }
}
