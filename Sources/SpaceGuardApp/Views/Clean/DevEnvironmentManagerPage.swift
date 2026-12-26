import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller
import SwiftUI

/// 开发软件 / CLI 工具的卸载执行器（支持 Homebrew 固定参数 `uninstall` 与独立二进制/目录移入废纸篓）。
struct DevEnvironmentRemover: Sendable {
    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover()
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
    }

    struct Outcome: Sendable, Equatable {
        let succeeded: Bool
        let message: String
    }

    /// 移除单个条目：Homebrew 走无 shell 注入的 `Process(executableURL: brew, arguments: ["uninstall", ...])`，独立二进制/目录走废纸篓。
    func remove(_ item: DevEnvironmentItem, isEnglish: Bool = false) -> Outcome {
        switch item.removalKind {
        case let .homebrewCommand(brewExecutable, arguments, _):
            guard FileManager.default.isExecutableFile(atPath: brewExecutable) else {
                return Outcome(
                    succeeded: false,
                    message: isEnglish ? "Executable brew not found: \(brewExecutable)" : "未找到可执行 brew：\(brewExecutable)"
                )
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: brewExecutable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(decoding: outputData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    return Outcome(succeeded: true, message: isEnglish ? "Uninstalled via Homebrew" : "Homebrew 卸载成功")
                }
                let fallback = isEnglish ? "exit code \(process.terminationStatus)" : "退出码 \(process.terminationStatus)"
                let summary = output.split(separator: "\n").last.map(String.init) ?? fallback
                return Outcome(
                    succeeded: false,
                    message: isEnglish
                        ? "brew uninstall failed (possibly required by another package): \(summary)"
                        : "brew 卸载失败（可能存在被其他包依赖）：\(summary)"
                )
            } catch {
                return Outcome(
                    succeeded: false,
                    message: isEnglish ? "Failed to launch brew: \(error.localizedDescription)" : "启动 brew 失败：\(error.localizedDescription)"
                )
            }

        case .moveToTrash:
            guard let normalized = denylist.normalizePath(item.path) else {
                return Outcome(succeeded: false, message: isEnglish ? "Invalid path; operation rejected" : "路径非法，已拒绝操作")
            }
            if let denied = denylist.match(path: normalized, isDirectory: item.isDirectory) {
                let reason = denied.localizedReason(isEnglish: isEnglish)
                return Outcome(succeeded: false, message: isEnglish ? "Protected: \(reason)" : "命中系统红线保护：\(reason)")
            }
            var st = stat()
            guard Darwin.lstat(normalized, &st) == 0 else {
                return Outcome(succeeded: false, message: isEnglish ? "Target no longer exists" : "目标已不存在")
            }
            guard (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                return Outcome(succeeded: false, message: isEnglish ? "Target is a cloud placeholder; skipped" : "目标为云占位文件，已跳过")
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: normalized, isDirectory: item.isDirectory))
                return Outcome(succeeded: true, message: isEnglish ? "Moved to macOS Trash" : "已移入系统废纸篓")
            } catch {
                return Outcome(
                    succeeded: false,
                    message: isEnglish
                        ? "Failed to move to Trash (admin privileges or Finder removal may be required): \(error.localizedDescription)"
                        : "移入废纸篓失败（可能需要管理员权限或在访达中操作）：\(error.localizedDescription)"
                )
            }

        case .managedByApp:
            return Outcome(
                succeeded: false,
                message: isEnglish
                    ? "Managed by an installed app; remove the parent app via App Uninstaller"
                    : "该命令归属已安装 App，请通过「软件卸载」移除对应应用"
            )

        case let .readOnlyNotice(reason):
            return Outcome(succeeded: false, message: isEnglish ? (item.englishReadOnlyReason ?? reason) : reason)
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

    private(set) var phase: Phase = .idle
    private(set) var scanResult: DevEnvironmentScanResult?
    private(set) var isCalculatingSizes = false
    var lastActionBanner: (succeeded: Bool, message: String)?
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

    func confirmRemove(_ item: DevEnvironmentItem, isEnglish: Bool = false) {
        pendingConfirmItem = nil
        lastActionBanner = nil
        let token = UUID()
        generation = token
        phase = .removing(itemID: item.id)
        let remover = self.remover
        let displayName = item.localizedName(isEnglish: isEnglish)

        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                remover.remove(item, isEnglish: isEnglish)
            }
            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }
            self.lastActionBanner = (
                outcome.succeeded,
                isEnglish ? "\"\(displayName)\": \(outcome.message)" : "「\(displayName)」：\(outcome.message)"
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
        return items.filter { item in
            switch filter {
            case .all: break
            case .homebrew: guard item.category == .homebrew else { return false }
            case .standaloneCLI: guard item.category == .standaloneCLI else { return false }
            case .runtimeEnvironment: guard item.category == .runtimeEnvironment else { return false }
            }
            if !query.isEmpty {
                return item.name.lowercased().contains(query)
                    || item.localizedName(isEnglish: true).lowercased().contains(query)
                    || item.path.lowercased().contains(query)
                    || item.sourceBadge.lowercased().contains(query)
                    || item.localizedSourceBadge(isEnglish: true).lowercased().contains(query)
                    || (item.resolvedPath?.lowercased().contains(query) ?? false)
            }
            return true
        }
    }

    func count(for category: DevEnvironmentCategory) -> Int {
        scanResult?.items.filter { $0.category == category }.count ?? 0
    }
}

/// SpaceGuard 1.0 开发环境与命令行工具管理页：
/// 统一列出 Homebrew（Formula/Cask）、非 Brew 独立安装的 CLI 工具（如手动安装的 ffmpeg 等）以及语言运行时/SDK 环境。
struct DevEnvironmentManagerPage: View {
    let localization: LocalizationController
    @State private var controller = DevEnvironmentManagerController()

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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
                        Text(verbatim: banner.message)
                            .font(.callout)
                        Spacer()
                    }
                }
            }

            if let confirming = controller.pendingConfirmItem {
                confirmRemovalBanner(confirming)
            }

            listBody
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            controller.loadIfNeeded()
        }
        .onDisappear {
            controller.cancelTasks()
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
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
                    Text(word("开发环境与命令行工具", "Dev Environments & CLI Tools"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if let total = controller.scanResult?.items.count {
                        FreshPillBadge(title: "\(total)", color: SpaceGuardTheme.brandTeal)
                    }
                    if controller.isCalculatingSizes {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(word("管理 Homebrew、独立命令行工具与开发运行时",
                          "Manage Homebrew packages, standalone CLI tools, and dev runtimes."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.scan()
            } label: {
                Label(word("重新扫描", "Rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .tint(SpaceGuardTheme.brandTeal)
            .disabled(controller.phase == .scanning)
        }
    }

    private var summaryCards: some View {
        HStack(spacing: 10) {
            FreshMetricTile(
                title: word("Homebrew 软件包", "Homebrew"),
                value: "\(controller.count(for: .homebrew))",
                accent: SpaceGuardTheme.warmAmber,
                systemImage: "mug.fill"
            )
            FreshMetricTile(
                title: word("独立 CLI（非 Brew）", "Standalone CLI"),
                value: "\(controller.count(for: .standaloneCLI))",
                accent: SpaceGuardTheme.brandSky,
                systemImage: "terminal"
            )
            FreshMetricTile(
                title: word("开发运行时与 SDK", "Runtimes & SDKs"),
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
                    TextField(word("搜索工具名（如 ffmpeg、node、python）或路径", "Search tool name (e.g. ffmpeg, node) or path"), text: $controller.searchText)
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
                    Text(word("全部", "All")).tag(DevEnvironmentManagerController.FilterCategory.all)
                    Text("Homebrew").tag(DevEnvironmentManagerController.FilterCategory.homebrew)
                    Text(word("独立 CLI", "Standalone CLI")).tag(DevEnvironmentManagerController.FilterCategory.standaloneCLI)
                    Text(word("运行时与环境", "Runtimes")).tag(DevEnvironmentManagerController.FilterCategory.runtimeEnvironment)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    private func confirmRemovalBanner(_ item: DevEnvironmentItem) -> some View {
        let displayName = item.localizedName(isEnglish: isEnglish)
        return FreshCard(padding: 13, cornerRadius: 13, tint: SpaceGuardTheme.alertCoral) {
            VStack(alignment: .leading, spacing: 8) {
                Text(word("确认移除「\(displayName)」？", "Confirm removing \"\(displayName)\"?"))
                    .font(.headline)
                switch item.removalKind {
                case let .homebrewCommand(_, _, command):
                    Text(word("将执行官方命令 `\(command)` 卸载此软件包及其符号链接。",
                              "Will execute `\(command)` to cleanly uninstall this package."))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                case .moveToTrash:
                    Text(word("将把 \(item.path) 直接移入系统废纸篓（不提供应用内撤销）。",
                              "Will move \(item.path) directly to macOS Trash."))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                default:
                    EmptyView()
                }
                HStack {
                    Button(word("取消", "Cancel")) {
                        controller.pendingConfirmItem = nil
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(word("确认执行", "Confirm"), role: .destructive) {
                        controller.confirmRemove(item, isEnglish: isEnglish)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.alertCoral)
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
                    Text(word("正在扫描 Homebrew、独立命令行工具（/usr/local/bin、~/.local/bin 等）与开发运行时…",
                              "Scanning Homebrew, standalone CLI directories, and dev runtimes…"))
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
                        Text(word("未找到匹配的开发工具或环境", "No matching dev tools or environments"))
                            .font(.headline)
                        Text(word("可清空搜索关键词或切换顶部分类标签。", "Try clearing your search or switching category tabs."))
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
                    Text(verbatim: item.localizedName(isEnglish: isEnglish))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if let version = item.version {
                        FreshPillBadge(title: version, color: .secondary)
                    }
                    FreshPillBadge(title: item.localizedSourceBadge(isEnglish: isEnglish), color: iconColor(for: item.category))
                }
                Text(verbatim: item.resolvedPath.map { "\(item.path) → \($0)" } ?? item.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.resolvedPath ?? item.path)
                Text(verbatim: item.localizedDescription(isEnglish: isEnglish))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Text(verbatim: item.allocatedBytes.map(formatBytes)
                 ?? (controller.isCalculatingSizes ? word("计算中…", "Sizing…") : "—"))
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
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(word("在访达中显示", "Reveal in Finder"))

            switch item.removalKind {
            case let .homebrewCommand(_, _, displayCommand):
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayCommand, forType: .string)
                    controller.lastActionBanner = (true, word("已复制命令：\(displayCommand)", "Copied: \(displayCommand)"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help(word("复制：\(displayCommand)", "Copy: \(displayCommand)"))

                Button(word("卸载", "Uninstall"), role: .destructive) {
                    controller.pendingConfirmItem = item
                }
                .buttonStyle(.bordered)
                .tint(SpaceGuardTheme.alertCoral)
                .controlSize(.small)

            case .moveToTrash:
                Button(word("移入废纸篓", "Trash"), role: .destructive) {
                    controller.pendingConfirmItem = item
                }
                .buttonStyle(.bordered)
                .tint(SpaceGuardTheme.alertCoral)
                .controlSize(.small)

            case let .managedByApp(appPath):
                Button(word("定位 App", "Show App")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appPath)])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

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

    private func word(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
