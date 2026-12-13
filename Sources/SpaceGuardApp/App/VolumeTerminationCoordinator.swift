import AppKit

/// 主窗口和菜单共用这一份状态；关窗口不等于退出应用。
@MainActor
final class VolumeTerminationDelegate: NSObject, NSApplicationDelegate {
    let shellState: AppShellState

    override convenience init() {
        self.init(shellState: AppShellState())
    }

    init(shellState: AppShellState) {
        self.shellState = shellState
        super.init()
    }

    private let coordinator = VolumeTerminationCoordinator()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let session = shellState.volumeGrowth
        return coordinator.begin(stop: session.stop, close: session.closeHistory) { _ in
            // 这里的 true 仅允许终止，不承诺数据完整；下次冷读仍独立验证磁盘状态。
            sender.reply(toApplicationShouldTerminate: true)
        }
    }
}

/// 主线程只做状态切换；数据库在自己的 actor 上按顺序完成已进入的事务和关闭。
@MainActor
final class VolumeTerminationCoordinator {
    enum Outcome { case finished, failed, timedOut }

    private var started = false
    private var completion: ((Outcome) -> Void)?
    private var timeout: Task<Void, Never>?

    func begin(
        limit: Duration = .seconds(4),
        stop: () -> Void,
        close: @escaping @MainActor () async throws -> Void,
        reply: @escaping @MainActor (Outcome) -> Void
    ) -> NSApplication.TerminateReply {
        guard !started else { return completion == nil ? .terminateNow : .terminateLater }
        started = true
        completion = reply
        // 先使扫描代次失效，取消尚未提交的工作；已停止的会话也可能仍持有数据库。
        stop()
        // 不能用等待所有子任务结束的任务组：关闭若不响应取消，超时仍须放行退出。
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.finish(.timedOut)
        }
        Task { [weak self] in
            do {
                try await close()
                self?.finish(.finished)
            } catch {
                self?.finish(.failed)
            }
        }
        return .terminateLater
    }

    private func finish(_ result: Outcome) {
        guard let reply = completion else { return }
        completion = nil
        timeout?.cancel()
        timeout = nil
        reply(result)
    }
}
