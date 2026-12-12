import AppKit
import Observation
import SpaceGuardUninstaller
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class SelectedAppsUsageController {
    struct Batch: Equatable {
        fileprivate let id = UUID()
        let urls: [URL]
    }

    struct Comparison: Equatable {
        let known: [AppLastUseRow]
        let unknownPaths: [String]

        init(_ results: [(URL, SelectedAppSpotlightReader.Result?)], now: Date, calendar: Calendar) {
            var apps: [AppLastUseInstallation] = []
            var evidence: [AppLastUseEvidence] = []
            var unknown: [String] = []
            for (url, result) in results {
                // 同一对象以多个位置出现时不跨位置合并或借用日期。
                guard let result, results.count(where: {
                    $0.1?.installation.installation == result.installation.installation
                }) == 1 else {
                    unknown.append(url.path)
                    continue
                }
                apps.append(result.installation)
                evidence.append(.init(installation: result.installation.installation,
                                      kind: result.date.map(AppLastUseEvidence.Kind.lastOpened) ?? .unavailable))
            }
            let directory = AppLastUsePresenter.build(installations: apps, evidences: evidence, now: now, calendar: calendar)
            known = directory.recordedOldestFirst
            unknownPaths = unknown + directory.unknown.map(\.path)
        }
    }

    enum Phase: Equatable { case idle, invalid, pending(Batch), reading, loaded(Comparison) }

    private(set) var phase = Phase.idle
    @ObservationIgnored private var current: UUID?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private let reader: SelectedAppSpotlightReader

    init(reader: SelectedAppSpotlightReader = .init()) { self.reader = reader }

    func choose(_ urls: [URL]) {
        cancel()
        guard (1...10).contains(urls.count), urls.allSatisfy({ url in
            url.isFileURL && ["", "localhost"].contains(url.host?.lowercased() ?? "")
                && url.pathExtension.lowercased() == "app" && url.path.hasPrefix("/")
                && url.query == nil && url.fragment == nil && url.user == nil && url.port == nil
                && url.path.rangeOfCharacter(from: .controlCharacters) == nil
        }) else {
            phase = .invalid
            return
        }
        phase = .pending(Batch(urls: urls))
    }

    @discardableResult
    func confirm(_ batch: Batch) -> Task<Void, Never>? {
        guard phase == .pending(batch) else { return nil }
        current = batch.id
        phase = .reading
        let operation = Task { [weak self, reader] in
            guard !Task.isCancelled else { return }
            let job = Task.detached(priority: .userInitiated) {
                let now = Date.now
                let results = batch.urls.map { ($0, reader.read($0)) }
                return Comparison(results, now: now, calendar: .current)
            }
            let comparison = await withTaskCancellationHandler {
                await job.value
            } onCancel: { job.cancel() }
            guard let self, !Task.isCancelled, current == batch.id else { return }
            phase = .loaded(comparison)
            worker = nil
        }
        worker = operation
        return operation
    }

    func cancel() {
        current = nil
        worker?.cancel()
        worker = nil
        phase = .idle
    }
}

struct SelectedAppsUsageView: View {
    @Environment(\.locale) private var locale
    @State private var panel: NSOpenPanel?
    let controller: SelectedAppsUsageController
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(word("选择 1–10 个本机 App", "Choose 1–10 local apps"), action: pick)
                    .disabled(panel != nil)
                Button(word("返回单个 App", "Back to one app")) { reset(); close() }
            }
            Text(word("确认后只读取所选 App 的基本信息和对应位置的 Spotlight 打开记录。记录可能来自较早的副本，不代表当前运行状态。",
                      "After confirmation, read only selected app details and Spotlight open dates at those paths. A date may refer to an earlier copy and does not indicate running status."))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch controller.phase {
                    case .idle: EmptyView()
                    case .invalid:
                        Text(word("请重新选择 1–10 个本机 App，本批没有读取。", "Select 1–10 local apps again. Nothing was read."))
                    case .pending(let batch):
                        paths(batch.urls.map(\.path))
                        Button(word("确认只读比较这些 App", "Confirm read-only comparison")) { controller.confirm(batch) }
                    case .reading:
                        ProgressView(word("正在读取…", "Reading…"))
                    case .loaded(let comparison):
                        if !comparison.known.isEmpty {
                            Text(word("系统在该位置上次记录打开 · 最早在前", "Last system-recorded open at this location · Oldest first")).bold()
                            ForEach(comparison.known) { row in
                                Text(verbatim: row.displayName).font(.headline)
                                if let days = row.elapsedDays, let date = row.formattedDate {
                                    Text(verbatim: word(days == 0 ? "今天" : "\(days) 天前",
                                                        days == 0 ? "Today" : "\(days)d ago") + " · " + date)
                                }
                                path(row.path)
                            }
                        }
                        if !comparison.unknownPaths.isEmpty {
                            Text(word("未知 · 记录缺失或无法核实", "Unknown · Missing or unverified records")).bold()
                            paths(comparison.unknownPaths)
                        }
                    }
                    if controller.phase != .idle {
                        Button(word("取消并清空", "Cancel and clear"), action: reset)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .onDisappear(perform: reset)
    }

    private func paths(_ values: [String]) -> some View {
        ForEach(values.indices, id: \.self) { index in path(values[index]) }
    }

    private func path(_ value: String) -> some View {
        Text(verbatim: value).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func pick() {
        guard panel == nil else { return }
        controller.cancel()
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.resolvesAliases = false
        picker.treatsFilePackagesAsDirectories = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.allowsMultipleSelection = true
        panel = picker
        picker.begin { response in
            guard picker === panel else { return }
            panel = nil
            if response == .OK { controller.choose(picker.urls) }
        }
    }

    private func reset() {
        let active = panel
        panel = nil
        active?.cancel(nil)
        controller.cancel()
    }

    private func word(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "en" ? en : zh
    }
}
