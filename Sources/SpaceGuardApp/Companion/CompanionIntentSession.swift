import Foundation

/// 可交给宿主显示的确认句柄；不暴露协议文字、目标或能被外部输入指定的 ID。
struct CompanionIntentPrompt: Sendable, Equatable {
    let purpose: CompanionConsentPurpose
    fileprivate let id: UUID
}

/// 只能由本次会话消费生成的交接建议；不赋予文件权限、不执行 UI/系统操作。
enum CompanionConfirmedIntent: Sendable, Equatable {
    case navigate(CompanionSpaceGuardTab)
    case preview(CompanionSpaceGuardTab, CompanionTargetReference)
    case handoff(CompanionTargetReference)
}

/// 仅作为未来可信宿主的会话内状态机。一份实例对应一轮宿主会话，失效后应创建新实例。
actor CompanionIntentSession {
    enum RequestOutcome: Sendable, Equatable {
        case needsConfirmation(CompanionIntentPrompt)
        case pendingRequestExists
        case wireRejected(CompanionWireError)
        case unsupportedDirection
        case sessionEnded
        case photoHarborInstallInfo
        case photoHarborInstallationUnknown
    }

    enum ConfirmationOutcome: Sendable, Equatable {
        case intent(CompanionConfirmedIntent)
        case declined
        case expired
        case notCurrent
        case sessionEnded
        case photoHarborInstallInfo
        case photoHarborInstallationUnknown
    }

    private struct Pending {
        let handle: CompanionIntentPrompt
        let request: CompanionRequest
        let policyPrompt: CompanionConsentPrompt
        let deadline: ContinuousClock.Instant
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private var pending: Pending?
    private var isEnded = false

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// 外部协议输入仅能提议 SpaceGuard 动作；`source` 不提供身份或授权。
    func receive(_ wireText: String) -> RequestOutcome {
        guard !isEnded else { return .sessionEnded }
        let route: CompanionRoute
        do {
            route = try CompanionURLCodec.decode(wireText)
        } catch let error as CompanionWireError {
            return .wireRejected(error)
        } catch {
            return .wireRejected(.invalidFormat)
        }
        guard case .openSpaceGuard = route else { return .unsupportedDirection }
        return stage(route, installation: .unknown)
    }

    /// 只接受可信宿主独立的本地目标选择；仍需另一次显式确认，不从外部协议请求形成出站交接。
    func proposePhotoHarborHandoff(
        selectedTarget: CompanionTargetReference, installation: CompanionInstallation = .unknown
    ) -> RequestOutcome {
        stage(.photoHarborSimilarScan(target: selectedTarget), installation: installation)
    }

    /// 只由宿主确认按钮调用；同一 actor 隔离区间内同步消费，不跨 await。
    /// 安装状态仍由未来宿主独立提供；现阶段不探测安装状态。
    func confirm(
        _ prompt: CompanionIntentPrompt, installation: CompanionInstallation = .unknown
    ) -> ConfirmationOutcome {
        consume(prompt, approved: true, installation: installation)
    }

    func decline(_ prompt: CompanionIntentPrompt) -> ConfirmationOutcome {
        consume(prompt, approved: false, installation: .unknown)
    }

    /// 只取消当前提示，不让已被替换或不属于此会话的提示改变新状态。
    @discardableResult
    func cancel(_ prompt: CompanionIntentPrompt) -> Bool {
        guard let current = pending, current.handle == prompt, !isEnded else { return false }
        pending = nil
        return now() < current.deadline
    }

    /// 会话结束不可恢复；不保留旧 ID、过期目标或消费历史。
    func end() {
        isEnded = true
        pending = nil
    }

    private func stage(_ route: CompanionRoute, installation: CompanionInstallation) -> RequestOutcome {
        guard !isEnded else { return .sessionEnded }
        let time = now()
        if let current = pending {
            if time < current.deadline { return .pendingRequestExists }
            pending = nil
        }
        let request = CompanionRequest(id: UUID(), route: route)
        switch CompanionPolicy.decide(request, photoHarbor: installation) {
        case let .awaitingConsent(policyPrompt):
            let handle = CompanionIntentPrompt(purpose: policyPrompt.purpose, id: request.id)
            pending = Pending(handle: handle, request: request, policyPrompt: policyPrompt, deadline: time.advanced(by: .seconds(60)))
            return .needsConfirmation(handle)
        case .photoHarborInstallInfo: return .photoHarborInstallInfo
        case .photoHarborInstallationUnknown: return .photoHarborInstallationUnknown
        default: return .wireRejected(.unsupportedRoute)
        }
    }

    private func consume(
        _ prompt: CompanionIntentPrompt, approved: Bool, installation: CompanionInstallation
    ) -> ConfirmationOutcome {
        guard !isEnded else { return .sessionEnded }
        guard let current = pending, current.handle == prompt else { return .notCurrent }
        pending = nil
        guard now() < current.deadline else { return .expired }
        guard approved else { return .declined }
        switch CompanionPolicy.decide(current.request, photoHarbor: installation, consent: .approved(current.policyPrompt)) {
        case let .navigationIntent(tab): return .intent(.navigate(tab))
        case let .readOnlyPreviewIntent(tab, target): return .intent(.preview(tab, target))
        case let .photoHarborHandoffIntent(target): return .intent(.handoff(target))
        case .photoHarborInstallInfo: return .photoHarborInstallInfo
        case .photoHarborInstallationUnknown: return .photoHarborInstallationUnknown
        default: return .notCurrent
        }
    }
}
