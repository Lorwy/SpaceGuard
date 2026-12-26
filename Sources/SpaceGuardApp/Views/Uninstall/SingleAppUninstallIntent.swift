import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// 一个实例只对应一轮明确的卸载请求。正式单 App 详情通过专用控制器提交，不提供应用内撤销。
/// 主线程同步核对两次观察，在首次挂起前消费确认；注入端缺失时连确认都不发出。
@MainActor
final class SingleAppUninstallIntent {
    /// 仅描述 App 本体；归属未明的附属目录不得借此进入清单。
    enum Eligibility: Sendable {
        case eligible, unknown, shared, protected
    }

    /// 从独立的当前观察取得。原父身份仅供本次核对，不是恢复凭证。
    struct Observation: Equatable, Sendable {
        let installation: AppInstallationKey
        let originalParent: FileIdentity
        let leaf: String
        let target: ConfirmedTargetSnapshot
        let eligibility: Eligibility
    }

    /// 预览记录只标识选中的副本，不提供执行许可。缺当前证据时不能从预览推导。
    struct Input: Equatable, Sendable {
        let selected: SelectedLocalAppPreviewController.Snapshot
        let observation: Observation?
        let manifest: OperationManifest
    }

    /// 句柄不能由预览页、清单标识或调用方单独制造。只允许移入系统废纸篓。
    struct Confirmation: Equatable {
        fileprivate let nonce = UUID()
        fileprivate let input: Input
        fileprivate let issuedAt: ContinuousClock.Instant

        var path: String { input.selected.path }
        var bundleID: String { input.selected.installation.bundleID }
        func warning(isEnglish: Bool) -> String {
            isEnglish
                ? "Move only this app to the system Trash. This is not permanent deletion. SpaceGuard cannot undo it."
                : "仅将这个应用本体移入系统废纸篓，不会永久删除。SpaceGuard 不提供本次卸载的撤销。"
        }
    }

    /// 只有注入端明确证实已移动，才能报告已移入。出错或失联不等同于明确未执行。
    enum Outcome: Equatable, Sendable {
        case notExecuted, movedToSystemTrash, unknown
    }

    enum Phase: Equatable {
        case idle, checking, awaiting(Confirmation), submitting, finished(Outcome)
    }

    typealias Submission = @MainActor (Input) async throws -> Outcome
    private let denylist: HardcodedDenylist
    private let now: @MainActor () -> ContinuousClock.Instant
    private let observe: @MainActor () -> Input?
    private let submitToSystemTrash: Submission?
    private(set) var phase: Phase = .idle

    init(
        denylist: HardcodedDenylist,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        observe: @escaping @MainActor () -> Input?,
        submitToSystemTrash: Submission? = nil
    ) {
        self.denylist = denylist
        self.now = now
        self.observe = observe
        self.submitToSystemTrash = submitToSystemTrash
    }

    /// 第一次点击卸载：仅生成展示用提示。连续申请不会刷新有效期。
    func requestUninstall() -> Confirmation? {
        guard phase == .idle else { return nil }
        phase = .checking
        guard !Task.isCancelled, submitToSystemTrash != nil,
              let input = observe(), accepts(input) else {
            phase = .finished(.notExecuted)
            return nil
        }
        let issuedAt = now()
        guard phase == .checking, !Task.isCancelled else {
            phase = .finished(.notExecuted)
            return nil
        }
        let confirmation = Confirmation(input: input, issuedAt: issuedAt)
        phase = .awaiting(confirmation)
        return confirmation
    }

    /// 只有本次提示上的明确二次确认才可调用。旧回调不改变当前请求。
    func confirmMoveToSystemTrash(_ prompt: Confirmation) async {
        guard case let .awaiting(pending) = phase, pending == prompt else { return }
        phase = .checking
        guard let submitToSystemTrash, !Task.isCancelled, isCurrent(pending),
              let current = observe(), current == pending.input,
              current.selected.path.utf8.elementsEqual(pending.path.utf8),
              current.selected.installation.bundleID.utf8.elementsEqual(pending.bundleID.utf8),
              accepts(current), isCurrent(pending), phase == .checking, !Task.isCancelled else {
            phase = .finished(.notExecuted)
            return
        }
        phase = .submitting
        do {
            let outcome = try await submitToSystemTrash(pending.input)
            phase = .finished(outcome)
        } catch {
            // 已越过提交边界，取消或错误均不能证明没有执行，不自动重试。
            phase = .finished(.unknown)
        }
    }

    func cancel(_ prompt: Confirmation) {
        guard case let .awaiting(pending) = phase, pending == prompt else { return }
        phase = .finished(.notExecuted)
    }

    /// 离页或重选时调用。提交后的真实结果不能被离页改写为未执行。
    func invalidate() {
        switch phase {
        case .idle, .checking, .awaiting: phase = .finished(.notExecuted)
        case .submitting, .finished: break
        }
    }

    private func isCurrent(_ prompt: Confirmation) -> Bool {
        let time = now()
        return time >= prompt.issuedAt && time < prompt.issuedAt.advanced(by: .seconds(60))
    }

    /// 纯内存契约检查，不是文件系统的原子操作保证，也不生成通用删除授权。
    private func accepts(_ input: Input) -> Bool {
        let path = input.selected.path
        let key = input.selected.installation
        let manifest = input.manifest
        guard let observation = input.observation, observation.eligibility == .eligible,
              key.isValid, key == observation.installation,
              key.bundleID.utf8.elementsEqual(observation.installation.bundleID.utf8),
              observation.originalParent.volumeID == key.volumeID,
              observation.originalParent.fileID != 0, observation.originalParent.fileID != key.fileID,
              path.hasPrefix("/"), let normalized = denylist.normalizePath(path),
              normalized.utf8.elementsEqual(path.utf8),
              let leaf = path.split(separator: "/").last, leaf.count > 4, leaf.lowercased().hasSuffix(".app"),
              leaf.utf8.elementsEqual(observation.leaf.utf8),
              observation.target.resolvedPath?.utf8.elementsEqual(path.utf8) == true,
              manifest.operationType == .uninstall, manifest.items.count == 1, let item = manifest.items.first,
              item.canonicalPath.utf8.elementsEqual(path.utf8), item.fileType == .directory,
              item.identity.volumeID == key.volumeID, item.identity.fileID == key.fileID,
              item.riskLevel == .r3 else { return false }

        do {
            try manifest.preflightValidate(denylist: denylist)
            try manifest.verifyExecutionPreconditions(
                forItemID: item.id, snapshot: observation.target, denylist: denylist
            )
            return true
        } catch {
            return false
        }
    }
}
