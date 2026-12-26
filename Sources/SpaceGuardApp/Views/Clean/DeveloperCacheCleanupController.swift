import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardScanner

/// 扫描、手选、核对与最终确认是四个独立状态。退出页面撤销未提交的选择。
@MainActor
@Observable
final class DeveloperCacheCleanupController {
    typealias Inventory = XcodeCacheInventory
    enum Phase: Equatable {
        case idle, scanning, busy, unavailable, ready, submitting, retained, moved, unknown
    }

    struct Prompt {
        let proof: Inventory.Evidence
        let manifest: OperationManifest
        let deadline: ContinuousClock.Instant
    }

    private let inventory: Inventory
    private let support: URL?
    private(set) var rows: [Inventory.Row] = []
    private(set) var buildObjectsIncomplete = false
    private(set) var phase = Phase.idle
    private(set) var selection: UUID?
    private(set) var prompt: Prompt?
    private(set) var destination: String?
    private var generation = UUID()
    @ObservationIgnored private var worker: Task<Inventory.ScanOutput?, Never>?

    init(inventory: Inventory = Inventory(), support: URL? = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    ).first) {
        self.inventory = inventory
        self.support = support
    }

    private nonisolated static func xcodeOpen() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dt.Xcode").isEmpty
    }

    func reset() {
        guard phase != .submitting else { return }
        worker?.cancel()
        worker = nil
        generation = UUID()
        rows.removeAll()
        buildObjectsIncomplete = false
        selection = nil
        prompt = nil
        destination = nil
        phase = .idle
    }

    func scan() async {
        guard phase != .submitting, prompt == nil else { return }
        reset()
        guard !Self.xcodeOpen() else { phase = .busy; return }
        let ticket = generation
        phase = .scanning
        let job = Task.detached(priority: .userInitiated) { [inventory] in try? inventory.scanDetailed() }
        worker = job
        let result = await job.value
        guard ticket == generation else { return }
        worker = nil
        guard !Self.xcodeOpen() else { phase = .busy; return }
        guard let result, !Task.isCancelled else { phase = .unavailable; return }
        rows = result.rows
        buildObjectsIncomplete = result.buildObjectsIncomplete
        phase = .ready
    }

    func select(_ id: UUID, checked: Bool) {
        guard phase == .ready, prompt == nil, rows.contains(where: { $0.id == id && $0.evidence != nil })
        else { return }
        selection = checked ? id : nil
    }

    func review(_ id: UUID) {
        guard phase == .ready, selection == id, prompt == nil,
              let proof = rows.first(where: { $0.id == id })?.evidence else { return }
        guard !Self.xcodeOpen() else { reset(); phase = .busy; return }
        prompt = Prompt(proof: proof, manifest: OperationManifest(operationType: .cleanup, items: [proof.item]),
                        deadline: ContinuousClock.now.advanced(by: .seconds(60)))
    }

    func cancel(_ token: UUID) {
        guard prompt?.manifest.id == token else { return }
        selection = nil
        prompt = nil
    }

    func confirm(_ token: UUID) async {
        guard phase == .ready, let request = prompt, request.manifest.id == token else { return }
        reset()
        guard let support, !Self.xcodeOpen(), !Task.isCancelled else { phase = .retained; return }
        phase = .submitting
        let consent = RiskConfirmation(
            manifest: request.manifest, isR1Confirmed: true, isR2ExplicitlyConfirmed: true,
            isR3ExtraConfirmed: true, r3ConfirmationReason: "用户二次核对并确认单项开发缓存移入系统废纸篓",
            r3ConfirmedItemCount: 1
        )
        let result = await XcodeCacheTransaction.execute(
            manifest: request.manifest, confirmation: consent, parent: request.proof.parent,
            deadline: request.deadline, home: inventory.home, support: support
        ) { [inventory] in
            !Self.xcodeOpen() && inventory.unchanged(request.proof)
        }
        switch result {
        case .retained: phase = .retained
        case .unknown: phase = .unknown
        case .moved(let path): destination = path; phase = .moved
        }
    }
}
