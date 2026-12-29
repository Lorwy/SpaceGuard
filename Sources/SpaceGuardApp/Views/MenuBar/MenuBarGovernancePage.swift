import AppKit
import SwiftUI

/// 顶部状态栏治理页面（方案 A 零权限双区收纳 + 方案 B 辅助功能一键自动归位）。
struct MenuBarGovernancePage: View {
    enum FilterMode: String, CaseIterable, Identifiable {
        case all
        case visible
        case hidden
        case alwaysHidden
        case system

        var id: String { rawValue }

        var titleKey: String {
            switch self {
            case .all: return "menubar_gov.filter.all"
            case .visible: return "menubar_gov.section.visible"
            case .hidden: return "menubar_gov.section.hidden"
            case .alwaysHidden: return "menubar_gov.section.always_hidden"
            case .system: return "menubar_gov.filter.system"
            }
        }
    }

    @Bindable var controller: MenuBarGovernanceController
    let localization: LocalizationController

    @State private var filterMode: FilterMode = .all
    @State private var searchText: String = ""
    @State private var isConfirmingReset: Bool = false

    private var filteredItems: [MenuBarItemSlot] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return controller.items.filter { item in
            switch filterMode {
            case .all:
                break
            case .visible:
                guard item.isGovernable && item.actualSection == .visible else { return false }
            case .hidden:
                guard item.isGovernable && item.actualSection == .hidden else { return false }
            case .alwaysHidden:
                guard item.isGovernable && item.actualSection == .alwaysHidden else { return false }
            case .system:
                guard !item.isGovernable else { return false }
            }

            if !query.isEmpty {
                let matchesName = item.displayName.lowercased().contains(query)
                let matchesOwner = item.ownerName.lowercased().contains(query)
                let matchesBundle = (item.bundleIdentifier ?? "").lowercased().contains(query)
                return matchesName || matchesOwner || matchesBundle
            }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            summaryCards

            if let feedback = controller.feedback {
                feedbackBanner(feedback)
            }

            if !controller.isSeparatorOrderValid && controller.settings.isEnabled {
                separatorOrderWarningBanner
            }

            HStack(alignment: .top, spacing: 14) {
                iconInventoryPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                governanceSidebarPanel
                    .frame(width: 300)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(20)
        .onAppear {
            controller.refreshItems()
        }
        .confirmationDialog(
            localization.text("menubar_gov.reset.confirm_title"),
            isPresented: $isConfirmingReset,
            titleVisibility: .visible
        ) {
            Button(localization.text("menubar_gov.reset.confirm_action"), role: .destructive) {
                controller.resetAllRulesAndReveal()
            }
            Button(localization.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(localization.text("menubar_gov.reset.confirm_message"))
        }
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "menubar.rectangle",
                color: SpaceGuardTheme.brandTeal,
                size: 38,
                iconSize: 18
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(localization.text("menubar_gov.title"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    FreshPillBadge(
                        title: localization.text(
                            controller.settings.isEnabled
                                ? "menubar_gov.status.active"
                                : "menubar_gov.status.paused"
                        ),
                        color: controller.settings.isEnabled
                            ? SpaceGuardTheme.healthyGreen
                            : .secondary
                    )
                }
                Text(localization.text("menubar_gov.subtitle"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Toggle(
                localization.text("menubar_gov.toggle.master"),
                isOn: Binding(
                    get: { controller.settings.isEnabled },
                    set: { controller.setEnabled($0) }
                )
            )
            .toggleStyle(.freshSwitch)
            .font(.callout.weight(.medium))

            if controller.settings.isEnabled {
                Button {
                    controller.toggleRevealAll()
                } label: {
                    Label(
                        localization.text(
                            controller.visualState == .allRevealed
                                ? "menubar_gov.action.collapse_all"
                                : "menubar_gov.action.reveal_all"
                        ),
                        systemImage: controller.visualState == .allRevealed
                            ? "chevron.right.2"
                            : "eye"
                    )
                }
                .buttonStyle(.fresh(
                    controller.visualState == .allRevealed
                        ? .tinted(SpaceGuardTheme.brandTeal)
                        : .secondary,
                    size: .compact
                ))
            }

            Button {
                controller.refreshItems(clearReleaseSafetyLock: true)
            } label: {
                Label(localization.text("menubar_gov.action.refresh"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.fresh(.secondary, size: .compact))
            .disabled(controller.isReconciling)
        }
    }

    // MARK: - 三分区概览卡

    private var summaryCards: some View {
        HStack(spacing: 12) {
            sectionSummaryCard(
                section: .visible,
                count: controller.visibleCount,
                accent: SpaceGuardTheme.brandTeal,
                targetFilter: .visible
            )
            sectionSummaryCard(
                section: .hidden,
                count: controller.hiddenCount,
                accent: SpaceGuardTheme.brandSky,
                targetFilter: .hidden
            )
            sectionSummaryCard(
                section: .alwaysHidden,
                count: controller.alwaysHiddenCount,
                accent: SpaceGuardTheme.softIndigo,
                targetFilter: .alwaysHidden
            )
        }
    }

    private func sectionSummaryCard(
        section: MenuBarSection,
        count: Int,
        accent: Color,
        targetFilter: FilterMode
    ) -> some View {
        let isSelected = filterMode == targetFilter
        return Button {
            filterMode = isSelected ? .all : targetFilter
        } label: {
            FreshCard(
                padding: 13,
                cornerRadius: 13,
                tint: isSelected ? accent : nil
            ) {
                HStack(alignment: .center, spacing: 11) {
                    FreshIconBadge(
                        systemName: section.symbolName,
                        color: accent,
                        size: 34,
                        iconSize: 15
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(localization.text(section.titleKey))
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                            if section == .alwaysHidden && !controller.settings.isAlwaysHiddenSectionEnabled {
                                FreshPillBadge(
                                    title: localization.text("menubar_gov.badge.disabled"),
                                    color: .secondary
                                )
                            }
                        }
                        Text(localization.text(section.descriptionKey))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    Text("\(count)")
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 提示横幅

    private func feedbackBanner(_ feedback: MenuBarGovernanceFeedback) -> some View {
        let color: Color
        let symbol: String
        switch feedback.tone {
        case .info:
            color = SpaceGuardTheme.brandSky
            symbol = "info.circle.fill"
        case .success:
            color = SpaceGuardTheme.healthyGreen
            symbol = "checkmark.circle.fill"
        case .warning:
            color = SpaceGuardTheme.warmAmber
            symbol = "exclamationmark.triangle.fill"
        }

        return HStack(spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(verbatim: feedback.message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            Button {
                controller.feedback = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.fresh(.subtle(), size: .mini))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(color.opacity(0.24), lineWidth: 1)
        )
    }

    private var separatorOrderWarningBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(SpaceGuardTheme.warmAmber)
            Text(localization.text("menubar_gov.warning.separator_order"))
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Button(localization.text("menubar_gov.action.reveal_all")) {
                controller.toggleRevealAll()
            }
            .buttonStyle(.fresh(.tinted(SpaceGuardTheme.warmAmber), size: .mini))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SpaceGuardTheme.warmAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SpaceGuardTheme.warmAmber.opacity(0.26), lineWidth: 1)
        )
    }

    // MARK: - 左侧图标治理清单

    private var iconInventoryPanel: some View {
        FreshCard(padding: 14, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 11) {
                // 搜索 + 筛选 + 一键归位
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            localization.text("menubar_gov.search.placeholder"),
                            text: $searchText
                        )
                        .textFieldStyle(.plain)
                        .font(.callout)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(SpaceGuardTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: 230)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(FilterMode.allCases) { mode in
                                Button(localization.text(mode.titleKey)) {
                                    filterMode = mode
                                }
                                .buttonStyle(.fresh(
                                    filterMode == mode ? .tinted(SpaceGuardTheme.brandTeal) : .secondary,
                                    size: .mini
                                ))
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if controller.isReconciling {
                        Button {
                            controller.cancelActiveOperation(
                                reasonFeedback: MenuBarGovernanceFeedback(
                                    tone: .info,
                                    message: localization.text("menubar_gov.feedback.move_cancelled")
                                )
                            )
                        } label: {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text(localization.text("menubar_gov.action.cancel_move"))
                            }
                        }
                        .buttonStyle(.fresh(.softDestructive, size: .compact))
                    } else if controller.pendingReconcileCount > 0 && controller.accessibilityChecker.isGranted {
                        Button {
                            Task {
                                await controller.applyAllPendingRules()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "wand.and.stars")
                                Text(localization.text("menubar_gov.action.apply_pending", "\(controller.pendingReconcileCount)"))
                            }
                        }
                        .buttonStyle(.fresh(.primary, size: .compact))
                    }
                }

                Divider().opacity(0.45)

                if filteredItems.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "menubar.rectangle")
                            .font(.system(size: 28))
                            .foregroundStyle(.tertiary)
                        Text(localization.text("menubar_gov.list.empty"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 40)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 7) {
                            ForEach(filteredItems) { item in
                                itemRow(item)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    private func itemRow(_ item: MenuBarItemSlot) -> some View {
        HStack(spacing: 11) {
            AppBundleIconView(bundlePath: item.bundlePath, isSystemFixed: item.isSystemFixed, isSpaceGuard: item.isSpaceGuardItem)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.displayName)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    if item.isMultiIconApp {
                        FreshPillBadge(
                            title: localization.text("menubar_gov.badge.multi_icon_group", "\(item.siblingCount)"),
                            color: SpaceGuardTheme.softIndigo
                        )
                        .help(localization.text("menubar_gov.badge.multi_icon_group_help"))
                    }

                    if item.visibility == .obscuredByNotchOrOverflow {
                        FreshPillBadge(
                            title: localization.text("menubar_gov.visibility.obscured"),
                            color: SpaceGuardTheme.warmAmber,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                    }

                    if item.needsReconcile {
                        FreshPillBadge(
                            title: localization.text("menubar_gov.badge.pending_sync"),
                            color: SpaceGuardTheme.warmAmber,
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        .help(localization.text("menubar_gov.badge.pending_sync_help"))
                    }
                }

                HStack(spacing: 6) {
                    Text(verbatim: item.bundleIdentifier ?? item.ownerName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if item.isGovernable {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        if let actualSection = item.actualSection {
                            Text(localization.text("menubar_gov.row.current_prefix", localization.text(actualSection.titleKey)))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(localization.text("menubar_gov.row.section_unavailable"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(localization.text(item.visibility.titleKey))
                            .font(.caption2)
                            .foregroundStyle(
                                item.visibility == .obscuredByNotchOrOverflow
                                    ? SpaceGuardTheme.warmAmber
                                    : .secondary
                            )
                    }
                }
            }

            Spacer(minLength: 8)

            if item.isSpaceGuardItem {
                FreshPillBadge(
                    title: localization.text("menubar_gov.badge.spaceguard_self"),
                    color: SpaceGuardTheme.brandTeal,
                    systemImage: "shield.lefthalf.filled"
                )
            } else if item.isSystemFixed {
                FreshPillBadge(
                    title: localization.text("menubar_gov.badge.system_fixed"),
                    color: .secondary,
                    systemImage: "lock.fill"
                )
            } else {
                HStack(spacing: 4) {
                    ForEach(MenuBarSection.allCases) { section in
                        let isSelected = item.effectiveTargetSection == section
                        let tintColor = color(for: section)
                        Button {
                            Task {
                                await controller.setTargetSection(section, for: item)
                            }
                        } label: {
                            Text(localization.text(section.titleKey))
                                .lineLimit(1)
                        }
                        .buttonStyle(.fresh(
                            isSelected ? .tinted(tintColor) : .subtle(),
                            size: .mini
                        ))
                        .disabled(controller.isReconciling)
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            SpaceGuardTheme.subtleSurface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    item.needsReconcile ? SpaceGuardTheme.warmAmber.opacity(0.32) : SpaceGuardTheme.hairlineBorder,
                    lineWidth: 1
                )
        )
    }

    // MARK: - 右侧治理策略与权限说明卡

    private var governanceSidebarPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                accessibilityCard
                behaviorCard
                quickGuideCard
            }
        }
    }

    private var accessibilityCard: some View {
        let granted = controller.accessibilityChecker.isGranted
        let accent = granted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
        return FreshCard(padding: 13, cornerRadius: 13, tint: granted ? nil : SpaceGuardTheme.warmAmber) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: granted ? "checkmark.seal.fill" : "hand.raised.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                    Text(localization.text("menubar_gov.accessibility.title"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    FreshPillBadge(
                        title: localization.text(
                            granted
                                ? "menubar_gov.accessibility.granted"
                                : "menubar_gov.accessibility.optional"
                        ),
                        color: accent
                    )
                }

                Text(localization.text(
                    granted
                        ? "menubar_gov.accessibility.granted_desc"
                        : "menubar_gov.accessibility.optional_desc"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if !granted {
                    HStack(spacing: 8) {
                        Button(localization.text("menubar_gov.accessibility.action_request")) {
                            controller.accessibilityChecker.requestAccessPrompt()
                            controller.refreshItems()
                        }
                        .buttonStyle(.fresh(.primary, size: .compact))

                        Button(localization.text("menubar_gov.accessibility.action_settings")) {
                            controller.accessibilityChecker.openSystemSettings()
                        }
                        .buttonStyle(.fresh(.secondary, size: .compact))
                    }
                }
            }
        }
    }

    private var behaviorCard: some View {
        FreshCard(padding: 13, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: 11) {
                Text(localization.text("menubar_gov.behavior.title"))
                    .font(.callout.weight(.semibold))

                switchRow(
                    title: localization.text("menubar_gov.behavior.always_hidden_toggle"),
                    isOn: Binding(
                        get: { controller.settings.isAlwaysHiddenSectionEnabled },
                        set: { controller.setAlwaysHiddenSectionEnabled($0) }
                    )
                )

                switchRow(
                    title: localization.text("menubar_gov.behavior.auto_hide_toggle"),
                    isOn: Binding(
                        get: { controller.settings.autoHideEnabled },
                        set: { controller.setAutoHideEnabled($0) }
                    )
                )

                if controller.settings.autoHideEnabled {
                    HStack {
                        Text(localization.text("menubar_gov.behavior.auto_hide_delay"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Stepper(
                            value: Binding(
                                get: { controller.settings.autoHideDelaySeconds },
                                set: { controller.setAutoHideDelaySeconds($0) }
                            ),
                            in: MenuBarGovernanceSettings.allowedAutoHideDelayRange
                        ) {
                            Text(localization.text("menubar_gov.behavior.seconds_value", "\(controller.settings.autoHideDelaySeconds)"))
                                .font(.caption.monospacedDigit().weight(.semibold))
                        }
                        .controlSize(.small)
                    }
                }

                switchRow(
                    title: localization.text("menubar_gov.behavior.auto_reconcile_toggle"),
                    isOn: Binding(
                        get: { controller.settings.autoReconcileEnabled },
                        set: { controller.setAutoReconcileEnabled($0) }
                    ),
                    disabled: !controller.accessibilityChecker.isGranted
                )

                Divider().opacity(0.45)

                Button {
                    isConfirmingReset = true
                } label: {
                    Label(localization.text("menubar_gov.action.reset_rules"), systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.fresh(.secondary, size: .compact, fullWidth: true))
                .disabled(controller.isReconciling)
            }
        }
    }

    private func switchRow(
        title: String,
        isOn: Binding<Bool>,
        disabled: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: title)
                .font(.callout)
                .foregroundStyle(disabled ? .secondary : .primary)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.freshSwitch)
                .disabled(disabled)
        }
    }

    private var quickGuideCard: some View {
        FreshCard(padding: 13, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: 8) {
                Text(localization.text("menubar_gov.guide.title"))
                    .font(.callout.weight(.semibold))

                guideRow(symbol: "chevron.left", text: localization.text("menubar_gov.guide.click_arrow"))
                guideRow(symbol: "option", text: localization.text("menubar_gov.guide.option_click"))
                guideRow(symbol: "macbook", text: localization.text("menubar_gov.guide.notch_limit"))
                guideRow(symbol: "arrow.clockwise", text: localization.text("menubar_gov.guide.manual_then_refresh"))
                guideRow(symbol: "checkmark.shield", text: localization.text("menubar_gov.guide.safe_restore"))
            }
        }
    }

    private func guideRow(symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(SpaceGuardTheme.brandTeal)
                .frame(width: 16, alignment: .center)
                .padding(.top, 2)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func color(for section: MenuBarSection) -> Color {
        switch section {
        case .visible: return SpaceGuardTheme.brandTeal
        case .hidden: return SpaceGuardTheme.brandSky
        case .alwaysHidden: return SpaceGuardTheme.softIndigo
        }
    }
}

/// 轻量应用图标视图（带路径缓存，避免列表滚动重复查询 `NSWorkspace`）。
private struct AppBundleIconView: View {
    @MainActor
    private static var iconCache: [String: NSImage] = [:]

    let bundlePath: String?
    let isSystemFixed: Bool
    let isSpaceGuard: Bool

    private var resolvedImage: NSImage? {
        guard let bundlePath, !bundlePath.isEmpty else { return nil }
        if let cached = Self.iconCache[bundlePath] {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: bundlePath)
        icon.size = NSSize(width: 28, height: 28)
        Self.iconCache[bundlePath] = icon
        return icon
    }

    var body: some View {
        if isSpaceGuard {
            FreshAppIconMark(size: 26)
        } else if let image = resolvedImage {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 26, height: 26)
        } else {
            FreshIconBadge(
                systemName: isSystemFixed ? "gearshape.fill" : "app.fill",
                color: isSystemFixed ? .secondary : SpaceGuardTheme.brandSky,
                size: 26,
                iconSize: 13
            )
        }
    }
}
