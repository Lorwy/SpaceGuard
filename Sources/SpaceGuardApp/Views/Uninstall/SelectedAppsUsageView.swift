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
        let generation: UUID
        fileprivate let orderedURLs: [URL]
        private(set) var known: [AppLastUseRow]
        private(set) var unknownPaths: [String]

        struct Details: Equatable {
            let installation: AppLastUseInstallation
            let version: String?
            let hasAnotherCopy: Bool
            var hasCaseDifferentCopy: Bool = false

            func versionText(isEnglish: Bool) -> String {
                version ?? (isEnglish ? "Unknown" : "未知")
            }

            func notice(isEnglish: Bool) -> String? {
                guard hasAnotherCopy else { return nil }
                return isEnglish
                    ? "Another selected copy has this Bundle ID. Ownership of related settings and caches is unverified."
                    : "本次所选中还有同标识副本，相关设置与缓存归属未核实。"
            }

            func caseConflictNotice(isEnglish: Bool) -> String? {
                guard hasCaseDifferentCopy else { return nil }
                return isEnglish
                    ? "Another selected app has a Bundle ID differing only in letter case. Ownership of related settings and caches is unverified."
                    : "本批还有一个大小写不同的标识，相关设置与缓存归属仍未核实。"
            }
        }

        /// 仅接受符合 Apple CFBundleIdentifier 规范的有效 ASCII 标识（A-Z、a-z、0-9、'-'、'.'，非空且无空段）。
        private static func asciiLowercasedBundleID(_ bundleID: String) -> [UInt8]? {
            let bytes = Array(bundleID.utf8)
            guard (1...255).contains(bytes.count), bytes.first != 46, bytes.last != 46 else {
                return nil
            }
            var folded: [UInt8] = []
            folded.reserveCapacity(bytes.count)
            var previousWasDot = false
            for byte in bytes {
                if byte == 46 {
                    if previousWasDot { return nil }
                    previousWasDot = true
                    folded.append(byte)
                } else if (65...90).contains(byte) {
                    previousWasDot = false
                    folded.append(byte + 32)
                } else if (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 {
                    previousWasDot = false
                    folded.append(byte)
                } else {
                    return nil
                }
            }
            return folded
        }

        private var detailsByPath: [Data: Details]

        func details(at path: String) -> Details? { detailsByPath[Data(path.utf8)] }

        /// 折叠值只用于找候选；不改写安装身份，也不把相同对象的别名算作额外副本。
        func copies(at path: String) -> Self? {
            let anchor = Data(path.utf8)
            guard let detail = detailsByPath[anchor],
                  let folded = Self.asciiLowercasedBundleID(detail.installation.installation.bundleID)
            else { return nil }
            var seen = Set([detail.installation.installation])
            var paths = Set([anchor])
            // 已有重复对象的日期都已归为未知。优先保留点击的路径，其余按原展示顺序各取一个。
            for location in known.map(\.path) + unknownPaths {
                let bytes = Data(location.utf8)
                guard let key = detailsByPath[bytes]?.installation.installation,
                      Self.asciiLowercasedBundleID(key.bundleID) == folded,
                      seen.insert(key).inserted else { continue }
                paths.insert(bytes)
            }
            guard paths.count > 1 else { return nil }
            var result = self
            result.known = known.filter { paths.contains(Data($0.path.utf8)) }
            result.unknownPaths = unknownPaths.filter { paths.contains(Data($0.utf8)) }
            result.detailsByPath = detailsByPath.filter { paths.contains($0.key) }
            return result
        }

        init(_ results: [(URL, SelectedAppSpotlightReader.Result?)], now: Date, calendar: Calendar,
             generation: UUID = UUID()) {
            self.generation = generation
            orderedURLs = results.map { $0.0 }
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
                let selfFolded = Self.asciiLowercasedBundleID(result.installation.installation.bundleID)
                let caseConflict = selfFolded.map { folded in
                    trusted.contains { other in
                        !result.sameObject(as: other)
                            && !result.installation.path.utf8.elementsEqual(other.installation.path.utf8)
                            && !result.sameIdentifier(as: other)
                            && Self.asciiLowercasedBundleID(other.installation.installation.bundleID) == folded
                    }
                } ?? false
                details[Data(url.path.utf8)] = Details(
                    installation: result.installation,
                    version: result.version,
                    hasAnotherCopy: another,
                    hasCaseDifferentCopy: caseConflict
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
    private(set) var additionRejected = false
    private(set) var focused: Comparison?

    /// 只传送一行已核实的安装信息。日期仅供展示，不能作为文件身份或卸载许可。
    struct Selection {
        let app: AppLastUseInstallation
        let usage: AppLastUseRow?
    }

    /// 只保存原始选择顺序和本次点击的下标；不保存比较结果、安装身份、日期或读取授权。
    struct ReturnDraft {
        let nonce = UUID()
        fileprivate let urls: [URL]
        fileprivate let index: Int

        @MainActor
        func restore(
            outcome: SingleAppUninstallIntent.Outcome?, verificationFailed: Bool,
            reader: SelectedAppSpotlightReader
        ) -> SelectedAppsUsageController? {
            guard outcome != .unknown else { return nil }
            var selection = urls
            let requiresReselection = verificationFailed || outcome == .notExecuted
            if outcome == .movedToSystemTrash || requiresReselection {
                selection.remove(at: index)
            }
            let result = SelectedAppsUsageController(reader: reader)
            if !selection.isEmpty { result.choose(selection) }
            result.requiresReselection = requiresReselection
            return result
        }
    }

    private(set) var requiresReselection = false

    /// 先核对当前可见范围及原始路径字节，同步消费批次；离开比较页后的回调不能重用。
    func takeSelection(at path: String, generation: UUID) -> (row: Selection, draft: ReturnDraft)? {
        guard current == generation, case .loaded(let comparison) = phase,
              comparison.generation == generation,
              let app = (focused ?? comparison).details(at: path)?.installation,
              app.installation.isValid, app.path.utf8.elementsEqual(path.utf8),
              let index = comparison.orderedURLs.firstIndex(where: { $0.path.utf8.elementsEqual(path.utf8) }) else { return nil }
        let usage = comparison.known.first {
            $0.path.utf8.elementsEqual(path.utf8) && $0.installation == app.installation
        }
        cancel()
        return (Selection(app: app, usage: usage), ReturnDraft(urls: comparison.orderedURLs, index: index))
    }

    func showCopies(at path: String, generation: UUID) {
        guard case .loaded(let comparison) = phase, comparison.generation == generation,
              focused == nil, let copies = comparison.copies(at: path) else { return }
        focused = copies
    }

    func showAll(generation: UUID) {
        guard focused?.generation == generation else { return }
        focused = nil
    }

    @ObservationIgnored private var current: UUID?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private let reader: SelectedAppSpotlightReader

    private let reference: @Sendable () -> (Date, Calendar)

    init(reader: SelectedAppSpotlightReader = .init(),
         reference: @escaping @Sendable () -> (Date, Calendar) = { (.now, .current) }) {
        self.reader = reader
        self.reference = reference
    }

    func choose(_ urls: [URL]) {
        cancel()
        guard let draft = Self.validated(urls, addingTo: []) else {
            phase = .invalid
            return
        }
        phase = .pending(Batch(urls: draft))
    }

    /// 取消追加不替换原清单；失效的面板回调不能修改后来重新选择的批次。
    func appendSelection(_ urls: [URL]?, to batch: Batch) {
        guard case .pending(let draft) = phase, draft.id == batch.id, let urls else { return }
        guard let updated = Self.validated(urls, addingTo: draft.urls) else {
            additionRejected = true
            return
        }
        additionRejected = false
        if updated.count != draft.urls.count { phase = .pending(Batch(urls: updated)) }
    }

    func remove(at index: Int, from batch: Batch) {
        guard case .pending(let draft) = phase, draft.id == batch.id, draft.urls.indices.contains(index) else { return }
        var remaining = draft.urls
        remaining.remove(at: index)
        additionRejected = false
        phase = remaining.isEmpty ? .idle : .pending(Batch(urls: remaining))
    }

    private static func validated(_ urls: [URL], addingTo existing: [URL]) -> [URL]? {
        guard (1...10).contains(urls.count), urls.allSatisfy({ url in
            url.isFileURL && ["", "localhost"].contains(url.host?.lowercased() ?? "")
                && url.pathExtension.lowercased() == "app" && url.path.hasPrefix("/")
                && url.query == nil && url.fragment == nil && url.user == nil && url.port == nil
                && url.path.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return nil }
        // 不解析别名或查询磁盘；仅去除路径字节完全相同的选择。
        var seen = Set<Data>()
        let result = (existing + urls).filter { seen.insert(Data($0.path.utf8)).inserted }
        return result.count <= 10 ? result : nil
    }

    @discardableResult
    func confirm(_ batch: Batch) -> Task<Void, Never>? {
        guard phase == .pending(batch) else { return nil }
        requiresReselection = false
        current = batch.id
        phase = .reading
        let operation = Task { [weak self, reader, reference] in
            guard !Task.isCancelled else { return }
            let job = Task.detached(priority: .userInitiated) {
                let results = batch.urls.map { ($0, reader.read($0)) }
                // 整批读取可能跨越午夜；在最后一次核对后统一确定日期和相对天数的参照。
                let (now, calendar) = reference()
                return Comparison(results, now: now, calendar: calendar, generation: batch.id)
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
        requiresReselection = false
        additionRejected = false
        focused = nil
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
    var openDetails: ((String, UUID) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(controller.phase == .idle ? word("选择 1–10 个本机 App", "Choose 1–10 local apps")
                       : word("重新选择", "Start over")) { pick() }
                    .disabled(panel != nil)
                Button(word("返回单个 App", "Back to one app")) { reset(); close() }
            }
            Text(word("确认后只读取所选 App 的基本信息和对应位置的 Spotlight 打开记录。记录可能来自较早的副本，不代表当前运行状态。",
                      "After confirmation, read only selected app details and Spotlight open dates at those paths. A date may refer to an earlier copy and does not indicate running status."))
                .foregroundStyle(.secondary)
            if controller.requiresReselection {
                Text(word("刚才查看的应用未能核实或卸载，未放回清单。请核对后单独重新选择。",
                          "The previous app could not be verified or uninstalled and was left off the list. Verify it and select it again separately."))
                    .foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch controller.phase {
                    case .idle: EmptyView()
                    case .invalid:
                        Text(word("请重新选择 1–10 个本机 App，本批没有读取。", "Select 1–10 local apps again. Nothing was read."))
                    case .pending(let batch):
                        pendingList(batch)
                            .disabled(panel != nil)
                    case .reading:
                        ProgressView(word("正在读取…", "Reading…"))
                    case .loaded(let original):
                        let comparison = controller.focused ?? original
                        if controller.focused != nil {
                            Button(word("返回全部", "Show all selected apps")) {
                                controller.showAll(generation: original.generation)
                            }
                        }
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
                if let caseNotice = details.caseConflictNotice(isEnglish: english) {
                    Text(verbatim: caseNotice).font(.callout.bold())
                }
            }
            path(location)
            if let openDetails {
                let label = word("核对并查看卸载详情", "Verify and View Uninstall Details")
                Button(label) { openDetails(location, comparison.generation) }
                    .disabled(panel != nil || comparison.details(at: location) == nil)
                    .accessibilityLabel(Text(verbatim: label + " · " + location))
            }
            if controller.focused == nil, comparison.copies(at: location) != nil {
                let title = word("只看这些副本", "Show only these copies")
                Button(title) {
                    controller.showCopies(at: location, generation: comparison.generation)
                }
                .accessibilityLabel(Text(verbatim: title + " · " + location))
            }
        }
    }

    private func pendingList(_ batch: SelectedAppsUsageController.Batch) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(word("已选 \(batch.urls.count)/10 · 相同路径只列一次",
                      "Selected \(batch.urls.count)/10 · Identical paths appear once"))
            ForEach(batch.urls.indices, id: \.self) { index in
                let location = batch.urls[index].path
                HStack {
                    path(location)
                    let remove = word("移除", "Remove")
                    Button(remove) { controller.remove(at: index, from: batch) }
                        .accessibilityLabel(Text(verbatim: remove + " · " + location))
                }
            }
            if controller.additionRejected {
                Text(word("未追加：仅限本机 App，总数最多 10 个。原清单未变。",
                          "Nothing added. Choose local apps only, up to 10 total. Your list is unchanged."))
            }
            Button(word("继续添加 App", "Add more apps")) { pick(addingTo: batch) }
                .disabled(batch.urls.count >= 10)
            Button(word("确认只读比较这些 App", "Confirm read-only comparison")) { controller.confirm(batch) }
        }
    }

    private func path(_ value: String) -> some View {
        Text(verbatim: value).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func pick(addingTo draft: SelectedAppsUsageController.Batch? = nil) {
        guard panel == nil else { return }
        if draft == nil { controller.cancel() }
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
            if let draft {
                controller.appendSelection(response == .OK ? picker.urls : nil, to: draft)
            } else if response == .OK {
                controller.choose(picker.urls)
            }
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
