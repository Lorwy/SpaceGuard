import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import SpaceGuardUninstaller
import SwiftUI

/// 仅渲染调用方提供的归属证据。未接入应用发现，也不派发任何文件操作。
enum UninstallPreviewSnapshot: Equatable {
    case unavailable
    case example([Application])
    case unverified([Application])

    struct Application: Identifiable, Equatable {
        let id: UUID
        let name: String
        let bundleID: String
        /// nil 是未观测；空数组也不能证明不存在残留。
        let candidates: [Candidate]?
        var version: String? = nil
    }

    struct Candidate: Equatable {
        let kind: CandidateTargetKind
        let assessment: TargetOwnershipAssessment
    }

    struct Group: Identifiable {
        let kind: CandidateTargetKind
        let candidates: [Candidate]
        var id: CandidateTargetKind { kind }
    }

    enum AssessmentState: Equatable {
        case protected, shared, incomplete, unverified, reportedExclusive
    }

    var applications: [Application] {
        let provided: [Application]
        switch self {
        case .unavailable: return []
        case let .example(apps), let .unverified(apps): provided = apps
        }
        // 同一个检视标记不能代表多个安装，拒绝冲突而不是随便选一份证据。
        let appearances = provided.reduce(into: [UUID: Int]()) { $0[$1.id, default: 0] += 1 }
        return provided.filter { appearances[$0.id] == 1 }
    }

    func application(id: UUID?) -> Application? {
        guard let id else { return nil }
        return applications.first { $0.id == id }
    }

    func message(isEnglish: Bool) -> String {
        switch self {
        case .unavailable:
            isEnglish ? "No app observations are available." : "没有可用的应用观测。"
        case .example:
            isEnglish ? "Example only. These are not your installed apps." : "仅供演示，不是这台电脑已安装的应用。"
        case .unverified:
            isEnglish ? "Provided observations are unverified and may be incomplete." : "所提供的观测未经核实，可能不完整。"
        }
    }

    static func groups(for application: Application) -> [Group] {
        let order: [CandidateTargetKind] = [
            .applicationSupport, .caches, .preferences, .sandboxContainer, .groupContainer,
            .launchAgent, .privilegedHelper, .receiptOwnedFile, .other
        ]
        let grouped = Dictionary(grouping: application.candidates ?? [], by: \.kind)
        return order.compactMap { kind in grouped[kind].map { Group(kind: kind, candidates: $0) } }
    }

    static func state(for assessment: TargetOwnershipAssessment) -> AssessmentState {
        if assessment.conflictState == .denylistProtected || assessment.ownershipClassification == .protected {
            return .protected
        }
        if assessment.conflictState != .none || assessment.ownershipClassification == .shared {
            return .shared
        }
        if assessment.hasEvidenceGap || assessment.ownershipClassification == .uncertainDueToCoverageGap {
            return .incomplete
        }
        if assessment.ownershipClassification == .exclusive { return .reportedExclusive }
        return .unverified
    }

    static func label(for state: AssessmentState, isEnglish: Bool) -> String {
        switch state {
        case .protected: isEnglish ? "Protected" : "受保护"
        case .shared: isEnglish ? "Shared conflict" : "共享冲突"
        case .incomplete: isEnglish ? "Evidence incomplete" : "证据不完整"
        case .unverified: isEnglish ? "Ownership unverified" : "归属未经核验"
        case .reportedExclusive: isEnglish ? "Reported exclusive ownership" : "来源报告为独占归属"
        }
    }

    static func label(for kind: CandidateTargetKind, isEnglish: Bool) -> String {
        switch kind {
        case .applicationSupport: isEnglish ? "Application support" : "应用支持"
        case .caches: isEnglish ? "Caches" : "缓存"
        case .preferences: isEnglish ? "Preferences" : "偏好设置"
        case .sandboxContainer: isEnglish ? "App containers" : "应用容器"
        case .groupContainer: isEnglish ? "Shared containers" : "共享容器"
        case .launchAgent: isEnglish ? "Startup items" : "启动项"
        case .privilegedHelper: isEnglish ? "Privileged helpers" : "特权助手"
        case .receiptOwnedFile: isEnglish ? "Files named in receipts" : "安装收据记录的文件"
        case .other: isEnglish ? "Other observations" : "其他观测"
        }
    }
}

struct UninstallPreviewView: View {
    let snapshot: UninstallPreviewSnapshot
    @Environment(\.locale) private var locale
    @State private var selectedID: UUID?

    private var isEnglish: Bool { locale.language.languageCode?.identifier == "en" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(word("软件卸载证据预览", "Uninstall evidence preview")).font(.title2.bold())
                Text(verbatim: snapshot.message(isEnglish: isEnglish)).foregroundStyle(.secondary)
                Text(word("只查看归属证据，不选择或执行清理。", "Review ownership evidence only. Nothing can be selected for cleanup."))
                    .foregroundStyle(.secondary)
                if !snapshot.applications.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 24) {
                            appPicker.frame(minWidth: 220, idealWidth: 240, maxWidth: 280, alignment: .topLeading)
                            evidence.frame(minWidth: 350, maxWidth: .infinity, alignment: .topLeading)
                        }
                        VStack(alignment: .leading, spacing: 18) {
                            appPicker
                            Divider()
                            evidence
                        }
                    }
                } else {
                    Text(word("没有可检视的应用记录；无法由此判断是否有残留。",
                              "No app record to inspect. This does not establish whether leftovers exist."))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: snapshot) { _, new in
            if new.application(id: selectedID) == nil { selectedID = nil }
        }
    }

    private var appPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("应用（仅供检视）", "Apps to inspect")).font(.headline)
            ForEach(snapshot.applications) { application in
                Button {
                    selectedID = application.id
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: application.name)
                        Text(verbatim: application.bundleID).font(.caption).foregroundStyle(.secondary)
                        if let version = application.version {
                            Text(verbatim: word("版本：", "Version: ") + version).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityAddTraits(selectedID == application.id ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var evidence: some View {
        if let application = snapshot.application(id: selectedID) {
            let groups = UninstallPreviewSnapshot.groups(for: application)
            if groups.isEmpty {
                Text(word("没有可用的文件观测，不能据此认定没有残留。",
                          "No file observations are available. This is not evidence of no leftovers."))
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(groups) { group in
                        Text(verbatim: UninstallPreviewSnapshot.label(for: group.kind, isEnglish: isEnglish))
                            .font(.headline)
                        ForEach(group.candidates.indices, id: \.self) { index in
                            candidateRow(group.candidates[index].assessment)
                        }
                    }
                }
                .id(application.id)
            }
        } else {
            Text(word("请选择应用查看其文件证据。", "Choose an app to inspect its file evidence."))
                .foregroundStyle(.secondary)
        }
    }

    private func candidateRow(_ assessment: TargetOwnershipAssessment) -> some View {
        let state = UninstallPreviewSnapshot.state(for: assessment)
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: assessment.targetPath)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Text(verbatim: UninstallPreviewSnapshot.label(for: state, isEnglish: isEnglish))
                .font(.caption.bold())
            if assessment.hasEvidenceGap && state != .incomplete {
                Text(word("另有观测缺口。", "Observation gaps also remain."))
                    .font(.caption)
            }
            if assessment.reasons.isEmpty {
                Text(word("来源未提供原因。", "The source did not provide reasons."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(assessment.reasons.indices, id: \.self) { index in
                    Text(verbatim: assessment.reasons[index]).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}

@MainActor @Observable
final class SelectedLocalAppPreviewController {
    enum Phase: Equatable {
        case idle, awaitingConfirmation(URL), reading, loaded(UUID, SelectedLocalAppInfo), unavailable
    }

    /// 确认时展示的路径和当次选择代次；不代表已核实的文件身份。
    struct Confirmation: Equatable {
        let url: URL
        fileprivate let generation: UUID

        var path: String { url.path }
    }

    /// 已确认读取时的副本，不跟踪之后的磁盘变化。普通显示信息本身不能构造此快照。
    struct Snapshot: Equatable {
        let generation: UUID
        let path: String
        let installation: AppInstallationKey
    }

    private(set) var phase: Phase = .idle
    private(set) var snapshot: Snapshot?
    private(set) var automatic: SelectedAppAutomaticPreview?
    private var returnDraft: SelectedAppsUsageController.ReturnDraft?
    var returnToken: UUID? { returnDraft?.nonce }
    private(set) var compared: SelectedAppsUsageController.Selection?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private let read: @Sendable (URL) async throws -> (SelectedLocalAppInfo, AppInstallationKey?)

    init(read: (@Sendable (URL) async throws -> SelectedLocalAppInfo)? = nil) {
        self.read = { url in
            if let read { return (try await read(url), nil) }
            let operation = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try PosixScopedSignalRoot.observeSelectedLocalApp(at: url)
            }
            let result = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
            return (result.info, result.installation)
        }
    }

    /// 注入完整观察；快照和代次仍只能由现有确认流程产生。
    init(observe: @escaping @Sendable (URL) async throws -> (SelectedLocalAppInfo, AppInstallationKey)) {
        self.read = { url in
            let (info, key) = try await observe(url)
            return (info, key)
        }
    }

    var appInfo: SelectedLocalAppInfo? {
        guard case let .loaded(_, info) = phase else { return nil }
        return info
    }

    /// 只展示本代读取时绑定到安装副本的路径；不把选择器输入当成核验结果。
    var confirmedLocation: String? {
        guard case let .loaded(id, info) = phase, id == generation,
              let snapshot, snapshot.generation == id, snapshot.installation.isValid,
              snapshot.installation.bundleID.utf8.elementsEqual(info.bundleID.utf8) else { return nil }
        return snapshot.path
    }

    var pendingConfirmation: Confirmation? {
        guard case let .awaitingConfirmation(url) = phase else { return nil }
        return Confirmation(url: url, generation: generation)
    }

    /// 正式选择器的“选择”即允许预览；残留页仍只暂存选择，等待单独确认。
    @discardableResult
    func pickerCompleted(
        _ url: URL?, embedded: Bool,
        preview: @escaping SelectedAppAutomaticPreview.Reader = SelectedAppAutomaticPreview.read
    ) -> Task<Void, Never>? {
        choose(url)
        guard !embedded, let confirmation = pendingConfirmation else { return nil }
        return confirm(confirmation, expected: nil, preview: preview)
    }

    func choose(_ url: URL?) {
        cancel()
        guard let url else { return }
        guard url.isFileURL, url.pathExtension.lowercased() == "app" else {
            phase = .unavailable
            return
        }
        phase = .awaitingConfirmation(url)
    }

    @discardableResult
    func confirm() -> Task<Void, Never>? {
        guard let pendingConfirmation else { return nil }
        return confirm(pendingConfirmation)
    }

    @discardableResult
    func confirm(_ confirmation: Confirmation) -> Task<Void, Never>? {
        confirm(confirmation, expected: nil)
    }

    /// 列表项点击进入详情：强制绑定列表观测时的原始安装键与原始路径字节，在读取 Spotlight 与探测缓存之前即核对实际身份；
    /// 若身份/路径/Bundle ID 不一致则立即失败为 `.unavailable` 并清空快照。
    @discardableResult
    func selectFromCatalog(
        _ installation: AppLastUseInstallation,
        preview: SelectedAppAutomaticPreview.Reader? = nil
    ) -> Task<Void, Never>? {
        guard installation.installation.isValid else {
            cancel()
            phase = .unavailable
            return nil
        }
        let url = URL(fileURLWithPath: installation.path, isDirectory: true)
        choose(url)
        guard let confirmation = pendingConfirmation else { return nil }
        let expected = SelectedAppsUsageController.Selection(app: installation, usage: nil)
        let reader: SelectedAppAutomaticPreview.Reader = preview ?? { url in
            try await SelectedAppAutomaticPreview.read(url, expected: installation.installation)
        }
        return confirm(confirmation, expected: expected, preview: reader)
    }

    /// 比较页的“核对并查看”只允许重新读取这个副本。进入详情后仍需两次独立的卸载操作。
    func openComparisonDetail(
        from comparison: SelectedAppsUsageController, path: String, generation: UUID
    ) -> Task<Void, Never>? {
        guard phase == .idle, let (row, draft) = comparison.takeSelection(at: path, generation: generation) else {
            return nil
        }
        let url = URL(fileURLWithPath: row.app.path, isDirectory: true)
        choose(url)
        guard let pendingConfirmation else { return nil }
        guard let operation = confirm(pendingConfirmation, expected: row) else { return nil }
        returnDraft = draft
        return operation
    }

    /// 只消费当前详情会话的路径。旧回调不能销毁新详情，也不能跨过仍在等待的卸载确认。
    func returnToComparison(
        token: UUID, uninstall: SingleAppUninstallController, reader: SelectedAppSpotlightReader = .init()
    ) -> SelectedAppsUsageController? {
        guard let draft = returnDraft, draft.nonce == token,
              !uninstall.isSubmitting, uninstall.prompt == nil,
              let pending = draft.restore(outcome: uninstall.outcome, verificationFailed: phase == .unavailable, reader: reader)
        else { return nil }
        uninstall.invalidate()
        cancel()
        return pending
    }

    func discardReturnDraft() {
        returnDraft = nil
    }

    private func confirm(
        _ confirmation: Confirmation, expected: SelectedAppsUsageController.Selection?,
        preview: SelectedAppAutomaticPreview.Reader? = nil
    ) -> Task<Void, Never>? {
        // UI 传入显示时的确认；即使重新选的是相同路径，旧代次也没有效力。
        guard pendingConfirmation == confirmation else { return nil }
        let url = confirmation.url
        let captured = confirmation.generation
        phase = .reading
        let operation = Task { [weak self, read] in
            guard !Task.isCancelled else { return }
            do {
                let details = try await preview?(url)
                let info: SelectedLocalAppInfo
                let installation: AppInstallationKey?
                if let details {
                    guard details.usage.path.utf8.elementsEqual(confirmation.path.utf8),
                          details.usage.installation.isValid,
                          details.usage.installation.bundleID.utf8.elementsEqual(details.info.bundleID.utf8)
                    else { throw CocoaError(.fileReadUnknown) }
                    (info, installation) = (details.info, details.usage.installation)
                } else {
                    (info, installation) = try await read(url)
                }
                guard let self, self.generation == captured, !Task.isCancelled else { return }
                if let expected {
                    let key = expected.app.installation
                    guard let installation, key == installation,
                          key.bundleID.utf8.elementsEqual(installation.bundleID.utf8),
                          key.bundleID.utf8.elementsEqual(info.bundleID.utf8),
                          expected.app.path.utf8.elementsEqual(confirmation.path.utf8) else {
                        self.phase = .unavailable
                        self.worker = nil
                        return
                    }
                    self.compared = expected
                }
                self.automatic = details
                self.snapshot = installation.map { Snapshot(generation: captured, path: confirmation.path, installation: $0) }
                self.phase = .loaded(captured, info)
                self.worker = nil
            } catch {
                guard let self, self.generation == captured, !Task.isCancelled else { return }
                self.phase = .unavailable
                self.worker = nil
            }
        }
        worker = operation
        return operation
    }

    func cancel() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        snapshot = nil
        discardReturnDraft()
        automatic = nil
        compared = nil
        phase = .idle
    }
}

/// 单个 App 的包内元数据，不是签名、安装身份或归属证据。
struct SelectedLocalAppPreviewReport {
    let info: SelectedLocalAppInfo
    let isEnglish: Bool

    var title: String { isEnglish ? "App information read from Info.plist" : "从 Info.plist 读取的应用信息" }
    var nameLabel: String { isEnglish ? "Name" : "名称" }
    var versionLabel: String { isEnglish ? "Version" : "版本" }
    var version: String { info.version ?? (isEnglish ? "Not available" : "未提供") }
    var signatureStatus: String { isEnglish ? "Signature not verified." : "签名未核验。" }
    var ownershipStatus: String {
        isEnglish
            ? "No other files were checked. File ownership and leftovers are unknown."
            : "未检查其他文件，无法判断文件归属或是否有残留。"
    }
}

struct SelectedLocalAppPreviewPage: View {
    @Environment(\.locale) private var locale
    @State private var controller: SelectedLocalAppPreviewController
    @State private var panel: NSOpenPanel?

    @State private var uninstall = SingleAppUninstallController()
    @State private var comparison: SelectedAppsUsageController?
    private let embedded: Bool
    private let appSelectionWillChange: () -> Void

    init(
        controller: SelectedLocalAppPreviewController = SelectedLocalAppPreviewController(),
        embedded: Bool = false,
        initialComparison: SelectedAppsUsageController? = nil,
        appSelectionWillChange: @escaping () -> Void = {}
    ) {
        _controller = State(initialValue: controller)
        _comparison = State(initialValue: initialComparison)
        self.embedded = embedded
        self.appSelectionWillChange = appSelectionWillChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !embedded, let comparison {
                SelectedAppsUsageView(controller: comparison, close: {
                    guard self.comparison === comparison else { return }
                    self.comparison = nil
                }, openDetails: { path, generation in
                    guard self.comparison === comparison, !uninstall.isSubmitting,
                          controller.openComparisonDetail(from: comparison, path: path, generation: generation) != nil
                    else { return }
                    self.comparison = nil
                })
            } else {
                singleAppPage
            }
        }
        .onDisappear {
            comparison?.cancel()
            comparison = nil
        }
    }

    private var singleAppPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                HStack {
                    Button(word("选择一个本机 App", "Choose one local app"), action: pickApp)
                        .disabled(panel != nil || uninstall.isSubmitting)
                    if !embedded {
                        if let token = controller.returnToken, uninstall.outcome != .unknown {
                            Button(word("返回比较清单", "Back to selected apps")) {
                                guard comparison == nil, panel == nil,
                                      let pending = controller.returnToComparison(token: token, uninstall: uninstall)
                                else { return }
                                comparison = pending
                            }
                            .disabled(panel != nil || uninstall.isSubmitting || uninstall.prompt != nil)
                        } else {
                            Button(word("比较所选 App", "Compare selected apps")) {
                                guard !uninstall.isSubmitting, panel == nil, controller.returnToken == nil else { return }
                                uninstall.invalidate()
                                controller.cancel()
                                comparison = SelectedAppsUsageController()
                            }
                            .disabled(panel != nil || uninstall.isSubmitting)
                        }
                    }
                    if case .reading = controller.phase { ProgressView().controlSize(.small) }
                }
                if embedded {
                    Text(word("仅在再次确认后读取这个包的应用名称、Bundle ID 和版本。不会核验签名、归属或执行卸载。",
                          "After confirmation, read only this bundle’s name, Bundle ID and version. No signature or ownership verification and no uninstall."))
                        .foregroundStyle(.secondary)
                } else {
                    Text(word("选择后自动读取应用信息、系统打开记录，检查用户缓存中与 Bundle ID 同名的目录。卸载仅移除应用本体。",
                              "Selecting an app checks its details, last recorded open and matching user cache folder. Uninstall removes only the app."))
                        .foregroundStyle(.secondary)
                }
                if embedded, let confirmation = controller.pendingConfirmation {
                    Text(word("所选 App 位置", "Selected app location")).font(.caption.bold())
                    Text(verbatim: confirmation.path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    HStack {
                        Button(word("确认只读应用信息", "Confirm read-only app info")) {
                            controller.confirm(confirmation)
                        }
                        Button(word("取消", "Cancel"), action: controller.cancel)
                    }
                } else if case .reading = controller.phase {
                    Button(word("取消读取", "Cancel reading"), action: controller.cancel)
                } else if case .unavailable = controller.phase {
                    Text(word("无法核实所选包的本地范围或读取必要信息。", "Could not verify the local bundle or read its required info."))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            if let info = controller.appInfo {
                let report = SelectedLocalAppPreviewReport(
                    info: info, isEnglish: locale.language.languageCode?.identifier == "en"
                )
                if embedded {
                    reportView(report).padding(.horizontal, 16)
                } else {
                    ScrollView { reportView(report).padding(.horizontal, 16) }
                }
            }
            if !embedded { Spacer(minLength: 0) }
        }
        .padding(.top, 16)
        .onChange(of: uninstall.outcome) { _, result in
            if result == .unknown, uninstall.outcome == .unknown { controller.discardReturnDraft() }
        }
        .onDisappear {
            uninstall.invalidate()
            let active = panel
            panel = nil
            active?.cancel(nil)
            controller.cancel()
        }
    }

    private func reportView(_ report: SelectedLocalAppPreviewReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: report.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            LabeledContent(report.nameLabel) { Text(verbatim: report.info.name).textSelection(.enabled) }
            LabeledContent("Bundle ID") { Text(verbatim: report.info.bundleID).textSelection(.enabled) }
            LabeledContent(report.versionLabel) { Text(verbatim: report.version).textSelection(.enabled) }
            if let path = controller.confirmedLocation {
                Text(word("已确认位置（上次读取）", "Confirmed location (last read)")).font(.caption.bold())
                Text(verbatim: path)
                    .font(.callout.monospaced())
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                Text(word("位置未知", "Location unknown")).foregroundStyle(.secondary)
            }
            Text(verbatim: report.signatureStatus)
                .foregroundStyle(.secondary)
            if !embedded {
                if let compared = controller.compared {
                    Text(verbatim: compared.usage?.label(isEnglish: report.isEnglish)
                         ?? word("系统上次记录打开 · 未知", "System last recorded open · Unknown"))
                    Text(word("仅为比较时该位置的系统记录，可能来自较早的副本。",
                              "This record was captured at comparison time and may refer to an earlier copy at this location."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let automatic = controller.automatic {
                    SelectedAppAutomaticDetails(preview: automatic, isEnglish: report.isEnglish)
                } else {
                    Text(verbatim: report.ownershipStatus).foregroundStyle(.secondary)
                }
                uninstallControls
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var uninstallControls: some View {
        Divider()
        if uninstall.isSubmitting {
            ProgressView(word("正在卸载…", "Uninstalling…"))
        } else if let result = uninstall.outcome {
            switch result {
            case .movedToSystemTrash:
                Text(word("应用已移入系统废纸篓，缓存、设置和用户数据均保留。",
                          "App moved to Trash. Caches, preferences and user data were kept."))
            case .notExecuted:
                Text(word("未卸载。请退出应用，确认它是“应用程序”目录下你有权限移除的非系统应用，再重新选择。",
                          "Not uninstalled. Quit the app and reselect a removable, non-system app in Applications."))
            case .unknown:
                Text(word("无法确认卸载结果，已停止。请核实原位置和系统废纸篓，不要重复执行。",
                          "Uninstall result unknown. Check the original location and Trash. Do not retry."))
                    .foregroundStyle(.orange)
            }
        } else if let prompt = uninstall.prompt {
            Text(word("确认卸载这 1 个应用？", "Uninstall this one app?")).font(.headline)
            Text(verbatim: prompt.path).font(.body.monospaced()).textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: prompt.bundleID).textSelection(.enabled)
            Text(verbatim: prompt.warning(isEnglish: locale.language.languageCode?.identifier == "en"))
            Text(word("保留缓存、设置和用户数据。确认在 60 秒内有效。",
                      "Caches, preferences and user data are kept. Confirm within 60 seconds."))
            HStack {
                Button(word("取消", "Cancel")) { uninstall.cancel(prompt) }.keyboardShortcut(.cancelAction)
                Button(word("确认移入废纸篓", "Confirm Move to Trash"), role: .destructive) {
                    uninstall.confirm(prompt)
                }
            }
        } else {
            Button(word("卸载这个应用…", "Uninstall This App…"), role: .destructive) {
                uninstall.request(controller)
            }.disabled(controller.confirmedLocation == nil)
        }
    }

    private func pickApp() {
        guard panel == nil, !uninstall.isSubmitting else { return }
        uninstall.invalidate()
        appSelectionWillChange()
        controller.cancel()
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.treatsFilePackagesAsDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = word("选择", "Select")
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            controller.pickerCompleted(response == .OK ? picker.url : nil, embedded: embedded)
        }
    }

    private func word(_ chinese: String, _ english: String) -> String {
        locale.language.languageCode?.identifier == "en" ? english : chinese
    }
}
