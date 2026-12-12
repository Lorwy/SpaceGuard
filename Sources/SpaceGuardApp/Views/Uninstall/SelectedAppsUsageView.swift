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

        struct Details: Equatable {
            let installation: AppLastUseInstallation
            let version: String?
            let hasAnotherCopy: Bool

            func versionText(isEnglish: Bool) -> String {
                version ?? (isEnglish ? "Unknown" : "未知")
            }

            func notice(isEnglish: Bool) -> String? {
                guard hasAnotherCopy else { return nil }
                return isEnglish
                    ? "Another selected copy has this Bundle ID. Ownership of related settings and caches is unverified."
                    : "本次所选中还有同标识副本，相关设置与缓存归属未核实。"
            }
        }

        private let detailsByPath: [Data: Details]

        func details(at path: String) -> Details? { detailsByPath[Data(path.utf8)] }

        init(_ results: [(URL, SelectedAppSpotlightReader.Result?)], now: Date, calendar: Calendar) {
            var apps: [AppLastUseInstallation] = []
            var evidence: [AppLastUseEvidence] = []
            var unknown: [String] = []
            var details: [Data: Details] = [:]
            // 同一路径重复出现时不将一行的有效信息移给另一行；同一对象标识冲突也不参与判断。
            let observations = results.compactMap { $0.1 }
            let trusted = results.compactMap { url, result -> SelectedAppSpotlightReader.Result? in
                guard let result, result.installation.installation.isValid,
                      result.installation.path.utf8.elementsEqual(url.path.utf8),
                      results.count(where: { $0.0.path.utf8.elementsEqual(url.path.utf8) }) == 1,
                      !observations.contains(where: { result.sameObject(as: $0) && !result.sameIdentifier(as: $0) })
                else { return nil }
                return result
            }
            for (url, _) in results {
                guard let result = trusted.first(where: { $0.installation.path.utf8.elementsEqual(url.path.utf8) }) else {
                    unknown.append(url.path)
                    continue
                }
                let another = trusted.contains { !result.sameObject(as: $0) && result.sameIdentifier(as: $0) }
                details[Data(url.path.utf8)] = Details(
                    installation: result.installation, version: result.version, hasAnotherCopy: another
                )
                // 同一对象以多个位置出现时保留各位置的基本信息，但不跨位置合并或借用日期。
                guard observations.count(where: { result.sameObject(as: $0) }) == 1 else {
                    unknown.append(url.path)
                    continue
                }
                apps.append(result.installation)
                evidence.append(.init(installation: result.installation.installation,
                                      kind: result.date.map(AppLastUseEvidence.Kind.lastOpened) ?? .unavailable))
            }
            let directory = AppLastUsePresenter.build(installations: apps, evidences: evidence, now: now, calendar: calendar)
            detailsByPath = details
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
                                appDetails(comparison, at: row.path)
                                if let days = row.elapsedDays, let date = row.formattedDate {
                                    Text(verbatim: word(days == 0 ? "今天" : "\(days) 天前",
                                                        days == 0 ? "Today" : "\(days)d ago") + " · " + date)
                                }
                            }
                        }
                        if !comparison.unknownPaths.isEmpty {
                            Text(word("未知 · 记录缺失或无法核实", "Unknown · Missing or unverified records")).bold()
                            ForEach(comparison.unknownPaths.indices, id: \.self) { index in
                                appDetails(comparison, at: comparison.unknownPaths[index])
                            }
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

    private func appDetails(_ comparison: SelectedAppsUsageController.Comparison, at location: String) -> some View {
        let english = locale.language.languageCode?.identifier == "en"
        return VStack(alignment: .leading, spacing: 4) {
            if let details = comparison.details(at: location) {
                Text(verbatim: details.installation.displayName).font(.headline)
                Text(verbatim: word("版本：", "Version: ") + details.versionText(isEnglish: english))
                Text(verbatim: "Bundle ID: " + details.installation.installation.bundleID).textSelection(.enabled)
                if let notice = details.notice(isEnglish: english) {
                    Text(verbatim: notice).font(.callout.bold())
                }
            }
            path(location)
        }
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
