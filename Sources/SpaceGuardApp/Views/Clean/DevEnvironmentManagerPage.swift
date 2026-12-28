import AppKit
import Darwin
import Foundation
import Observation
import os
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller
import SwiftUI

/// 开发软件 / CLI 工具的卸载执行器（支持 Homebrew 固定参数 `uninstall` 与独立二进制/目录移入废纸篓）。
struct DevEnvironmentRemover: Sendable {
    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving
    /// Homebrew 子进程单次卸载超时秒数（默认 120 秒，单测可注入更短值验证超时中止）。
    let subprocessTimeoutSeconds: TimeInterval

    private static let maxCapturedOutputBytes = 64 * 1024

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover(),
        subprocessTimeoutSeconds: TimeInterval = 120
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
        self.subprocessTimeoutSeconds = max(0.2, subprocessTimeoutSeconds)
    }

    struct Outcome: Sendable, Equatable {
        let succeeded: Bool
        let message: LocalizedMessage
    }

    /// 复用共享 `BoundedSubprocessRunner`，并发排空管道并支持超时与取消终止。
    private static func runBoundedSubprocess(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) throws -> (exitCode: Int32, timedOut: Bool, cancelled: Bool, outputTail: String) {
        let result = try BoundedSubprocessRunner.run(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: maxCapturedOutputBytes
        )
        return (result.exitCode, result.timedOut, result.cancelled, result.combinedOutput)
    }

    /// 移除单个条目：Homebrew 走无 shell 注入的 `Process(executableURL: brew, arguments: ["uninstall", ...])`，独立二进制/目录走废纸篓。
    func remove(_ item: DevEnvironmentItem) -> Outcome {
        switch item.removalKind {
        case let .homebrewCommand(brewExecutable, arguments, _):
            guard FileManager.default.isExecutableFile(atPath: brewExecutable) else {
                return Outcome(
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "dev.error.brew_not_found",
                        arguments: [brewExecutable],
                        fallback: "未找到可执行 brew：\(brewExecutable)"
                    )
                )
            }
            do {
                let result = try Self.runBoundedSubprocess(
                    executable: brewExecutable,
                    arguments: arguments,
                    timeoutSeconds: subprocessTimeoutSeconds
                )
                if result.cancelled {
                    return Outcome(
                        succeeded: false,
                        message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")
                    )
                }
                if result.timedOut {
                    return Outcome(
                        succeeded: false,
                        message: LocalizedMessage(
                            key: "dev.error.brew_timeout",
                            arguments: ["\(Int(subprocessTimeoutSeconds))"],
                            fallback: "brew 卸载超时（超过 \(Int(subprocessTimeoutSeconds)) 秒），已自动终止子进程"
                        )
                    )
                }
                if result.exitCode == 0 {
                    return Outcome(
                        succeeded: true,
                        message: LocalizedMessage(key: "dev.success.brew_uninstalled", fallback: "Homebrew 卸载成功")
                    )
                }
                if let lastLine = result.outputTail.split(separator: "\n").last.map(String.init), !lastLine.isEmpty {
                    return Outcome(
                        succeeded: false,
                        message: LocalizedMessage(
                            key: "dev.error.brew_uninstall_failed",
                            arguments: [lastLine],
                            fallback: "brew 卸载失败（可能存在被其他包依赖）：\(lastLine)"
                        )
                    )
                }
                return Outcome(
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "dev.error.brew_uninstall_exit_code",
                        arguments: ["\(result.exitCode)"],
                        fallback: "brew 卸载失败（退出码 \(result.exitCode)）"
                    )
                )
            } catch {
                return Outcome(
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "dev.error.brew_launch_failed",
                        arguments: [error.localizedDescription],
                        fallback: "启动 brew 失败：\(error.localizedDescription)"
                    )
                )
            }

        case .moveToTrash:
            guard let expectedIdentity = item.identity else {
                return Outcome(
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "cleaner.error.missing_identity",
                        fallback: "缺少扫描期物理身份快照，已按安全原则跳过"
                    )
                )
            }
            let verification = SafeTrashPathVerifier.verify(
                path: item.path,
                expectedIdentity: expectedIdentity,
                expectDirectory: item.isDirectory,
                denylist: denylist,
                allowLeafSymlink: !item.isDirectory
            )
            let verified: SafeTrashPathVerifier.VerifiedTarget
            switch verification {
            case let .verified(target):
                verified = target
            case let .blocked(message):
                return Outcome(succeeded: false, message: message)
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verified.realPath, isDirectory: item.isDirectory))
                return Outcome(
                    succeeded: true,
                    message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓")
                )
            } catch {
                return Outcome(
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "dev.error.trash_failed",
                        arguments: [error.localizedDescription],
                        fallback: "移入废纸篓失败（可能需要管理员权限或在访达中操作）：\(error.localizedDescription)"
                    )
                )
            }

        case .managedByApp:
            return Outcome(
                succeeded: false,
                message: LocalizedMessage(
                    key: "dev.error.managed_by_app",
                    fallback: "该命令归属已安装 App，请通过「软件卸载」移除对应应用"
                )
            )

        case let .readOnlyNotice(reason):
            return Outcome(succeeded: false, message: item.readOnlyMessage ?? .literal(reason))
        }
    }
}

/// 1.0 开发环境与 CLI 工具管理控制器（两阶段：毫秒出列表 + 后台 4 路并发算体积）。
@MainActor
@Observable
final class DevEnvironmentManagerController {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case removing(itemID: String)
    }

    enum FilterCategory: String, CaseIterable, Identifiable {
        case all
        case homebrew
        case standaloneCLI
        case runtimeEnvironment

        var id: String { rawValue }
    }

    struct ActionBanner: Equatable {
        let succeeded: Bool
        let itemName: LocalizedMessage?
        let message: LocalizedMessage
    }

    private(set) var phase: Phase = .idle
    private(set) var scanResult: DevEnvironmentScanResult?
    private(set) var isCalculatingSizes = false
    var lastActionBanner: ActionBanner?
    var pendingConfirmItem: DevEnvironmentItem?
    var filter: FilterCategory = .all
    var searchText: String = ""

    private let scanner: DevEnvironmentScanner
    private let remover: DevEnvironmentRemover
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var sizingTask: Task<Void, Never>?

    init(
        scanner: DevEnvironmentScanner = DevEnvironmentScanner(),
        remover: DevEnvironmentRemover = DevEnvironmentRemover()
    ) {
        self.scanner = scanner
        self.remover = remover
    }

    func loadIfNeeded() {
        guard phase == .idle else { return }
        scan()
    }

    func scan() {
        let token = UUID()
        generation = token
        activeTask?.cancel()
        sizingTask?.cancel()
        sizingTask = nil
        pendingConfirmItem = nil
        isCalculatingSizes = false
        phase = .scanning

        let scanner = self.scanner
        activeTask = Task { [weak self] in
            let fastWorker = Task.detached(priority: .userInitiated) {
                defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                return autoreleasepool {
                    scanner.scan(includeSizes: false)
                }
            }
            let fastResult = await withTaskCancellationHandler {
                await fastWorker.value
            } onCancel: {
                fastWorker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanResult = fastResult
            self.phase = .ready
            self.activeTask = nil

            let pendingDirs = fastResult.items
                .filter { $0.allocatedBytes == nil }
                .map { (id: $0.id, path: $0.resolvedPath ?? $0.path, isDir: $0.isDirectory) }
            guard !pendingDirs.isEmpty else { return }

            self.isCalculatingSizes = true
            self.sizingTask = Task { [weak self] in
                let sizeWorker = Task.detached(priority: .background) { () -> [String: Int64?] in
                    defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                    return await withTaskGroup(of: (String, Int64?).self) { group in
                        var nextIndex = 0
                        let concurrency = min(2, pendingDirs.count)
                        func enqueueNext() {
                            guard nextIndex < pendingDirs.count, !Task.isCancelled else { return }
                            let target = pendingDirs[nextIndex]
                            nextIndex += 1
                            group.addTask(priority: .background) {
                                guard !Task.isCancelled else { return (target.id, nil) }
                                let bytes = BurstVolumeScanner.fastAllocatedBytes(
                                    atPath: target.path,
                                    maxDepth: target.isDir ? 18 : 2,
                                    maxEntries: 40_000
                                )
                                return (target.id, bytes)
                            }
                        }
                        for _ in 0..<concurrency { enqueueNext() }
                        var map: [String: Int64?] = [:]
                        map.reserveCapacity(pendingDirs.count)
                        while let (id, bytes) = await group.next() {
                            enqueueNext()
                            map[id] = bytes
                        }
                        return map
                    }
                }
                let sizeMap = await withTaskCancellationHandler {
                    await sizeWorker.value
                } onCancel: {
                    sizeWorker.cancel()
                }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if let current = self.scanResult {
                    self.scanResult = current.updatingSizes(sizeMap)
                }
                self.isCalculatingSizes = false
                self.sizingTask = nil
            }
        }
    }

    func confirmRemove(_ item: DevEnvironmentItem) {
        pendingConfirmItem = nil
        lastActionBanner = nil
        let token = UUID()
        generation = token
        phase = .removing(itemID: item.id)
        let remover = self.remover

        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                remover.remove(item)
            }
            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }
            self.lastActionBanner = ActionBanner(
                succeeded: outcome.succeeded,
                itemName: item.nameMessage,
                message: outcome.message
            )
            if outcome.succeeded, let current = self.scanResult {
                let remaining = current.items.filter { $0.id != item.id }
                self.scanResult = DevEnvironmentScanResult(items: remaining, scannedAt: current.scannedAt)
            }
            self.phase = .ready
            self.activeTask = nil
        }
    }

    func cancelTasks() {
        generation = UUID()
        activeTask?.cancel()
        sizingTask?.cancel()
        activeTask = nil
        sizingTask = nil
    }

    var filteredItems: [DevEnvironmentItem] {
        guard let items = scanResult?.items else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let catalog = LocalizedCatalog.shared
        return items.filter { item in
            switch filter {
            case .all: break
            case .homebrew: guard item.category == .homebrew else { return false }
            case .standaloneCLI: guard item.category == .standaloneCLI else { return false }
            case .runtimeEnvironment: guard item.category == .runtimeEnvironment else { return false }
            }
            if !query.isEmpty {
                return item.name.lowercased().contains(query)
                    || catalog.resolve(item.nameMessage, localeIdentifier: "en").lowercased().contains(query)
                    || item.path.lowercased().contains(query)
                    || item.sourceBadge.lowercased().contains(query)
                    || catalog.resolve(item.sourceBadgeMessage, localeIdentifier: "en").lowercased().contains(query)
                    || (item.resolvedPath?.lowercased().contains(query) ?? false)
            }
            return true
        }
    }

    func count(for category: DevEnvironmentCategory) -> Int {
        scanResult?.items.filter { $0.category == category }.count ?? 0
    }
}

/// SpaceGuard 开发环境与命令行工具管理页：
/// 顶部并列切换「开发工具与环境（Homebrew / 独立 CLI / 语言运行时）」与「Git Worktree 治理」。
struct DevEnvironmentManagerPage: View {
    let localization: LocalizationController
    private let worktreeController: WorktreeMonitorController?
    private let externalSection: Binding<DevEnvironmentSection>?
    private let onOpenSettings: () -> Void

    @State private var controller = DevEnvironmentManagerController()
    @State private var localSection: DevEnvironmentSection = .tools
    @State private var fallbackWorktreeController: WorktreeMonitorController

    init(
        localization: LocalizationController,
        worktreeController: WorktreeMonitorController? = nil,
        externalSection: Binding<DevEnvironmentSection>? = nil,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.localization = localization
        self.worktreeController = worktreeController
        self.externalSection = externalSection
        self.onOpenSettings = onOpenSettings
        self._fallbackWorktreeController = State(
            initialValue: worktreeController ?? WorktreeMonitorController.makeDefault()
        )
    }

    private var activeSection: Binding<DevEnvironmentSection> {
        externalSection ?? $localSection
    }

    private var resolvedWorktreeController: WorktreeMonitorController {
        worktreeController ?? fallbackWorktreeController
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionSwitcherBar

            if activeSection.wrappedValue == .worktrees {
                GitWorktreeManagerView(
                    controller: resolvedWorktreeController,
                    localization: localization,
                    onOpenSettings: onOpenSettings
                )
            } else {
                headerBar
                summaryCards
                controlsBar

                if let banner = controller.lastActionBanner {
                    FreshCard(
                        padding: 11,
                        cornerRadius: 12,
                        tint: banner.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
                    ) {
                        HStack(spacing: 8) {
                            Image(systemName: banner.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(banner.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)
                            if let itemName = banner.itemName {
                                Text(localization.text("dev.banner.item_result", localization.resolve(itemName), localization.resolve(banner.message)))
                                    .font(.callout)
                            } else {
                                Text(verbatim: localization.resolve(banner.message))
                                    .font(.callout)
                            }
                            Spacer()
                        }
                    }
                }

                if let confirming = controller.pendingConfirmItem {
                    confirmRemovalBanner(confirming)
                }

                listBody
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if activeSection.wrappedValue == .tools {
                controller.loadIfNeeded()
            } else {
                resolvedWorktreeController.loadIfNeeded()
            }
        }
        .onChange(of: activeSection.wrappedValue) { _, newValue in
            if newValue == .tools {
                controller.loadIfNeeded()
            } else {
                resolvedWorktreeController.loadIfNeeded()
            }
        }
        .onDisappear {
            controller.cancelTasks()
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
    }

    private var sectionSwitcherBar: some View {
        let recommendedCount = resolvedWorktreeController.guardianSummary?.recommendedCount ?? 0
        return HStack(spacing: 6) {
            sectionSwitchButton(
                section: .tools,
                symbol: "terminal.fill",
                title: localization.text(DevEnvironmentSection.tools.titleKey),
                badgeCount: nil
            )
            sectionSwitchButton(
                section: .worktrees,
                symbol: "arrow.triangle.branch",
                title: localization.text(DevEnvironmentSection.worktrees.titleKey),
                badgeCount: recommendedCount > 0 ? recommendedCount : nil
            )
        }
        .padding(4)
        .frame(maxWidth: .infinity)
        .background(
            SpaceGuardTheme.cardFill,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(SpaceGuardTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func sectionSwitchButton(
        section: DevEnvironmentSection,
        symbol: String,
        title: String,
        badgeCount: Int?
    ) -> some View {
        let isSelected = activeSection.wrappedValue == section
        return Button {
            activeSection.wrappedValue = section
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSelected ? SpaceGuardTheme.brandTeal : .secondary)
                Text(verbatim: title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                if let badgeCount {
                    FreshPillBadge(title: "\(badgeCount)", color: SpaceGuardTheme.brandTeal)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? SpaceGuardTheme.selectedRowFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isSelected ? SpaceGuardTheme.selectedRowBorder : Color.clear,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "terminal.fill",
                color: SpaceGuardTheme.brandTeal,
                size: 38,
                iconSize: 18
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(localization.text("dev.title"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if let total = controller.scanResult?.items.count {
                        FreshPillBadge(title: "\(total)", color: SpaceGuardTheme.brandTeal)
                    }
                    if controller.isCalculatingSizes {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(localization.text("dev.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.scan()
            } label: {
                Label(localization.text("dev.action.rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.fresh(.primary, size: .regular))
            .disabled(controller.phase == .scanning)
        }
    }

    private var summaryCards: some View {
        HStack(spacing: 10) {
            FreshMetricTile(
                title: localization.text("dev.category.homebrew"),
                value: "\(controller.count(for: .homebrew))",
                accent: SpaceGuardTheme.warmAmber,
                systemImage: "mug.fill"
            )
            FreshMetricTile(
                title: localization.text("dev.category.standaloneCLI"),
                value: "\(controller.count(for: .standaloneCLI))",
                accent: SpaceGuardTheme.brandSky,
                systemImage: "terminal"
            )
            FreshMetricTile(
                title: localization.text("dev.category.runtimeEnvironment"),
                value: "\(controller.count(for: .runtimeEnvironment))",
                accent: SpaceGuardTheme.brandTeal,
                systemImage: "cube.box"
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
                    TextField(localization.text("dev.search.placeholder"), text: $controller.searchText)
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
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minWidth: 210, maxWidth: 340)

                Picker("", selection: $controller.filter) {
                    Text(localization.text("dev.filter.all")).tag(DevEnvironmentManagerController.FilterCategory.all)
                    Text("Homebrew").tag(DevEnvironmentManagerController.FilterCategory.homebrew)
                    Text(localization.text("dev.filter.standalone")).tag(DevEnvironmentManagerController.FilterCategory.standaloneCLI)
                    Text(localization.text("dev.filter.runtime")).tag(DevEnvironmentManagerController.FilterCategory.runtimeEnvironment)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    private func confirmRemovalBanner(_ item: DevEnvironmentItem) -> some View {
        let displayName = localization.resolve(item.nameMessage)
        return FreshCard(padding: 13, cornerRadius: 13, tint: SpaceGuardTheme.alertCoral) {
            VStack(alignment: .leading, spacing: 8) {
                Text(localization.text("dev.confirm.title", displayName))
                    .font(.headline)
                switch item.removalKind {
                case let .homebrewCommand(_, _, command):
                    Text(localization.text("dev.confirm.brew_body", command))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                case .moveToTrash:
                    Text(localization.text("dev.confirm.trash_body", item.path))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                default:
                    EmptyView()
                }
                HStack {
                    Button(localization.text("common.cancel")) {
                        controller.pendingConfirmItem = nil
                    }
                    .buttonStyle(.fresh(.secondary, size: .regular))
                    Spacer()
                    Button(localization.text("dev.confirm.button"), role: .destructive) {
                        controller.confirmRemove(item)
                    }
                    .buttonStyle(.fresh(.destructive, size: .regular))
                }
            }
        }
    }

    @ViewBuilder
    private var listBody: some View {
        switch controller.phase {
        case .idle, .scanning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(localization.text("dev.scanning.title"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            Spacer()

        default:
            let items = controller.filteredItems
            if items.isEmpty {
                FreshCard(padding: 28, cornerRadius: 14) {
                    VStack(spacing: 10) {
                        FreshIconBadge(systemName: "terminal", color: SpaceGuardTheme.brandTeal, size: 44, iconSize: 20)
                        Text(localization.text("dev.empty.title"))
                            .font(.headline)
                        Text(localization.text("dev.empty.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                Spacer()
            } else {
                FreshCard(padding: 0, cornerRadius: 14) {
                    List(items) { item in
                        itemRow(item)
                            .padding(.vertical, 4)
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func itemRow(_ item: DevEnvironmentItem) -> some View {
        let isRemovingThis = (controller.phase == .removing(itemID: item.id))
        return HStack(spacing: 11) {
            FreshIconBadge(
                systemName: iconName(for: item.category),
                color: iconColor(for: item.category),
                size: 32,
                iconSize: 14
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: localization.resolve(item.nameMessage))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if let version = item.version {
                        FreshPillBadge(title: version, color: .secondary)
                    }
                    FreshPillBadge(title: localization.resolve(item.sourceBadgeMessage), color: iconColor(for: item.category))
                }
                Text(verbatim: item.resolvedPath.map { "\(item.path) → \($0)" } ?? item.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.resolvedPath ?? item.path)
                Text(verbatim: localization.resolve(item.descriptionMessage))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Text(verbatim: item.allocatedBytes.map(formatBytes)
                 ?? (controller.isCalculatingSizes ? localization.text("common.sizing") : "—"))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)

            if isRemovingThis {
                ProgressView().controlSize(.small)
            } else {
                actionControls(for: item)
            }
        }
    }

    @ViewBuilder
    private func actionControls(for item: DevEnvironmentItem) -> some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "folder")
                    .font(.caption)
            }
            .buttonStyle(.fresh(.subtle(), size: .mini))
            .help(localization.text("common.reveal_in_finder"))

            switch item.removalKind {
            case let .homebrewCommand(_, _, displayCommand):
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayCommand, forType: .string)
                    controller.lastActionBanner = DevEnvironmentManagerController.ActionBanner(
                        succeeded: true,
                        itemName: nil,
                        message: LocalizedMessage(
                            key: "dev.banner.copied_command",
                            arguments: [displayCommand],
                            fallback: "已复制命令：\(displayCommand)"
                        )
                    )
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.fresh(.subtle(), size: .mini))
                .help(localization.text("dev.action.copy_command", displayCommand))

                Button(localization.text("dev.action.uninstall"), role: .destructive) {
                    controller.pendingConfirmItem = item
                }
                .buttonStyle(.fresh(.softDestructive, size: .compact))

            case .moveToTrash:
                Button(localization.text("common.move_to_trash"), role: .destructive) {
                    controller.pendingConfirmItem = item
                }
                .buttonStyle(.fresh(.softDestructive, size: .compact))

            case let .managedByApp(appPath):
                Button(localization.text("dev.action.show_app")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appPath)])
                }
                .buttonStyle(.fresh(.secondary, size: .compact))

            case .readOnlyNotice:
                EmptyView()
            }
        }
    }

    private func iconName(for category: DevEnvironmentCategory) -> String {
        switch category {
        case .homebrew: return "mug.fill"
        case .standaloneCLI: return "terminal.fill"
        case .runtimeEnvironment: return "cube.box.fill"
        }
    }

    private func iconColor(for category: DevEnvironmentCategory) -> Color {
        switch category {
        case .homebrew: return SpaceGuardTheme.warmAmber
        case .standaloneCLI: return SpaceGuardTheme.brandSky
        case .runtimeEnvironment: return SpaceGuardTheme.brandTeal
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
