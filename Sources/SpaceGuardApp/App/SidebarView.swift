import AppKit
import SpaceGuardCore
import SwiftUI

/// SpaceGuard 1.0 左侧边栏：品牌区 + 核心导航入口 + 底部空间与权限状态卡。
struct SidebarView: View {
    @MainActor
    private static let brandMarkImage: NSImage? = {
        guard let url = Bundle.module.url(forResource: "AppIconMark", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    @Bindable var shellState: AppShellState

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        VStack(spacing: 0) {
            brandHeader

            List(AppDestination.v1SidebarDestinations, selection: Binding(
                get: { shellState.selectedDestination },
                set: { destination in
                    if let destination {
                        shellState.navigate(to: destination)
                    }
                }
            )) { destination in
                HStack(spacing: 9) {
                    Image(systemName: destination.v1SymbolName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            shellState.selectedDestination == destination
                                ? SpaceGuardTheme.brandTeal
                                : .secondary
                        )
                        .frame(width: 20)
                    Text(localization.text(destination.sidebarTitleKey))
                        .font(.system(size: 13.5, weight: shellState.selectedDestination == destination ? .semibold : .regular))
                }
                .padding(.vertical, 3)
                .tag(destination)
            }
            .listStyle(.sidebar)

            VStack(alignment: .leading, spacing: 10) {
                diskStatusFooter
                fdaStatusFooter
            }
            .padding(12)
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            if let brandImage = Self.brandMarkImage {
                Image(nsImage: brandImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 34, height: 34)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(SpaceGuardTheme.brandGradient)
                        .frame(width: 30, height: 30)
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("SpaceGuard")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                    Text("1.0")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(SpaceGuardTheme.brandTeal.opacity(0.14), in: Capsule())
                        .foregroundStyle(SpaceGuardTheme.brandTeal)
                }
                Text(localization.text("sidebar.brand.subtitle"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var diskStatusFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "internaldrive.fill")
                    .font(.caption)
                    .foregroundStyle(
                        shellState.sentinelState.isLowSpaceWarning
                            ? SpaceGuardTheme.warmAmber
                            : SpaceGuardTheme.brandTeal
                    )
                Text(localization.text("sidebar.footer.space_label"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(shellState.sentinelState.menuBarLabelText(using: localization))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(
                        shellState.sentinelState.isLowSpaceWarning
                            ? SpaceGuardTheme.alertCoral
                            : .primary
                    )
            }

            if let summary = shellState.sentinelState.capacitySummary {
                FreshCapacityBar(
                    ratio: summary.usedRatio,
                    isWarning: summary.isLowSpaceWarning,
                    height: 6
                )
            } else {
                Text(localization.text("sidebar.footer.space_empty"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(
            SpaceGuardTheme.cardFill,
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(SpaceGuardTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private var fdaStatusFooter: some View {
        let granted = shellState.fdaChecker.status == .granted
        return Button {
            shellState.fdaChecker.refresh()
            if !granted {
                shellState.presentFDAGuide(openSettingsImmediately: true)
            } else {
                shellState.fdaChecker.openSystemSettings()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: granted ? "checkmark.seal.fill" : "lock.shield.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(granted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)

                VStack(alignment: .leading, spacing: 1) {
                    Text(localization.text("sidebar.footer.fda_label"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(localization.text(shellState.fdaChecker.statusTitleKey))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(granted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)
                }

                Spacer()

                if !granted {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (granted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber).opacity(0.08),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        (granted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber).opacity(0.22),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
