import AppKit
import SpaceGuardCore
import SpaceGuardUninstaller
import SwiftUI

/// 开发环境页内并列子视图：原有开发工具/CLI 与全新 Git Worktree 治理。
enum DevEnvironmentSection: String, CaseIterable, Identifiable, Sendable, Hashable {
    case tools
    case worktrees

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .tools: return "dev.section.tools"
        case .worktrees: return "dev.section.worktrees"
        }
    }
}

/// SpaceGuard「开发环境 → Git Worktree」治理与清理子页。
struct GitWorktreeManagerView: View {
    @Bindable var controller: WorktreeMonitorController
    let localization: LocalizationController
    let onOpenSettings: () -> Void

    @State private var collapsedRepoIDs: Set<String> = []
    @State private var isShowingRootsSheet = false
    @State private var pendingCleanupPlan: WorktreeMonitorController.PendingCleanupPlan?
    @State private var deleteMergedLocalBranches = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            summaryCards
            controlsBar

            if let banner = controller.lastActionBanner {
                actionBannerView(banner)
            }

            if let result = controller.scanResult, !result.gitExecutableAvailable {
                gitUnavailableBanner
            }

            if let result = controller.scanResult,
               result.wasDiscoveryTruncated || result.skippedDirectoryCount > 0 || result.hasIncompleteFootprints {
                coverageNoticeBanner(result)
            }

            listBody

            if !controller.selectedItems.isEmpty {
                bottomActionBar
            }
        }
        .onAppear {
            controller.loadIfNeeded()
        }
        .sheet(isPresented: $isShowingRootsSheet) {
            WorktreeAuthorizedRootsSheet(
                preferences: controller.preferences,
                localization: localization,
                onApplyRescan: {
                    controller.scan(forceRefreshRemote: false)
                }
            )
            .environment(\.locale, localization.locale)
        }
        .sheet(item: $pendingCleanupPlan) { frozenPlan in
            cleanupConfirmationSheet(plan: frozenPlan)
                .environment(\.locale, localization.locale)
        }
    }

    // MARK: - 顶部栏与概览指标卡

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(localization.text("worktree.title"))
                        .font(.system(.title3, design: .rounded, weight: .bold))
                    if let summary = controller.guardianSummary, summary.totalWorktreeCount > 0 {
                        FreshPillBadge(
                            title: "\(summary.totalWorktreeCount)",
                            color: SpaceGuardTheme.brandTeal
                        )
                    }
                    if controller.isCalculatingSizes {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(localization.text("worktree.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                isShowingRootsSheet = true
            } label: {
                Label(localization.text("worktree.action.manage_roots"), systemImage: "folder.badge.gearshape")
            }
            .buttonStyle(.fresh(.secondary, size: .compact))

            Button {
                onOpenSettings()
            } label: {
                Label(localization.text("worktree.action.token_settings"), systemImage: "key.fill")
            }
            .buttonStyle(.fresh(.secondary, size: .compact))

            Button {
                controller.scan(forceRefreshRemote: true)
            } label: {
                Label(localization.text("worktree.action.rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.fresh(.primary, size: .compact))
            .disabled(controller.phase == .scanning || controller.phase == .cleaning)
        }
    }

    private var summaryCards: some View {
        let visible = controller.visibleAllItems
        let recommended = visible.filter(\.isDefaultSelected)
        let recommendedBytes = recommended.reduce(Int64(0)) { $0 + ($1.allocatedBytes ?? 0) }
        let independentBytes = visible.reduce(Int64(0)) { $0 + ($1.allocatedBytes ?? 0) }
        let hasIncomplete = visible.contains { !$0.isFootprintComplete }
        let idleReviewCount = visible.filter { $0.recommendation == .idleReviewRequired }.count

        return HStack(spacing: 10) {
            FreshMetricTile(
                title: localization.text("worktree.metric.discovered"),
                value: "\(visible.count)",
                subtitle: localization.text("worktree.metric.repo_count", "\(controller.filteredGroups.count)"),
                accent: SpaceGuardTheme.brandSky,
                systemImage: "arrow.triangle.branch"
            )
            FreshMetricTile(
                title: localization.text("worktree.metric.independent_size"),
                value: (hasIncomplete ? "≥ " : "") + ByteFormatters.formatBytes(independentBytes),
                subtitle: localization.text("worktree.metric.excludes_shared_git"),
                accent: SpaceGuardTheme.brandTeal,
                systemImage: "internaldrive"
            )
            FreshMetricTile(
                title: localization.text("worktree.metric.recommended"),
                value: "\(recommended.count)",
                subtitle: ByteFormatters.formatBytes(recommendedBytes),
                accent: SpaceGuardTheme.healthyGreen,
                systemImage: "checkmark.seal.fill"
            )
            FreshMetricTile(
                title: localization.text("worktree.metric.idle_review"),
                value: "\(idleReviewCount)",
                subtitle: localization.text("worktree.metric.idle_days_threshold", "\(controller.preferences.idleThresholdDays)"),
                accent: SpaceGuardTheme.warmAmber,
                systemImage: "clock.badge.exclamationmark"
            )
        }
    }

    private var controlsBar: some View {
        FreshCard(padding: 10, cornerRadius: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(localization.text("worktree.search.placeholder"), text: $controller.searchText)
                        .textFieldStyle(.plain)
                    if !controller.searchText.isEmpty {
                        Button { controller.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minWidth: 170, maxWidth: 260)

                Picker("", selection: $controller.filter) {
                    Text(localization.text("worktree.filter.all")).tag(WorktreeMonitorController.FilterCategory.all)
                    Text(localization.text("worktree.filter.recommended")).tag(WorktreeMonitorController.FilterCategory.recommended)
                    Text(localization.text("worktree.filter.idle")).tag(WorktreeMonitorController.FilterCategory.idleReview)
                    Text(localization.text("worktree.filter.dirty")).tag(WorktreeMonitorController.FilterCategory.dirtyOrUnmerged)
                    Text(localization.text("worktree.filter.protected")).tag(WorktreeMonitorController.FilterCategory.protectedActive)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Spacer(minLength: 4)

                Button(localization.text("worktree.action.select_recommended")) {
                    controller.selectRecommendedOnly()
                }
                .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandTeal), size: .mini))

                if controller.preferences.ignoredCount > 0 {
                    Button(localization.text("worktree.action.restore_ignored", "\(controller.preferences.ignoredCount)")) {
                        controller.preferences.clearIgnoredItems()
                    }
                    .buttonStyle(.fresh(.subtle(), size: .mini))
                }
            }
        }
    }

    private func actionBannerView(_ banner: WorktreeMonitorController.ActionBanner) -> some View {
        FreshCard(
            padding: 11,
            cornerRadius: 12,
            tint: banner.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
        ) {
            HStack(spacing: 8) {
                Image(systemName: banner.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(banner.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)
                Text(verbatim: localization.resolve(banner.message))
                    .font(.callout)
                Spacer()
                Button {
                    controller.lastActionBanner = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var gitUnavailableBanner: some View {
        FreshCard(padding: 10, cornerRadius: 11, tint: SpaceGuardTheme.warmAmber) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                Text(localization.text("worktree.notice.git_unavailable"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private func coverageNoticeBanner(_ result: GitWorktreeScanResult) -> some View {
        FreshCard(padding: 9, cornerRadius: 11, tint: SpaceGuardTheme.brandSky) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(SpaceGuardTheme.brandSky)
                Text(
                    localization.text(
                        "worktree.notice.coverage_boundary",
                        "\(result.skippedDirectoryCount)"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    // MARK: - 按项目分组的 Worktree 列表

    @ViewBuilder
    private var listBody: some View {
        if controller.phase == .scanning && controller.scanResult == nil {
            FreshCard(padding: 36, cornerRadius: 14) {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(localization.text("worktree.state.scanning"))
                        .font(.headline)
                    Text(localization.text("worktree.state.scanning_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if controller.filteredGroups.isEmpty {
            FreshCard(padding: 36, cornerRadius: 14) {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 34))
                        .foregroundStyle(SpaceGuardTheme.brandTeal.opacity(0.75))
                    Text(localization.text("worktree.empty.title"))
                        .font(.headline)
                    Text(localization.text("worktree.empty.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(controller.filteredGroups, id: \.id) { group in
                        repoGroupCard(group)
                            .id(group.id)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func toggleRepoCollapsed(_ groupID: String) {
        if collapsedRepoIDs.contains(groupID) {
            collapsedRepoIDs.remove(groupID)
        } else {
            collapsedRepoIDs.insert(groupID)
        }
    }

    private func repoGroupCard(_ group: GitWorktreeRepoGroup) -> some View {
        let isSearching = !controller.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isExpanded = isSearching || !collapsedRepoIDs.contains(group.id)

        return FreshCard(padding: 12, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: isExpanded ? 8 : 0) {
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            toggleRepoCollapsed(group.id)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            FreshIconBadge(
                                systemName: "folder.fill.badge.gearshape",
                                color: SpaceGuardTheme.brandTeal,
                                size: 30,
                                iconSize: 13
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: group.repoName)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if let remote = group.remoteDescriptor {
                                        FreshPillBadge(
                                            title: platformBadgeText(remote),
                                            color: remote.kind == .gitlab ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.brandSky
                                        )
                                    } else {
                                        FreshPillBadge(
                                            title: localization.text("worktree.badge.local_repo"),
                                            color: .secondary
                                        )
                                    }
                                    if let defaultBranch = group.defaultBranchName {
                                        FreshPillBadge(title: defaultBranch, color: .secondary)
                                    }
                                }
                                Text(verbatim: group.mainRepoPath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(ByteFormatters.formatBytes(group.totalIndependentBytes))
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(localization.text("worktree.group.summary", "\(group.worktrees.count)", "\(group.recommendedCount)"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: group.mainRepoPath)])
                        } label: {
                            Label(localization.text("worktree.action.reveal_main_repo"), systemImage: "folder")
                        }
                        Button {
                            controller.ignoreRepo(path: group.mainRepoPath)
                        } label: {
                            Label(localization.text("worktree.action.ignore_repo"), systemImage: "eye.slash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                if isExpanded {
                    VStack(spacing: 8) {
                        Divider().opacity(0.4).padding(.top, 2)
                        ForEach(group.worktrees, id: \.id) { item in
                            worktreeRow(item)
                                .id(item.id)
                        }
                    }
                }
            }
        }
    }

    private func worktreeRow(_ item: GitWorktreeItem) -> some View {
        let isSelected = controller.selectedItemIDs.contains(item.id)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                controller.toggleSelection(for: item)
            } label: {
                Image(systemName: item.isSelectableForCleanup
                    ? (isSelected ? "checkmark.square.fill" : "square")
                    : "lock.fill"
                )
                .font(.system(size: 15))
                .foregroundStyle(
                    !item.isSelectableForCleanup
                        ? Color.secondary
                        : (isSelected ? SpaceGuardTheme.brandTeal : Color.secondary)
                )
            }
            .buttonStyle(.plain)
            .disabled(!item.isSelectableForCleanup || controller.phase == .cleaning)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: item.isPrunable ? "exclamationmark.triangle" : "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(recommendationColor(item))
                    Text(verbatim: branchDisplayTitle(item))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    FreshPillBadge(
                        title: recommendationBadgeText(item),
                        color: recommendationColor(item)
                    )

                    if let cr = item.remoteVerification.changeRequest {
                        changeRequestBadge(cr)
                    }

                    FreshPillBadge(
                        title: mergeStatusText(item),
                        color: mergeStatusColor(item.mergeStatus)
                    )
                }

                HStack(spacing: 8) {
                    Text(verbatim: item.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.path)
                    Text("·").foregroundStyle(.tertiary)
                    Text(lastActivityText(item))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Label(workingTreeText(item), systemImage: item.workingTree.isClean ? "checkmark.circle" : "pencil.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(item.workingTree.isClean ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)

                    Label(uniqueCommitsText(item), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.caption2)
                        .foregroundStyle(
                            (!item.commitStatus.commitStatusVerified || (item.commitStatus.uniqueAheadCount ?? 0) > 0)
                                ? SpaceGuardTheme.warmAmber
                                : .secondary
                        )

                    if let reasonText = primaryBlockReasonText(item) {
                        Text(reasonText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 3) {
                if item.isPrunable {
                    Text(localization.text("worktree.size.metadata_only"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if let bytes = item.allocatedBytes {
                    let prefix = item.isFootprintComplete ? "" : "≥ "
                    Text(prefix + ByteFormatters.formatBytes(bytes))
                        .font(.callout.monospacedDigit().weight(.semibold))
                    if let buildBytes = item.buildArtifactBytes, buildBytes > 1_000_000 {
                        let names = item.topBuildArtifactNames.isEmpty ? "" : " (\(item.topBuildArtifactNames.joined(separator: "/")))"
                        Text(localization.text("worktree.size.build_breakdown", ByteFormatters.formatBytes(buildBytes), names))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(localization.text("worktree.size.calculating"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 4) {
                    if item.pathExistenceState == .exists {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                        } label: {
                            Image(systemName: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.fresh(.subtle(), size: .mini))
                        .help(localization.text("common.reveal_in_finder"))
                    }

                    Menu {
                        if let urlStr = item.remoteVerification.changeRequest?.webURL,
                           let url = URL(string: urlStr) {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(localization.text("worktree.action.open_cr"), systemImage: "safari")
                            }
                        }
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.path, forType: .string)
                        } label: {
                            Label(localization.text("common.copy_path"), systemImage: "doc.on.doc")
                        }
                        Button {
                            controller.ignoreWorktree(item)
                        } label: {
                            Label(localization.text("worktree.action.ignore_item"), systemImage: "eye.slash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
        .padding(10)
        .background(
            isSelected
                ? SpaceGuardTheme.brandTeal.opacity(0.06)
                : SpaceGuardTheme.subtleSurface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    // MARK: - 底部批量清理条与冻结确认弹层

    private var bottomActionBar: some View {
        let selected = controller.selectedItems
        let eligibleBranchCount = selected.filter(\.canCleanMergedLocalBranch).count

        return FreshCard(padding: 12, cornerRadius: 13, tint: SpaceGuardTheme.brandTeal) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        localization.text(
                            "worktree.footer.selected_summary",
                            "\(selected.count)",
                            ByteFormatters.formatBytes(controller.selectedReclaimableBytes)
                        )
                    )
                    .font(.callout.weight(.semibold))
                    if eligibleBranchCount > 0 {
                        Toggle(isOn: $deleteMergedLocalBranches) {
                            Text(localization.text("worktree.footer.delete_merged_branches", "\(eligibleBranchCount)"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .toggleStyle(.checkbox)
                    } else {
                        Text(localization.text("worktree.footer.remote_untouched_hint"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(localization.text("worktree.action.clear_selection")) {
                    controller.clearSelection()
                }
                .buttonStyle(.fresh(.secondary, size: .compact))

                Button {
                    pendingCleanupPlan = controller.freezeCleanupPlan(
                        deleteMergedLocalBranches: deleteMergedLocalBranches
                    )
                } label: {
                    Label(localization.text("worktree.action.clean_selected"), systemImage: "trash")
                }
                .buttonStyle(.fresh(.destructive, size: .regular))
                .disabled(controller.phase == .cleaning)
            }
        }
    }

    private func cleanupConfirmationSheet(plan: WorktreeMonitorController.PendingCleanupPlan) -> some View {
        let selected = plan.items
        let nonRecommended = selected.filter { !$0.isDefaultSelected }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                FreshIconBadge(
                    systemName: "trash.fill",
                    color: nonRecommended.isEmpty ? SpaceGuardTheme.brandTeal : SpaceGuardTheme.alertCoral,
                    size: 34,
                    iconSize: 16
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text("worktree.confirm.title", "\(selected.count)"))
                        .font(.headline)
                    Text(
                        localization.text(
                            "worktree.confirm.subtitle",
                            ByteFormatters.formatBytes(plan.estimatedTrashBytes)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !nonRecommended.isEmpty {
                FreshCard(padding: 10, cornerRadius: 10, tint: SpaceGuardTheme.alertCoral) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(SpaceGuardTheme.alertCoral)
                        Text(localization.text("worktree.confirm.risk_warning", "\(nonRecommended.count)"))
                            .font(.caption)
                    }
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(selected) { item in
                        HStack {
                            Text(verbatim: "\(item.mainRepoName) · \(branchDisplayTitle(item))")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(item.isPrunable ? localization.text("worktree.size.metadata_only") : ByteFormatters.formatBytes(item.allocatedBytes ?? 0))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(SpaceGuardTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 210)

            Text(localization.text("worktree.confirm.safety_note"))
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(localization.text("common.cancel")) {
                    pendingCleanupPlan = nil
                }
                .buttonStyle(.fresh(.secondary, size: .regular))

                Button(localization.text("worktree.confirm.execute")) {
                    let frozen = plan
                    pendingCleanupPlan = nil
                    controller.executeCleanup(plan: frozen)
                }
                .buttonStyle(.fresh(.destructive, size: .regular))
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    // MARK: - 文案与徽章映射辅助

    private func branchDisplayTitle(_ item: GitWorktreeItem) -> String {
        if let branch = item.branchName, !branch.isEmpty {
            return branch
        }
        if let sha = item.headSHA, sha.count >= 7 {
            return "Detached @ \(sha.prefix(7))"
        }
        return item.worktreeAdminName
    }

    private func platformBadgeText(_ remote: GitRemoteDescriptor) -> String {
        switch remote.kind {
        case .github: return remote.host == "github.com" ? "GitHub" : "GitHub (\(remote.host))"
        case .gitlab: return remote.host == "gitlab.com" ? "GitLab" : "GitLab (\(remote.host))"
        case .unknown: return remote.host
        }
    }

    @ViewBuilder
    private func changeRequestBadge(_ cr: ChangeRequestInfo) -> some View {
        let color: Color = {
            switch cr.state {
            case .merged: return SpaceGuardTheme.healthyGreen
            case .open: return SpaceGuardTheme.brandSky
            case .closed: return SpaceGuardTheme.warmAmber
            }
        }()
        if let urlStr = cr.webURL, let url = URL(string: urlStr) {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                FreshPillBadge(title: cr.displayBadge, color: color)
            }
            .buttonStyle(.plain)
            .help(cr.title)
        } else {
            FreshPillBadge(title: cr.displayBadge, color: color)
                .help(cr.title)
        }
    }

    private func recommendationBadgeText(_ item: GitWorktreeItem) -> String {
        if item.isPrunable && item.isDefaultSelected {
            return localization.text("worktree.rec.prunable")
        }
        return localization.text("worktree.rec.\(item.recommendation.rawValue)")
    }

    private func recommendationColor(_ item: GitWorktreeItem) -> Color {
        switch item.recommendation {
        case .recommendedClean: return SpaceGuardTheme.healthyGreen
        case .idleReviewRequired: return SpaceGuardTheme.warmAmber
        case .reviewRequired: return SpaceGuardTheme.brandSky
        case .highRiskDirty: return SpaceGuardTheme.alertCoral
        case .protectedActive: return .secondary
        }
    }

    private func mergeStatusText(_ item: GitWorktreeItem) -> String {
        switch item.mergeStatus {
        case let .mergedByChangeRequest(isSquash):
            return localization.text(isSquash ? "worktree.merge.squash_merged" : "worktree.merge.merged")
        case .mergedLocally:
            return localization.text("worktree.merge.local_merged")
        case .mergedWithNewCommits:
            return localization.text("worktree.merge.merged_with_new_commits")
        case .openChangeRequest:
            return localization.text("worktree.merge.open_cr")
        case .closedUnmerged:
            return localization.text("worktree.merge.closed_unmerged")
        case .unmerged:
            return localization.text("worktree.merge.unmerged")
        case .unknownCommitStatus:
            return localization.text("worktree.merge.unknown_commits")
        case .unverifiedRemote:
            return localization.text("worktree.merge.unverified")
        }
    }

    private func mergeStatusColor(_ status: GitWorktreeMergeStatus) -> Color {
        switch status {
        case .mergedByChangeRequest, .mergedLocally:
            return SpaceGuardTheme.healthyGreen
        case .openChangeRequest:
            return SpaceGuardTheme.brandSky
        case .mergedWithNewCommits, .closedUnmerged, .unknownCommitStatus:
            return SpaceGuardTheme.alertCoral
        case .unmerged, .unverifiedRemote:
            return SpaceGuardTheme.warmAmber
        }
    }

    private func workingTreeText(_ item: GitWorktreeItem) -> String {
        if item.isPrunable {
            return localization.text("worktree.status.missing_dir")
        }
        if case .unverifiable = item.pathExistenceState {
            return localization.text("worktree.status.path_unverifiable")
        }
        if item.workingTree.statusCheckFailed {
            return localization.text("worktree.status.check_failed")
        }
        if item.workingTree.isClean {
            return localization.text("worktree.status.clean")
        }
        return localization.text(
            "worktree.status.dirty_detail",
            "\(item.workingTree.modifiedCount)",
            "\(item.workingTree.stagedCount)",
            "\(item.workingTree.untrackedCount)"
        )
    }

    private func uniqueCommitsText(_ item: GitWorktreeItem) -> String {
        guard item.commitStatus.commitStatusVerified,
              let ahead = item.commitStatus.uniqueAheadCount else {
            return localization.text("worktree.commits.unknown")
        }
        if ahead == 0 {
            return localization.text("worktree.commits.none")
        }
        if let unpushed = item.commitStatus.unpushedCount, unpushed > 0 {
            return localization.text("worktree.commits.ahead_unpushed", "\(ahead)", "\(unpushed)")
        }
        return localization.text("worktree.commits.ahead_only", "\(ahead)")
    }

    private func lastActivityText(_ item: GitWorktreeItem) -> String {
        guard let date = item.lastActivityAt else {
            return localization.text("worktree.activity.unknown")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = localization.locale
        formatter.unitsStyle = .short
        let rel = formatter.localizedString(for: date, relativeTo: Date())
        if let days = item.idleDays(), days >= item.idleThresholdDays {
            return localization.text("worktree.activity.idle_suffix", rel)
        }
        return rel
    }

    private func primaryBlockReasonText(_ item: GitWorktreeItem) -> String? {
        guard let first = item.nonDefaultReasons.first else { return nil }
        switch first {
        case .outsideAuthorizedRoots:
            return localization.text("worktree.reason.outside_authorized")
        case .mainRepoOutsideAuthorizedRoots:
            return localization.text("worktree.reason.main_repo_outside_authorized")
        case .unverifiedBidirectionalLink:
            return localization.text("worktree.reason.unverified_link")
        case .containsNestedGitRepos:
            return localization.text("worktree.reason.nested_git")
        case .nestedGitUnverifiable:
            return localization.text("worktree.reason.nested_git_unverifiable")
        case let .pathUnverifiable(detail):
            return localization.text("worktree.reason.path_unverifiable", detail)
        case .commitStatusUnknown:
            return localization.text("worktree.reason.commit_unknown")
        case let .ignoredNonCacheFiles(count, samples):
            let sampleStr = samples.isEmpty ? "" : "（\(samples.joined(separator: ", "))）"
            return localization.text("worktree.reason.ignored_non_cache", "\(count)", sampleStr)
        case .missingWithUnmergedHead:
            return localization.text("worktree.reason.missing_unmerged_head")
        case let .activeProcess(name):
            return localization.text("worktree.reason.active_process", name)
        case let .locked(reason):
            if let reason, !reason.isEmpty {
                return localization.text("worktree.reason.locked_with_reason", reason)
            }
            return localization.text("worktree.reason.locked")
        case .recentlyActive:
            return localization.text("worktree.reason.recently_active")
        case .denylistProtected:
            return localization.text("worktree.reason.denylist")
        case .remoteUnverified:
            return localization.text("worktree.reason.remote_unverified")
        case .mergedWithNewCommits:
            return localization.text("worktree.reason.merged_new_commits")
        default:
            return nil
        }
    }
}

/// 授权扫描目录管理弹层（支持开关默认开发/AI 目录，并通过 `NSOpenPanel` 增删自定义目录）。
struct WorktreeAuthorizedRootsSheet: View {
    @Bindable var preferences: WorktreePreferences
    let localization: LocalizationController
    let onApplyRescan: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(localization.text("worktree.roots.title"))
                    .font(.headline)
                Spacer()
                Button(localization.text("worktree.roots.add_custom")) {
                    pickDirectory()
                }
                .buttonStyle(.fresh(.primary, size: .compact))
            }

            Text(localization.text("worktree.roots.subtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)

            List {
                ForEach(preferences.roots) { root in
                    let exists = FileManager.default.fileExists(atPath: root.path)
                    HStack(spacing: 10) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { root.isEnabled },
                                set: { preferences.setRootEnabled(id: root.id, enabled: $0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.checkbox)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: root.path)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                FreshPillBadge(
                                    title: localization.text("worktree.roots.kind.\(root.kind.rawValue)"),
                                    color: root.kind == .agentDirectory ? SpaceGuardTheme.brandSky : SpaceGuardTheme.brandTeal
                                )
                                if !exists {
                                    FreshPillBadge(
                                        title: localization.text("worktree.roots.not_found"),
                                        color: .secondary
                                    )
                                }
                            }
                        }
                        Spacer()
                        if !root.isDefault {
                            Button(role: .destructive) {
                                preferences.removeRoot(id: root.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(SpaceGuardTheme.alertCoral)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .frame(height: 260)

            HStack {
                Button(localization.text("worktree.roots.reset_defaults")) {
                    preferences.resetDefaultRoots()
                }
                .buttonStyle(.fresh(.secondary, size: .compact))
                Spacer()
                Button(localization.text("settings.action.close")) {
                    dismiss()
                    onApplyRescan()
                }
                .buttonStyle(.fresh(.primary, size: .compact))
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    @MainActor
    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = localization.text("worktree.roots.panel_prompt")
        if panel.runModal() == .OK {
            for url in panel.urls {
                preferences.addCustomRoot(path: url.path)
            }
        }
    }
}
