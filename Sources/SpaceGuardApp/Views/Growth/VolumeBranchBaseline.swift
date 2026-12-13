import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// 仅会话内的同一条身份链。没有从外部传入复查目录或复用旧页面作为基线的入口。
struct VolumeBranchBaseline: Sendable {
    enum Evidence: Equatable, Sendable {
        case appeared(Int64)
        case net(Int64)

        func text(english: Bool) -> String {
            switch self {
            case .appeared(let n):
                return (english ? "Newly visible: " : "新出现：") + n.formatted() + " B"
            case .net(let n):
                return (n > 0 ? "+" : "") + n.formatted() + " B"
            }
        }
    }

    struct Comparison: Sendable {
        let page: VolumeDrill.Page
        let finished: Date
        let net: Int64
        let changes: [Data: Evidence]
        let absent: [VolumeScanRow]
    }

    private struct Sample: Sendable {
        let page: VolumeDrill.Page
        let start: Date
        let finish: Date
        let total: Int64

        init(_ route: VolumeDrill) throws {
            try Task.checkCancellation()
            start = Date()
            page = try route.read()
            finish = Date()
            guard page.complete, start <= finish else { throw unavailable }
            var amount: Int64 = 0
            for child in page.children {
                try Task.checkCancellation()
                guard let bytes = child.allocatedBytes, bytes >= 0 else { throw unavailable }
                let (sum, overflow) = amount.addingReportingOverflow(bytes)
                guard !overflow else { throw unavailable }
                amount = sum
            }
            total = amount
        }
    }

    private static var unavailable: SpaceGuardError {
        .toctouMismatch(path: "", reason: "Branch scope or coverage changed")
    }

    private let first: Sample
    var page: VolumeDrill.Page { first.page }
    var finished: Date { first.finish }

    init(route: VolumeDrill) throws {
        first = try Sample(route)
    }

    /// 每次都从明确开启时的首笔比较。首层目录已包含后代分配块，不再加总深层行。
    func compare() throws -> Comparison {
        let later = try Sample(first.page.route)
        guard later.start >= first.finish, later.finish > first.finish,
              later.page.boundaries == first.page.boundaries else { throw Self.unavailable }
        let (changes, absent) = try Self.compareRows(first.page.children, later.page.children)
        return Comparison(page: later.page, finished: later.finish, net: later.total - first.total,
                          changes: changes, absent: absent)
    }

    static func compareRows(_ before: [VolumeScanRow], _ after: [VolumeScanRow]) throws
        -> ([Data: Evidence], [VolumeScanRow]) {
        var old = [Data: VolumeScanRow]()
        for row in before {
            try Task.checkCancellation()
            guard row.allocatedBytes != nil,
                  old.updateValue(row, forKey: Data(row.relativePath.utf8)) == nil else { throw unavailable }
        }
        var changes = [Data: Evidence]()
        for row in after {
            try Task.checkCancellation()
            let key = Data(row.relativePath.utf8)
            guard let bytes = row.allocatedBytes else { throw unavailable }
            if let previous = old.removeValue(forKey: key) {
                guard previous.identity == row.identity, previous.kind == row.kind,
                      let original = previous.allocatedBytes else { throw unavailable }
                if bytes != original { changes[key] = .net(bytes - original) }
            } else {
                changes[key] = .appeared(bytes)
            }
        }
        let absent = before.filter { old[Data($0.relativePath.utf8)] != nil }
        try Task.checkCancellation()
        return (changes, absent)
    }
}

/// 所有结果均绑定单次请求；离开时既取消后台读，也令已经排队的结果失效。
@MainActor @Observable
final class VolumeBranchSession {
    private var baseline: VolumeBranchBaseline?
    private(set) var result: VolumeBranchBaseline.Comparison?
    private(set) var busy = false
    private(set) var failed = false
    private(set) var latest: VolumeDrill.Page?
    private(set) var observedAt: Date?
    @ObservationIgnored private var cancelRead: (() -> Void)?
    @ObservationIgnored private var request = UUID()

    var since: Date? { baseline?.finished }

    func sample(_ route: VolumeDrill) {
        guard !busy else { return }
        failed = false
        busy = true
        result = nil
        let id = UUID()
        request = id
        let worker = Task.detached(priority: .userInitiated) { [baseline] in
            if let baseline { return (baseline, try baseline.compare() as VolumeBranchBaseline.Comparison?) }
            return (try VolumeBranchBaseline(route: route), nil)
        }
        cancelRead = { worker.cancel() }
        Task { [weak self] in
            let response = await worker.result
            guard let self, request == id else { return }
            cancelRead = nil
            busy = false
            switch response {
            case .success(let (initial, comparison)):
                baseline = initial
                result = comparison
                latest = comparison?.page ?? initial.page
                observedAt = comparison?.finished ?? initial.finished
            case .failure:
                baseline = nil
                latest = nil
                observedAt = nil
                failed = true
            }
        }
    }

    func stop(leaving: Bool = false) {
        request = UUID()
        cancelRead?()
        cancelRead = nil
        busy = false
        result = nil
        baseline = nil
        if leaving {
            failed = false
            latest = nil
            observedAt = nil
        }
    }
}

struct VolumeBranchControls: View {
    let session: VolumeBranchSession
    let route: VolumeDrill
    let english: Bool

    var body: some View {
        HStack {
            if session.busy {
                ProgressView().controlSize(.small)
                Text(english ? "Checking branch…" : "正在复核分支…")
            } else {
                Button(session.since == nil ? (english ? "Start baseline now" : "从现在建立基线")
                       : (english ? "Compare now" : "重新采集并对比")) { session.sample(route) }
            }
            if session.busy || session.since != nil {
                Button(english ? "Stop and clear" : "停止并清空基线") { session.stop() }
            }
            Text(english ? "Manual only · cleared on leaving this folder" : "仅手动复查，离开本目录即清空基线")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let since = session.since {
            Text((english ? "Baseline: " : "基线采集完成：") + since.formatted(date: .numeric, time: .standard))
        } else if let end = session.observedAt {
            Text((english ? "Last observation: " : "最近观察：") + end.formatted(date: .numeric, time: .standard))
        }
        if let result = session.result {
            let end = result.finished.formatted(date: .numeric, time: .standard)
            Text(end + (english ? " · Branch net: " : " · 分支净变化：")
                 + VolumeBranchBaseline.Evidence.net(result.net).text(english: english))
            if !result.absent.isEmpty {
                DisclosureGroup(english ? "Earlier only (\(result.absent.count))" : "仅基线可见（\(result.absent.count)）") {
                    List(result.absent.indices, id: \.self) { index in
                        Text(verbatim: result.absent[index].relativePath).lineLimit(1)
                    }.frame(height: 84)
                }
            }
        }
    }
}
