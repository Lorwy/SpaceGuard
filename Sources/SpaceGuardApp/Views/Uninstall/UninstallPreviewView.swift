import Foundation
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
