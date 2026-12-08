import Foundation

/// 由接入方注入。此模块不探测安装状态，不猜测 Bundle ID。
enum CompanionInstallation: Equatable, Sendable {
    case installed
    case notInstalled
    case unknown
}

/// 接入方为每一次独立请求提供 ID；ID 与授权都不从 URL 读取。
struct CompanionRequest: Equatable, Sendable {
    let id: UUID
    let route: CompanionRoute
}

enum CompanionConsentPurpose: Equatable, Sendable {
    case navigateToTab(CompanionSpaceGuardTab)
    case proposeReadOnlyPreview(CompanionSpaceGuardTab)
    case shareSelectedTargetWithPhotoHarbor
}

/// 提示语义不向 UI 交出目标文字。私有绑定包含本次 ID、动作和精确目标。
struct CompanionConsentPrompt: Equatable, Sendable {
    let purpose: CompanionConsentPurpose
    fileprivate let request: CompanionRequest

    fileprivate init(request: CompanionRequest, purpose: CompanionConsentPurpose) {
        self.request = request
        self.purpose = purpose
    }
}

/// 由应用的显式用户交互提供，不接受格式字段或安装状态替代。
enum CompanionConsent: Equatable, Sendable {
    case pending
    case approved(CompanionConsentPrompt)
    case declined(CompanionConsentPrompt)
}

/// 仅是给未来接入点的决定；不会切换页面、读取目标、发出链接或启动应用。
enum CompanionDecision: Equatable, Sendable {
    case awaitingConsent(CompanionConsentPrompt)
    case declined
    case photoHarborInstallInfo
    case photoHarborInstallationUnknown
    case navigationIntent(CompanionSpaceGuardTab)
    case readOnlyPreviewIntent(CompanionSpaceGuardTab, CompanionTargetReference)
    case photoHarborHandoffIntent(CompanionTargetReference)
}

/// 不变输入得到同一决定。接入方须使用当前唯一请求、实时安装态和真实用户交互，
/// 并在消费一次意图后丢弃该提示；此纯判断不管理应用的路由生命周期。
enum CompanionPolicy {
    static func decide(
        _ request: CompanionRequest,
        photoHarbor: CompanionInstallation = .unknown,
        consent: CompanionConsent = .pending
    ) -> CompanionDecision {
        let prompt: CompanionConsentPrompt
        switch request.route {
        case let .openSpaceGuard(tab, target):
            let purpose: CompanionConsentPurpose = target == nil ? .navigateToTab(tab) : .proposeReadOnlyPreview(tab)
            prompt = CompanionConsentPrompt(request: request, purpose: purpose)
        case .photoHarborSimilarScan:
            switch photoHarbor {
            case .notInstalled: return .photoHarborInstallInfo
            case .unknown: return .photoHarborInstallationUnknown
            case .installed:
                prompt = CompanionConsentPrompt(request: request, purpose: .shareSelectedTargetWithPhotoHarbor)
            }
        }
        // 未明确同意、响应来自另外一次请求，或绑定的动作和目标不同，都不产出可接续的意图。
        if consent == .declined(prompt) { return .declined }
        guard consent == .approved(prompt) else { return .awaitingConsent(prompt) }

        switch request.route {
        case let .openSpaceGuard(tab, target):
            if let target { return .readOnlyPreviewIntent(tab, target) }
            return .navigationIntent(tab)
        case let .photoHarborSimilarScan(target):
            return .photoHarborHandoffIntent(target)
        }
    }
}
