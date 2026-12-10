import Foundation
import SpaceGuardCore
import SwiftUI

/// 示例入口只展示合成内存数据，不连接任何扫描或文件预览动作。
enum RadarMapPresentation {
    case example, scan, selectedDirectory

    var allowsFileActions: Bool { self == .scan }

    func showsSideInspector(at width: CGFloat) -> Bool {
        self == .scan || (width.isFinite && width >= 730)
    }
}

/// 有意在重新进入侧栏页面时回到示例根；只有当前页面内调整窗宽时保留选择与下钻位置。
struct RadarExamplePage: View {
    let localization: LocalizationController
    @State private var model = RadarViewModel(rootNode: RadarExampleTree.root)

    var body: some View {
        let isEnglish = RadarLocalization.isEnglish(localization)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text(localization.text(AppDestination.radar.titleKey))
                    .font(.title2.bold())
                Label(isEnglish ? "Example Data" : "示例数据", systemImage: "flask.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(isEnglish
                     ? "Synthetic examples only. No disk scan or file preview."
                     : "仅展示内存合成示例，未扫描磁盘，不预览文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            SpaceRadarMapView(viewModel: model, localization: localization, mode: .example)
        }
    }
}

enum RadarExampleTree {
    static let root: RadarTreeNode = {
        let path = "spaceguard-example:/"
        let studio = path + "Studio/"
        let renders = studio + "Renders/"
        return folder(1, "Demo Disk", path, children: [
            folder(2, "Studio", studio, children: [
                folder(3, "Renders", renders, children: [
                    file(4, "teaser.mov", renders, megabytes: 380),
                    file(5, "preview.mp4", renders, megabytes: 170)
                ]),
                file(6, "soundtrack.aac", studio, megabytes: 140)
            ]),
            folder(7, "Assets", path + "Assets/", children: [
                file(8, "textures.pack", path + "Assets/", megabytes: 290),
                file(9, "fonts.pack", path + "Assets/", megabytes: 110)
            ]),
            file(10, "notes.pdf", path, megabytes: 125),
            folder(11, "Empty", path + "Empty/", children: [])
        ])
    }()

    private static func folder(_ id: UInt64, _ name: String, _ path: String, children: [RadarTreeNode]) -> RadarTreeNode {
        let bytes = children.reduce(Int64(0)) { $0 + $1.size.allocatedBytes }
        return node(id, name, path, .directory, bytes: bytes, children: children)
    }

    private static func file(_ id: UInt64, _ name: String, _ prefix: String, megabytes: Int64) -> RadarTreeNode {
        node(id, name, prefix + name, .regularFile, bytes: megabytes * 1_000_000)
    }

    private static func node(
        _ id: UInt64, _ name: String, _ path: String, _ type: FileEntryType, bytes: Int64, children: [RadarTreeNode] = []
    ) -> RadarTreeNode {
        RadarTreeNode(
            identity: FileIdentity(volumeID: 0, fileID: id),
            name: name,
            path: path,
            entryType: type,
            size: SizeMetrics(logicalBytes: bytes, allocatedBytes: bytes),
            timestamps: TimestampSet(firstSeenAt: Date(timeIntervalSince1970: 1_700_000_000)),
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: children
        )
    }
}
