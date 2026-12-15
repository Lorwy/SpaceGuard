import SpaceGuardScanner
import SwiftUI

/// 清理首页的真实开发缓存入口，与下方的只读模式分开。
struct DeveloperCacheCleanupView: View {
    let english: Bool
    @State var model = DeveloperCacheCleanupController()

    private var notice: String {
        english ? "Moving to Trash on the same volume usually does not free space immediately."
            : "移到同卷废纸篓通常不会立即释放空间。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(english ? "Developer caches" : "开发缓存").font(.title3.bold())
            Text(english ? "Xcode DerivedData · Rebuildable modules, indexes and compiled object folders (Objects-normal) only. Pause builds first."
                 : "Xcode DerivedData · 仅检查可重建的模块、索引与编译对象目录（Objects-normal）。请先停止构建。")
                .fixedSize(horizontal: false, vertical: true)
            if let request = model.prompt {
                let token = request.manifest.id
                Text(english ? "Move this entire folder and its contents to Trash?"
                     : "确认将此目录及其全部内容移入废纸篓？").bold()
                filePath(request.proof.item.canonicalPath)
                Text(notice).foregroundStyle(.orange)
                HStack {
                    Button(english ? "Cancel" : "取消") { model.cancel(token) }
                    Button(english ? "Confirm move to Trash" : "确认移入废纸篓", role: .destructive) {
                        Task { await model.confirm(token) }
                    }
                }
            } else {
                switch model.phase {
                case .scanning:
                    ProgressView(english ? "Checking metadata…" : "正在核验元数据…")
                    Button(english ? "Cancel" : "取消") { model.reset() }
                case .submitting:
                    ProgressView(english ? "Verifying and moving…" : "正在复核并移动…")
                case .unknown:
                    Text(english ? "Outcome unknown. Check the original folder and Trash; do not retry."
                         : "结果不确定，请核对原址和废纸篓，不要重试。").foregroundStyle(.orange)
                    Text(notice)
                default:
                    Button(english ? "Scan Xcode caches" : "扫描 Xcode 缓存") { Task { await model.scan() } }
                        .buttonStyle(.borderedProminent)
                    result
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .onDisappear { model.reset() }
    }

    @ViewBuilder private var result: some View {
        switch model.phase {
        case .ready:
            if model.buildObjectsIncomplete {
                Text(english ? "Compiled object folders exceeded the scan limit. The list is partial; unverified folders are kept."
                     : "编译对象目录超出本次扫描上限，列表不完整；未完整核验的目录已保留禁选。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.rows.isEmpty {
                Text(english ? "No supported module, index or compiled object folder found."
                     : "没有发现支持的模块、索引或编译对象目录。")
            }
            ForEach(model.rows) { row in
                Divider()
                Text(kindTitle(row.kind))
                filePath(row.path)
                if let evidence = row.evidence {
                    let size = ByteCountFormatter.string(fromByteCount: evidence.allocated, countStyle: .file)
                    Toggle(english ? "On disk: \(size)" : "磁盘占用：\(size)", isOn: Binding(
                        get: { model.selection == row.id },
                        set: { model.select(row.id, checked: $0) }
                    )).toggleStyle(.checkbox)
                    if model.selection == row.id {
                        Button(english ? "Review selected folder" : "核对所选目录") { model.review(row.id) }
                    }
                } else {
                    Text(english ? "Kept · recent changes (15 min), unknown contents or incomplete verification."
                         : "保留 · 近 15 分钟有变更、存在未知内容或无法完整核验。")
                        .foregroundStyle(.secondary)
                }
            }
        case .busy:
            Text(english ? "Xcode is running. Quit it before scanning." : "Xcode 正在运行，请退出后再扫描。")
        case .unavailable:
            Text(english ? "DerivedData unavailable, changed or over budget. Nothing moved."
                 : "DerivedData 不存在、不可访问、发生变化或超出上限，未移动任何项目。")
        case .retained:
            Text(english ? "Checks failed or the ledger was unavailable. Folder kept."
                 : "复核未通过或账本不可用，已保留目录。")
        case .moved:
            Text(english ? "One folder moved to Trash." : "已将一个目录移入废纸篓。")
            Text(notice)
        default: EmptyView()
        }
    }

    private func kindTitle(_ kind: XcodeCacheInventory.Kind) -> String {
        switch kind {
        case .moduleCache:
            english ? "Module cache · rebuilt during compilation" : "模块缓存 · 编译时重建"
        case .projectIndex:
            english ? "Project index · rebuilt by Xcode" : "工程索引 · Xcode 可重新生成"
        case .buildObjects:
            english ? "Compiled object cache (Objects-normal) · rebuilt during next build" : "编译对象缓存（Objects-normal）· 下次构建时重建"
        }
    }

    private func filePath(_ path: String) -> some View {
        Text(verbatim: path).font(.callout.monospaced()).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
