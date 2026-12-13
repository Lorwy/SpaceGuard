import Foundation
import SpaceGuardScanner
import SwiftUI

/// 由当前真实卷报告打开的详情页。不回填历史，不申请额外权限。
struct VolumeDrillView: View {
    let target: VolumeScanTarget
    let row: VolumeScanRow
    let rows: [VolumeScanRow]
    let english: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var route: VolumeDrill?
    @State private var page: VolumeDrill.Page?
    @State private var request = UUID()
    @State private var failed = false
    @State private var branch = VolumeBranchSession()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(english ? "Current folder" : "当前目录明细")
                    .font(.headline)
                Spacer()
                Button(english ? "Refresh" : "刷新") { navigate(route) }
                    .disabled((page == nil && !failed) || branch.busy || branch.since != nil)
                Button(page == nil && !failed ? (english ? "Cancel" : "取消") : (english ? "Close" : "关闭")) {
                    branch.stop(leaving: true)
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            Text(english ? "Allocated blocks in this branch. No prior history is inferred."
                         : "仅统计本分支已分配空间，未留该层历史，不推断过去变化。")
                .foregroundStyle(.secondary)
            if let route {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(route.names.indices, id: \.self) { index in
                            if index > 0 { Image(systemName: "chevron.right") }
                            Button(route.names[index]) { navigate(route.returning(to: index + 1)) }
                                .disabled(index == route.names.count - 1)
                        }
                    }
                }
            }
            if branch.failed {
                Text(english ? "Coverage or identity could not be verified. Baseline cleared. Refresh to retry."
                             : "无法确认覆盖或目录身份，已清空基线。请刷新重试。")
                Spacer()
            } else if let page = branch.latest ?? page {
                VolumeBranchControls(session: branch, route: page.route, english: english)
                contents(page)
            } else if failed {
                Text(english ? "Cannot verify this folder or read its contents. Refresh the volume and try again."
                             : "无法复核目录身份或读取此目录。请重新扫描该卷后再试。")
                Spacer()
            } else {
                ProgressView(english ? "Checking folder…" : "正在核验并读取目录…")
                Spacer()
            }
        }
        .padding()
        .frame(minWidth: 580, minHeight: 380)
        .onDisappear { branch.stop(leaving: true) }
        .task(id: request) { await read(request) }
    }

    @ViewBuilder private func contents(_ page: VolumeDrill.Page) -> some View {
        if !page.complete {
            Text(english ? "Partial coverage. Missing items do not imply zero space."
                         : "仅部分覆盖，未读到的项目不能视为零占用。")
                .foregroundStyle(.orange)
        }
        let skipped = page.boundaries.values.reduce(0, +)
        if skipped > 0 {
            Text(english ? "Skipped or incomplete: \(skipped)" : "跳过或覆盖不完整：\(skipped) 处")
        }
        if page.children.isEmpty {
            Text(english ? "No visible entries" : "本层没有可显示项目")
            Spacer()
        } else {
            List(page.children.indices, id: \.self) { index in
                let child = page.children[index]
                Button {
                    do { navigate(try page.entering(child)) }
                    catch { failed = true; self.page = nil }
                } label: {
                    HStack {
                        Image(systemName: child.kind == .directory ? "folder" : "doc")
                        Text(verbatim: child.relativePath).lineLimit(1).truncationMode(.middle).help(child.relativePath)
                        Spacer()
                        if let change = branch.result?.changes[Data(child.relativePath.utf8)] {
                            Text(change.text(english: english)).foregroundStyle(.secondary)
                        }
                        Text(size(child)).monospacedDigit()
                        if child.kind == .directory { Image(systemName: "chevron.right") }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(child.kind != .directory)
            }
        }
    }

    private func size(_ child: VolumeScanRow) -> String {
        let size = ByteCountFormatter.string(fromByteCount: child.allocatedBytes ?? child.observedBytes, countStyle: .file)
        if child.allocatedBytes != nil { return size }
        if child.observedBytes == 0 { return english ? "Unknown" : "未知" }
        return english ? "Observed \(size)" : "已观察 \(size)"
    }

    private func navigate(_ next: VolumeDrill?) {
        branch.stop(leaving: true)
        page = nil
        failed = false
        route = next
        request = UUID()
    }

    private func read(_ id: UUID) async {
        let task = Task.detached(priority: .userInitiated) { [route, target, row, rows] in
            let current = try route ?? VolumeDrill(target: target, row: row, rows: rows)
            return try current.read()
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, request == id else { return }
        switch result {
        case .success(let current):
            route = current.route
            page = current
        case .failure:
            page = nil
            failed = true
        }
    }
}
