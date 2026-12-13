import Foundation
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI

/// 只在用户点选后执行。独立副本固定在打开时刻，不用守护写库的初始化路径。
struct VolumeColdHistory: Sendable {
    struct Request: Identifiable, Sendable {
        let id: UUID
        let target: VolumeScanTarget
        let existing: DiskDepthHistory?

        func validate() throws {
            try Task.checkCancellation()
            guard target.volumeUUID != nil,
                  let selected = try? VolumeScanTarget.select(URL(fileURLWithPath: target.rootPath)),
                  selected == target, selected.rootPath.utf8.elementsEqual(target.rootPath.utf8)
            else { throw Failure.changed }
        }
    }

    enum Failure: Error { case changed, unavailable }
    let history: DiskDepthHistory
    let independent: Bool
    let depths: [Int]

    static func open(_ request: Request, reader: @Sendable () throws -> DiskDepthHistory = {
        try DiskDepthHistory.openExisting()
    }) async throws -> Self {
        try request.validate()
        let history = try request.existing ?? reader()
        do {
            var depths = [Int]()
            for depth in VolumeScan.depths {
                try Task.checkCancellation()
                let scope = VolumeHistoryScope(request.target, depth: depth)
                if try await !scope.headers(history).isEmpty { depths.append(depth) }
            }
            try request.validate()
            return Self(history: history, independent: request.existing == nil, depths: depths)
        } catch {
            if request.existing == nil { try? await history.close() }
            throw error
        }
    }

    func release() async {
        if independent { try? await history.close() }
    }
}

struct VolumeColdHistoryView: View {
    let request: VolumeColdHistory.Request
    let english: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var opened: VolumeColdHistory?
    @State private var depth = 0
    @State private var failure: VolumeColdHistory.Failure?

    private func text(_ zh: String, _ en: String) -> String { english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let opened, opened.depths.contains(depth) {
                Picker(text("历史统计深度", "Saved depth"), selection: $depth) {
                    ForEach(opened.depths, id: \.self) { value in
                        Text(text("第 \(value) 层", "Depth \(value)")).tag(value)
                    }
                }.pickerStyle(.segmented)
                if opened.independent {
                    Text(text("仅查看打开时已落盘的副本。重新读取仅刷新副本内的选择，查看新记录请关闭后再打开。",
                              "Frozen at opening. Reload uses this copy; reopen for newer records."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                VolumeHistoricalComparison(history: opened.history, target: request.target,
                                           depth: depth, english: english)
            } else {
                if failure == .changed {
                    Text(text("卷身份已变更或不可验证，请重新选择卷。", "Volume unavailable or changed. Reselect it."))
                } else if failure == .unavailable {
                    Text(text("历史不可读：可能尚未建立、正在使用、未完全落盘或校验失败。稍后请重新打开。",
                              "History missing, in use, not fully flushed or invalid. Reopen later."))
                } else if opened != nil {
                    Text(text("这个卷没有符合当前统计口径的历史快照。", "No matching snapshots for this volume."))
                } else {
                    ProgressView(text("正在读取历史快照…", "Reading history…"))
                }
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding().frame(minWidth: 430, minHeight: 130)
        .task {
            do {
                let result = try await VolumeColdHistory.open(request)
                guard !Task.isCancelled else { await result.release(); return }
                depth = result.depths.first ?? 0
                opened = result
            } catch {
                if !Task.isCancelled { failure = error as? VolumeColdHistory.Failure ?? .unavailable }
            }
        }
        .onDisappear {
            if let opened { Task { await opened.release() } }
            opened = nil
        }
    }
}
