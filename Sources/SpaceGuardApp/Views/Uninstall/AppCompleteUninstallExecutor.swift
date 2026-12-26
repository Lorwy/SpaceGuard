import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller

/// 单条彻底卸载执行结果（移入系统废纸篓，不提供应用内撤销）。
struct AppUninstallItemResult: Identifiable, Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case movedToTrash(trashPath: String)
        case skipped(reason: String)
        case failed(reason: String)
    }

    let id: String
    let path: String
    let displayName: String
    let isAppBundle: Bool
    let expectedBytes: Int64?
    let outcome: Outcome

    var succeeded: Bool {
        if case .movedToTrash = outcome { return true }
        return false
    }
}

/// 一次完整卸载执行汇总报告。
struct AppUninstallExecutionReport: Sendable, Equatable {
    let appName: String
    let appBundleID: String
    let appPath: String
    let itemResults: [AppUninstallItemResult]
    let finishedAt: Date

    var movedCount: Int { itemResults.filter(\.succeeded).count }

    var failedOrSkippedResults: [AppUninstallItemResult] {
        itemResults.filter { !$0.succeeded }
    }

    var appBundleMoved: Bool {
        itemResults.first(where: \.isAppBundle)?.succeeded ?? false
    }

    var estimatedCleanedBytes: Int64 {
        itemResults.reduce(0) { partial, item in
            guard item.succeeded, let bytes = item.expectedBytes, bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(bytes)
            return overflow ? Int64.max : next
        }
    }
}

/// 依赖注入式的系统废纸篓搬移适配器协议（生产默认走 `FileManager.default.trashItem`，单测可注入临时目录搬移）。
protocol AppTrashMoving: Sendable {
    func moveToTrash(at url: URL) throws -> URL
}

struct SystemAppTrashMover: AppTrashMoving, Sendable {
    func moveToTrash(at url: URL) throws -> URL {
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        if let resultURL = destination as URL? {
            return resultURL
        }
        return url
    }
}

/// SpaceGuard 1.0 直接批量彻底卸载执行器：
/// - 支持先优雅退出正在运行的目标应用（不强杀）；
/// - 移入废纸篓前逐项复核 `lstat` 物理身份、非符号链接、非云占位与 `HardcodedDenylist`；
/// - 先移入应用本体，再逐条清理所有用户勾选的缓存、配置、容器与支持文件（单项失败不阻断其余项，无需应用内撤销）。
struct AppCompleteUninstallExecutor: Sendable {
    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving
    let currentBundleID: String?
    let currentBundlePath: String?

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover(),
        currentBundleID: String? = Bundle.main.bundleIdentifier,
        currentBundlePath: String? = Bundle.main.bundleURL.path
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
        self.currentBundleID = currentBundleID
        self.currentBundlePath = currentBundlePath
    }

    /// 优雅请求退出指定 Bundle ID 的运行中应用，最多等待 `timeout` 秒。
    @MainActor
    static func terminateRunningApp(bundleID: String, timeout: Duration = .seconds(5)) async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if running.isEmpty { return true }
        for app in running where !app.isTerminated {
            _ = app.terminate()
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
                return true
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// 执行一次批量彻底卸载（应用本体 + 已勾选的全部关联缓存/数据项）。
    func execute(
        scanResult: AppUninstallScanResult,
        selectedArtifactIDs: Set<String>,
        isEnglish: Bool = false
    ) -> AppUninstallExecutionReport {
        var results: [AppUninstallItemResult] = []
        let loweredID = scanResult.appBundleID.lowercased()

        // 1. 强保护：绝不允许卸载系统应用或当前正在运行的 SpaceGuard 自身副本（允许清理其他路径上的旧版副本）
        let isSameCurrentAppPath: Bool = {
            guard let currentBundlePath, currentBundlePath.lowercased().hasSuffix(".app") else {
                return currentBundleID != nil && currentBundleID == scanResult.appBundleID
            }
            if currentBundlePath == scanResult.appPath { return true }
            if let curReal = Darwin.realpath(currentBundlePath, nil),
               let targetReal = Darwin.realpath(scanResult.appPath, nil) {
                defer { free(curReal); free(targetReal) }
                return String(cString: curReal) == String(cString: targetReal)
            }
            return false
        }()
        if loweredID.hasPrefix("com.apple.") || isSameCurrentAppPath {
            results.append(
                AppUninstallItemResult(
                    id: scanResult.appPath,
                    path: scanResult.appPath,
                    displayName: scanResult.appName,
                    isAppBundle: true,
                    expectedBytes: scanResult.appAllocatedBytes,
                    outcome: .skipped(
                        reason: isEnglish
                            ? "Protected system app or currently running app cannot be uninstalled"
                            : "受保护的系统应用或当前应用不可卸载"
                    )
                )
            )
            return AppUninstallExecutionReport(
                appName: scanResult.appName,
                appBundleID: scanResult.appBundleID,
                appPath: scanResult.appPath,
                itemResults: results,
                finishedAt: Date()
            )
        }

        // 2. 先校验并移入应用本体 `.app`
        let appResult = trashSingleItem(
            path: scanResult.appPath,
            displayName: "\(scanResult.appName).app",
            expectedIdentity: scanResult.appIdentity,
            expectDirectory: true,
            isAppBundle: true,
            expectedBytes: scanResult.appAllocatedBytes,
            isEnglish: isEnglish
        )
        results.append(appResult)

        // 3. 逐条清理用户勾选且允许选择的全部关联缓存/配置/容器
        let selectedItems = scanResult.artifacts.filter {
            $0.isSelectable && selectedArtifactIDs.contains($0.id)
        }
        for artifact in selectedItems {
            if Task.isCancelled { break }
            let itemResult = trashSingleItem(
                path: artifact.path,
                displayName: artifact.displayName,
                expectedIdentity: artifact.identity,
                expectDirectory: artifact.isDirectory,
                isAppBundle: false,
                expectedBytes: artifact.allocatedBytes,
                isEnglish: isEnglish
            )
            results.append(itemResult)
        }

        return AppUninstallExecutionReport(
            appName: scanResult.appName,
            appBundleID: scanResult.appBundleID,
            appPath: scanResult.appPath,
            itemResults: results,
            finishedAt: Date()
        )
    }

    private func trashSingleItem(
        path: String,
        displayName: String,
        expectedIdentity: FileIdentity,
        expectDirectory: Bool,
        isAppBundle: Bool,
        expectedBytes: Int64?,
        isEnglish: Bool
    ) -> AppUninstallItemResult {
        guard let normalized = denylist.normalizePath(path) else {
            return AppUninstallItemResult(
                id: path,
                path: path,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "Invalid path format; blocked" : "路径格式非法，已拒绝移除")
            )
        }

        if let denied = denylist.match(path: normalized, isDirectory: expectDirectory) {
            let reason = denied.localizedReason(isEnglish: isEnglish)
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "Protected: \(reason)" : "命中保护红线：\(reason)")
            )
        }

        // 执行前 lstat TOCTOU 复核：不跟随符号链接、确认身份一致且非云占位
        var info = stat()
        guard Darwin.lstat(normalized, &info) == 0 else {
            let code = errno
            let reason: String
            if code == ENOENT {
                reason = isEnglish ? "Target no longer exists" : "目标已不存在，无需移除"
            } else {
                reason = isEnglish ? "Unable to read metadata (errno \(code))" : "无法读取目标元数据（errno \(code)）"
            }
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: reason)
            )
        }

        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "Target became a symlink; blocked" : "目标已变为符号链接，已阻断移除")
            )
        }

        let expectedType: mode_t = expectDirectory ? S_IFDIR : S_IFREG
        guard fileType == expectedType else {
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "Target file type changed; blocked" : "目标文件类型已变化，已阻断移除")
            )
        }

        guard (info.st_flags & UInt32(SF_DATALESS)) == 0 else {
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "Target is a cloud placeholder; blocked" : "目标为云端占位文件，已阻断移除")
            )
        }

        let liveIdentity = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
            fileID: UInt64(info.st_ino)
        )
        guard liveIdentity == expectedIdentity else {
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .skipped(reason: isEnglish ? "File identity changed (TOCTOU); skipped" : "文件身份已变更（TOCTOU），已跳过")
            )
        }

        let url = URL(fileURLWithPath: normalized, isDirectory: expectDirectory)
        do {
            let destination = try trashMover.moveToTrash(at: url)
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .movedToTrash(trashPath: destination.path)
            )
        } catch {
            let nsError = error as NSError
            let reason: String
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteNoPermissionError {
                reason = isEnglish
                    ? "Permission denied (administrator privileges or manual removal in Finder may be required)"
                    : "权限不足（可能需要管理员权限或在访达中手动删除）"
            } else {
                reason = error.localizedDescription
            }
            return AppUninstallItemResult(
                id: normalized,
                path: normalized,
                displayName: displayName,
                isAppBundle: isAppBundle,
                expectedBytes: expectedBytes,
                outcome: .failed(reason: reason)
            )
        }
    }
}

/// 1.0 软件卸载页面的完整会话控制器：负责异步深度扫描关联缓存/数据、管理勾选集合与直接执行彻底卸载。
@MainActor
@Observable
final class AppCompleteUninstallSession {
    enum Phase: Equatable {
        case idle
        case scanning(appPath: String)
        case ready
        case confirming
        case quittingApp
        case uninstalling
        case finished
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var scanResult: AppUninstallScanResult?
    private(set) var isCalculatingSizes: Bool = false
    var selectedArtifactIDs: Set<String> = []
    private(set) var report: AppUninstallExecutionReport?
    private(set) var quitFailedMessage: String?

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var sizingTask: Task<Void, Never>?

    let scanner: AppUninstallArtifactScanner
    let executor: AppCompleteUninstallExecutor

    init(
        scanner: AppUninstallArtifactScanner = AppUninstallArtifactScanner(),
        executor: AppCompleteUninstallExecutor = AppCompleteUninstallExecutor()
    ) {
        self.scanner = scanner
        self.executor = executor
    }

    var isBusy: Bool {
        switch phase {
        case .scanning, .quittingApp, .uninstalling:
            return true
        default:
            return false
        }
    }

    /// 两阶段深度扫描：
    /// 1) 毫秒级快速枚举全部关联缓存/配置/容器路径并立即呈现勾选清单；
    /// 2) 后台 4 路并发使用 `getattrlistbulk` 计算本体与各目录物理占用并平滑回填 UI。
    func inspect(
        item: InstalledAppListItem,
        allItems: [InstalledAppListItem]
    ) {
        let token = UUID()
        generation = token
        activeTask?.cancel()
        sizingTask?.cancel()
        sizingTask = nil
        scanResult = nil
        isCalculatingSizes = false
        selectedArtifactIDs = []
        report = nil
        quitFailedMessage = nil
        phase = .scanning(appPath: item.entry.path)

        let scanner = self.scanner
        let appPath = item.entry.path
        let appIdentity = FileIdentity(
            volumeID: item.entry.installation.volumeID,
            fileID: item.entry.installation.fileID
        )
        let bundleID = item.entry.info.bundleID
        let appName = item.entry.info.name
        let others: [(path: String, bundleID: String, identity: FileIdentity)] = allItems.map {
            (
                path: $0.entry.path,
                bundleID: $0.entry.info.bundleID,
                identity: FileIdentity(
                    volumeID: $0.entry.installation.volumeID,
                    fileID: $0.entry.installation.fileID
                )
            )
        }

        activeTask = Task { [weak self] in
            // 阶段 1：仅枚举路径（不阻塞在递归数万文件的体积统计上）
            let fastWorker = Task.detached(priority: .userInitiated) {
                defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                return autoreleasepool {
                    scanner.scan(
                        appPath: appPath,
                        appIdentity: appIdentity,
                        bundleID: bundleID,
                        appName: appName,
                        executableName: nil,
                        otherInstalledApps: others,
                        includeSizes: false
                    )
                }
            }
            let fastResult = await withTaskCancellationHandler {
                await fastWorker.value
            } onCancel: {
                fastWorker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanResult = fastResult
            self.selectedArtifactIDs = fastResult.defaultSelectedArtifactIDs
            self.phase = .ready
            self.activeTask = nil

            // 阶段 2：并发使用 getattrlistbulk 计算本体及所有尚未计算体积的关联目录
            let pendingArtifactPaths = fastResult.artifacts
                .filter { $0.allocatedBytes == nil }
                .map { (id: $0.id, path: $0.path) }
            self.isCalculatingSizes = true

            self.sizingTask = Task { [weak self] in
                let sizeWorker = Task.detached(priority: .background) { () -> (Int64?, [String: Int64?]) in
                    defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                    return await withTaskGroup(of: (String, Int64?).self) { group in
                        let appKey = "__APP_BUNDLE__"
                        var queue: [(String, String)] = [(appKey, appPath)]
                        queue.append(contentsOf: pendingArtifactPaths)

                        var nextIndex = 0
                        let concurrency = min(2, queue.count)
                        func enqueueNext() {
                            guard nextIndex < queue.count, !Task.isCancelled else { return }
                            let pair = queue[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                guard !Task.isCancelled else { return (pair.0, nil) }
                                let bytes = LocalPhysicalSizeCalculator.allocatedBytes(atPath: pair.1)
                                return (pair.0, bytes)
                            }
                        }

                        for _ in 0..<concurrency {
                            enqueueNext()
                        }

                        var appBytes: Int64?
                        var map: [String: Int64?] = [:]
                        map.reserveCapacity(pendingArtifactPaths.count)
                        while let (key, bytes) = await group.next() {
                            enqueueNext()
                            if key == appKey {
                                appBytes = bytes
                            } else {
                                map[key] = bytes
                            }
                        }
                        return (appBytes, map)
                    }
                }
                let (appBytes, artifactSizes) = await withTaskCancellationHandler {
                    await sizeWorker.value
                } onCancel: {
                    sizeWorker.cancel()
                }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if let current = self.scanResult {
                    self.scanResult = current.updatingSizes(
                        appAllocatedBytes: appBytes,
                        artifactSizes: artifactSizes
                    )
                }
                self.isCalculatingSizes = false
                self.sizingTask = nil
            }
        }
    }

    /// 切换单条关联缓存/数据勾选态。
    func setSelected(_ artifactID: String, isSelected: Bool) {
        guard phase == .ready,
              let artifact = scanResult?.artifacts.first(where: { $0.id == artifactID }),
              artifact.isSelectable else {
            return
        }
        if isSelected {
            selectedArtifactIDs.insert(artifactID)
        } else {
            selectedArtifactIDs.remove(artifactID)
        }
    }

    /// 整组全选或取消勾选。
    func setCategorySelected(_ category: AppUninstallArtifactCategory, isSelected: Bool) {
        guard phase == .ready, let result = scanResult else { return }
        let selectableIDs = result.artifacts
            .filter { $0.category == category && $0.isSelectable }
            .map(\.id)
        if isSelected {
            selectedArtifactIDs.formUnion(selectableIDs)
        } else {
            selectedArtifactIDs.subtract(selectableIDs)
        }
    }

    /// 全选或取消全部可安全清理的关联项。
    func setAllSelectable(_ isSelected: Bool) {
        guard phase == .ready, let result = scanResult else { return }
        selectedArtifactIDs = isSelected ? result.defaultSelectedArtifactIDs : []
    }

    func requestConfirmation() {
        guard phase == .ready, scanResult != nil else { return }
        quitFailedMessage = nil
        phase = .confirming
    }

    func cancelConfirmation() {
        guard phase == .confirming else { return }
        phase = .ready
    }

    /// 确认执行彻底卸载：若应用正在运行先优雅退出，再直接批量移入废纸篓。
    func confirmAndUninstall(isRunning: Bool, isEnglish: Bool = false) {
        guard phase == .confirming, let result = scanResult else { return }
        let token = UUID()
        generation = token
        quitFailedMessage = nil
        let selectedIDs = selectedArtifactIDs
        let executor = self.executor

        activeTask = Task { [weak self] in
            guard let self else { return }
            if isRunning {
                self.phase = .quittingApp
                let terminated = await AppCompleteUninstallExecutor.terminateRunningApp(
                    bundleID: result.appBundleID,
                    timeout: .seconds(5)
                )
                guard self.generation == token, !Task.isCancelled else { return }
                if !terminated {
                    self.quitFailedMessage = isEnglish
                        ? "Failed to quit the app automatically. Please close it manually and try again."
                        : "应用未能自动退出，请先手动关闭该应用后再重试卸载。"
                    self.phase = .ready
                    self.activeTask = nil
                    return
                }
            }

            self.phase = .uninstalling
            let worker = Task.detached(priority: .userInitiated) {
                executor.execute(scanResult: result, selectedArtifactIDs: selectedIDs, isEnglish: isEnglish)
            }
            let executionReport = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard self.generation == token else { return }
            self.report = executionReport
            self.phase = .finished
            self.activeTask = nil
        }
    }

    func reset() {
        generation = UUID()
        activeTask?.cancel()
        activeTask = nil
        sizingTask?.cancel()
        sizingTask = nil
        scanResult = nil
        isCalculatingSizes = false
        selectedArtifactIDs = []
        report = nil
        quitFailedMessage = nil
        phase = .idle
    }

    var selectableArtifactsCount: Int {
        scanResult?.artifacts.filter(\.isSelectable).count ?? 0
    }

    var selectedArtifactsCount: Int {
        guard let scanResult else { return 0 }
        return scanResult.artifacts.filter { $0.isSelectable && selectedArtifactIDs.contains($0.id) }.count
    }

    var estimatedTotalSelectedBytes: Int64 {
        scanResult?.totalSelectedBytes(selectedArtifactIDs: selectedArtifactIDs) ?? 0
    }
}

