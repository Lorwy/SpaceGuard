import AppKit
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// 目录守护与真实卷扫描共享正式目的地，菜单定位仍返回当前目录。
struct VolumeScanHost: View {
    let monitor: SelectedDirectoryMonitor
    let checker: FDAChecker
    let english: Bool
    @State private var directory: Bool

    init(monitor: SelectedDirectoryMonitor, checker: FDAChecker, english: Bool) {
        self.monitor = monitor
        self.checker = checker
        self.english = english
        _directory = State(initialValue: monitor.phase != .idle)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $directory) {
                Text(english ? "Disk usage" : "磁盘占用").tag(false)
                Text(english ? "Folder monitor" : "指定目录守护").tag(true)
            }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 18)
            if directory {
                SelectedDirectoryMonitorView(monitor: monitor, english: english)
            } else {
                VolumeScanView(checker: checker, english: english)
            }
        }
        .onChange(of: monitor.revealRequest) { _, _ in directory = true }
    }
}

@MainActor @Observable
final class VolumeScanModel {
    enum Failure { case denied, invalidRoot, changed, unavailable, cancelled }
    struct Output: Sendable {
        let report: VolumeScanReport
        let byLevel: [[Int]]

        init(_ report: VolumeScanReport) throws {
            self.report = report
            var levels = [[Int]](repeating: [], count: report.depth + 1)
            for (index, row) in report.rows.enumerated() where index > 0 {
                if Task.isCancelled { throw SpaceGuardError.cancelled }
                let depth = 1 + row.relativePath.utf8.count(where: { $0 == 47 })
                levels[depth].append(index)
            }
            for level in levels.indices {
                levels[level].sort {
                    let a = report.rows[$0], b = report.rows[$1]
                    if a.observedBytes != b.observedBytes { return a.observedBytes > b.observedBytes }
                    return a.relativePath.utf8.lexicographicallyPrecedes(b.relativePath.utf8)
                }
            }
            byLevel = levels
        }
    }

    private(set) var target: VolumeScanTarget?
    private(set) var visited = 0
    private(set) var output: Output?
    private(set) var failure: Failure?
    private(set) var busy = false
    private var generation = UUID()
    private var task: Task<Void, Never>?

    /// 只接受已选定卷根；不将普通目录或卸载后残留的同名挂载目录当卷。
    func choose(_ url: URL) {
        cancel()
        output = nil
        failure = nil
        target = nil
        do { target = try VolumeScanTarget.select(url) }
        catch { record(error) }
    }

    func clearOutput() { output = nil; failure = nil }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        if busy { failure = .cancelled }
        busy = false
    }

    private func record(_ error: Error) {
        switch error as? SpaceGuardError {
        case .permissionDenied: failure = .denied
        case .invalidPath: failure = .invalidRoot
        case .toctouMismatch: failure = .changed
        case .cancelled: failure = .cancelled
        default: failure = .unavailable
        }
    }

    func start(depth: Int, completion: (@MainActor (Output?) -> Void)? = nil) {
        guard !busy, let target else { return }
        let token = UUID()
        generation = token
        visited = 0
        failure = nil
        output = nil
        busy = true
        task = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { [weak self] in
                try Output(VolumeScan.capture(target, depth: depth) { [weak self] count in
                    Task { @MainActor [weak self] in
                        if let self, self.busy, self.generation == token { self.visited = count }
                    }
                })
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, self.generation == token else { return }
            self.busy = false
            self.task = nil
            switch result {
            case .success(let value):
                self.output = value
                self.visited = value.report.visited
            case .failure(let error): self.record(error)
            }
            completion?(self.output)
        }
    }
}

struct VolumeScanView: View {
    let checker: FDAChecker
    let english: Bool
    @Environment(VolumeGrowthSession.self) private var session: VolumeGrowthSession?
    @State var model = VolumeScanModel()
    @State private var depth = 5
    @State private var changes = true
    @State private var drill: Drill?

    private struct Drill: Identifiable {
        let id = UUID()
        let target: VolumeScanTarget
        let row: VolumeScanRow
        let rows: [VolumeScanRow]
    }

    private var active: VolumeScanModel { session?.model ?? model }

    private func choose(_ url: URL) {
        if let session { session.choose(url) } else { model.choose(url) }
    }
    @State private var level = 1
    @State private var panel: NSOpenPanel?

    private func label(_ zh: String, _ en: String) -> String { english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label("磁盘空间用在哪里？", "What takes up space?")).font(.title2.bold())
            Text(label("只读所选本地卷的元数据。启动盘仅统计数据卷，不含只读系统卷。深层占用归入最后一层，不读取文件内容。",
                       "Local metadata only. Startup disk counts the Data volume, not read-only system files. Deeper usage rolls up at the chosen level. No file contents."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(label("启动盘 · 数据卷", "Startup · Data")) {
                    choose(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
                }
                Button(label("选择其他卷根…", "Choose volume root…")) { selectVolume() }
                Spacer()
                Stepper(label("统计到第 \(depth) 层", "Detail depth: \(depth)"), value: $depth, in: VolumeScan.depths)
                    .fixedSize()
            }.disabled(active.busy || panel != nil || session?.running == true)
            if let target = active.target {
                Text(target.rootPath).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                if active.busy {
                    ProgressView().controlSize(.small)
                    Text(label("已检查 \(active.visited) 项", "\(active.visited) entries checked"))
                    Button(label("取消", "Cancel")) {
                        if let session, session.running { session.stop() } else { active.cancel() }
                    }
                } else {
                    if let session {
                        Button(session.running ? label("立即复扫", "Rescan") : label("开始守护", "Start monitoring")) {
                            checker.refresh()
                            level = 1
                            changes = true
                            if session.running { session.manual() } else {
                                session.depth = depth
                                session.start()
                            }
                        }.buttonStyle(.borderedProminent)
                            .disabled(active.target == nil || panel != nil || session.paused || session.writing)
                    }
                    if session?.running != true {
                        Button(label("单次扫描", "Scan once")) {
                            checker.refresh()
                            level = 1
                            if let session { session.scanOnce(depth: depth) } else { active.start(depth: depth) }
                        }.disabled(active.target == nil || panel != nil)
                    }
                }
                Spacer()
                Button(label("完全磁盘访问权限设置…", "Full Disk Access settings…")) {
                    checker.openSystemSettings()
                }
            }
            Text(label("可先扫描能访问的范围。需要更多覆盖时，在系统设置中允许 SpaceGuard，按系统提示重开后重新扫描。授权不等于所有目录都能读取。",
                       "Scan accessible locations now. For more coverage, allow SpaceGuard in Settings, reopen if prompted, then rescan. Some locations may still be unavailable."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let failure = active.failure { Text(message(failure)).foregroundStyle(.orange) }
            if let session { VolumeGrowthView(session: session, english: english, changes: $changes) }
            if changes, let summary = session?.summary, summary.compared {
                VolumeChangeList(summary: summary, english: english, output: active.output) { row, report in
                    open(row, report)
                }
            } else if let output = active.output { results(output) }
            else { Spacer(minLength: 0) }
        }
        .padding(18)
        .onAppear { if let session { depth = session.depth } }
        .sheet(item: $drill) { item in
            VolumeDrillView(target: item.target, row: item.row, rows: item.rows, english: english)
        }
        .onDisappear {
            panel?.cancel(nil)
            panel = nil
            if session?.running != true { active.cancel() }
        }
    }

    private func open(_ row: VolumeScanRow, _ report: VolumeScanReport) {
        guard let target = active.target, row.kind == .directory, target.rootIdentity == report.rootIdentity,
              target.volumeUUID == report.volumeUUID, target.rootPath.utf8.elementsEqual(report.rootPath.utf8) else { return }
        drill = Drill(target: target, row: row, rows: report.rows)
    }

    private func results(_ output: VolumeScanModel.Output) -> some View {
        let report = output.report
        let root = report.rows.first
        let gaps = VolumeScanBoundary.allCases.compactMap { kind in
            report.boundaries[kind].map { "\(boundary(kind)) \($0)" }
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(root?.allocatedBytes == nil ? label("覆盖不完整 · 已观测", "Partial · observed") : label("范围内文件占用", "File usage in scope"))
                Text(root?.allocatedBytes == nil && root?.observedBytes == 0
                     ? label("未知", "Unknown") : size(root?.observedBytes ?? 0)).bold()
                Spacer()
                Picker(label("查看层级", "Level"), selection: $level) {
                    ForEach(1...report.depth, id: \.self) { Text("\($0)").tag($0) }
                }.frame(maxWidth: 155)
            }
            Text(label("已扫 \(report.visited) 项 · 快照深度 \(report.depth) · 硬链接只计一次，不同层级不能累加。",
                       "\(report.visited) entries · Depth \(report.depth) · Hard links counted once. Do not sum across levels."))
                .font(.caption)
            if !gaps.isEmpty { Text(gaps.joined(separator: " · ")).font(.caption).foregroundStyle(.orange) }
            let indices = output.byLevel.indices.contains(level) ? output.byLevel[level] : []
            if indices.isEmpty {
                Text(label("此层没有已记录的条目", "No recorded entries at this level"))
                Spacer()
            } else {
                List(indices, id: \.self) { index in
                    let row = report.rows[index]
                    HStack {
                        Image(systemName: row.kind == .directory ? "folder" : "doc")
                        Text(verbatim: row.relativePath).lineLimit(1).truncationMode(.middle).help(row.relativePath)
                        Spacer()
                        if row.kind == .directory {
                            Button(label("下钻", "Explore")) { open(row, report) }.buttonStyle(.borderless)
                        }
                        if row.allocatedBytes == nil { Text(label("部分", "Partial")).foregroundStyle(.orange) }
                        Text(row.allocatedBytes == nil && row.observedBytes == 0
                             ? label("未知", "Unknown") : size(row.observedBytes)).monospacedDigit()
                    }
                }
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func message(_ failure: VolumeScanModel.Failure) -> String {
        switch failure {
        case .denied: label("无法访问卷根，请检查系统权限后重选。", "Root access denied. Check permissions and reselect.")
        case .invalidRoot: label("请选择本地磁盘的根目录。", "Select the root of a local volume.")
        case .changed: label("卷已变化，请重新选择。", "Volume changed. Please reselect.")
        case .unavailable: label("卷不可用，请检查连接后重试。", "Volume unavailable. Check the connection.")
        case .cancelled: label("已取消，未生成快照。", "Cancelled. No snapshot produced.")
        }
    }

    private func boundary(_ item: VolumeScanBoundary) -> String {
        switch item {
        case .denied: label("权限受限", "Denied")
        case .offline: label("云占位", "Cloud placeholder")
        case .otherVolume: label("其他卷", "Other volume")
        case .link: label("跳过链接", "Links skipped")
        case .special: label("特殊文件", "Special")
        case .history: label("已排除历史库", "History excluded")
        case .changed: label("扫描时已变更", "Changed during scan")
        case .io: label("无法读取", "Unreadable")
        case .budget: label("超出统计限制", "Scan limit")
        }
    }

    private func selectVolume() {
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.resolvesAliases = false
        chooser.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        chooser.prompt = label("选择卷根", "Choose volume root")
        panel = chooser
        chooser.begin { response in
            guard panel === chooser else { return }
            panel = nil
            if response == .OK, let url = chooser.url { choose(url) }
        }
    }
}
