import SwiftUI

/// 仅收已知提示语义；原始协议、来源与不透明目标不属于展示输入。
enum CompanionLocalPrompt: Equatable {
    case confirmation(CompanionConsentPurpose)
    case photoHarborNotInstalled
    case photoHarborInstallationUnknown

    init?(installation: CompanionInstallation) {
        switch installation {
        case .installed: return nil
        case .notInstalled: self = .photoHarborNotInstalled
        case .unknown: self = .photoHarborInstallationUnknown
        }
    }

    struct Copy: Equatable {
        let title: String
        let detail: String
        let confirm: String?
        let cancel: String?
    }

    func copy(isEnglish: Bool) -> Copy {
        func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }

        switch self {
        case let .confirmation(.navigateToTab(tab)):
            return Copy(
                title: word("切换到「\(tab.title(isEnglish: false))」页？", "Go to the \(tab.title(isEnglish: true)) page?"),
                detail: word("只切换 SpaceGuard 页面，不读取或更改文件。", "This only changes the SpaceGuard page. It does not read or change files."),
                confirm: word("切换页面", "Go to page"), cancel: word("取消", "Cancel")
            )
        case let .confirmation(.proposeReadOnlyPreview(tab)):
            return Copy(
                title: word("在「\(tab.title(isEnglish: false))」页请求只读查看？", "Request a read-only view on the \(tab.title(isEnglish: true)) page?"),
                detail: word(
                    "只批准这一次只读查看请求，不会删除、更改或发送文件。",
                    "Approve only this read-only request. No files are deleted, changed, or sent."
                ),
                confirm: word("同意只读查看", "Allow read-only view"), cancel: word("取消", "Cancel")
            )
        case .confirmation(.shareSelectedTargetWithPhotoHarbor):
            return Copy(
                title: word("把当前选定目标交给 PhotoHarbor？", "Hand off the selected target to PhotoHarbor?"),
                detail: word(
                    "只同意把当前选定目标交给 PhotoHarbor 进行相似内容查看，不会移动或删除文件。",
                    "Approve only handing the current selection to PhotoHarbor for similarity review. No files are moved or deleted."
                ),
                confirm: word("同意交接", "Allow handoff"), cancel: word("取消", "Cancel")
            )
        case .photoHarborNotInstalled:
            return Copy(
                title: word("未安装 PhotoHarbor", "PhotoHarbor is not installed"),
                detail: word("本次未交接。", "This request was not handed off."),
                confirm: nil, cancel: nil
            )
        case .photoHarborInstallationUnknown:
            return Copy(
                title: word("暂无法确认 PhotoHarbor 是否已安装", "PhotoHarbor installation could not be verified"),
                detail: word("本次未交接。", "This request was not handed off."),
                confirm: nil, cancel: nil
            )
        }
    }
}

struct CompanionLocalPromptView: View {
    enum Response: Equatable { case cancel, confirm }

    let presentation: CompanionLocalPrompt
    let isEnglish: Bool
    let onResponse: (Response) -> Void

    var copy: CompanionLocalPrompt.Copy { presentation.copy(isEnglish: isEnglish) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(copy.title).font(.headline)
            Text(copy.detail).foregroundStyle(.secondary)
            if let cancel = copy.cancel, let confirm = copy.confirm {
                HStack {
                    Spacer()
                    Button(cancel) { respond(.cancel) }
                    Button(confirm) { respond(.confirm) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 只将用户操作回传给宿主；静态反馈不产生操作。
    func respond(_ response: Response) {
        guard case .confirmation = presentation else { return }
        onResponse(response)
    }
}

private extension CompanionSpaceGuardTab {
    func title(isEnglish: Bool) -> String {
        switch self {
        case .overview: isEnglish ? "Overview" : "总览"
        case .radar: isEnglish ? "Space Map" : "空间地图"
        case .growth: isEnglish ? "Growth" : "增长"
        case .clean: isEnglish ? "Cleanup" : "清理"
        case .uninstall: isEnglish ? "Uninstall" : "卸载"
        }
    }
}
