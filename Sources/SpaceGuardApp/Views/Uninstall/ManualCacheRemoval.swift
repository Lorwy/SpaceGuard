import AppKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardUninstaller

/// 仅对正式目录中的同一个安装副本提供一次人工选择。不能用来提交任意路径。
struct ManualCacheRemoval: Sendable {
    typealias Snapshot = SelectedLocalAppPreviewController.Snapshot
    private let selected: Snapshot
    private let proof: ManualCacheEvidence
    private let catalog: LocalInstalledAppCatalog
    private let roots: Set<Data>
    private let references: Set<LocalInstalledAppCatalog.SkippedReference>
    let deadline: ContinuousClock.Instant
    let manifest: OperationManifest
    var path: String { proof.path }

    func usageText(isEnglish: Bool) -> String {
        Self.usageText(proof.allocatedBytes, isEnglish: isEnglish)
    }

    static func usageText(_ allocatedBytes: Int64?, isEnglish: Bool) -> String {
        guard let allocatedBytes else {
            return isEnglish ? "Disk usage unknown" : "磁盘占用未知"
        }
        let amount = ByteCountFormatter.string(fromByteCount: allocatedBytes, countStyle: .file)
        return isEnglish ? "Disk usage: \(amount) (not space reclaimed)" : "磁盘占用：\(amount)（不是可释放空间）"
    }

    @MainActor
    static func eligible(_ snapshot: Snapshot, list: InstalledAppsListController) -> Bool {
        guard list.phase == .loaded, !list.wasTruncated, !list.hasUnverifiedSkips,
              list.rootIssues.isEmpty, !list.scannedRoots.isEmpty,
              let row = list.items.first(where: { $0.entry.path.utf8.elementsEqual(snapshot.path.utf8) }),
              row == list.selectedCatalogItem, row.entry.installation == snapshot.installation, row.isUninstallEligible,
              !row.hasExactDuplicateBundleID, !row.hasCaseOnlyDuplicateBundleID else { return false }
        return true
    }

    @MainActor
    init?(selected: Snapshot, preview: SelectedAppAutomaticPreview?, list: InstalledAppsListController,
          applications: URL, deadline: ContinuousClock.Instant) {
        guard Self.eligible(selected, list: list), let proof = preview?.manualCache,
              case let .unverified(path) = preview?.cache, path.utf8.elementsEqual(proof.path.utf8),
              proof.installation == selected.installation,
              proof.installation.bundleID.utf8.elementsEqual(selected.installation.bundleID.utf8),
              list.cacheSelection.freeze(in: .init(selected), eligible: [.init(proof)]) == [.init(proof)]
        else { return nil }
        let standard = LocalInstalledAppCatalog.defaultApplicationRoots()
        let expected = list.catalog.roots.map { Data($0.path.utf8) }
        // 正式实例只能使用完整的两个标准安装根。隔离测试沿用本体控制器的专用根，
        // 不能借它排除标准目录中的冲突副本后操作标准安装。
        if standard.contains(where: { $0.path == applications.path }) {
            guard expected == standard.map({ Data($0.path.utf8) }) else { return nil }
        } else {
            #if DEBUG
            let prefix = "local.spaceguard.synthetic."
            let id = selected.installation.bundleID
            guard id.hasPrefix(prefix), UUID(uuidString: String(id.dropFirst(prefix.count))) != nil,
                  applications.path.hasPrefix("/private/tmp/SG408"), expected == [Data(applications.path.utf8)],
                  URL(fileURLWithPath: selected.path).deletingLastPathComponent().path == applications.path else { return nil }
            #else
            return nil
            #endif
        }
        self.selected = selected
        self.proof = proof
        self.catalog = list.catalog
        self.references = list.skippedReferences
        self.roots = Set(list.scannedRoots.map { Data($0.utf8) })
        self.deadline = deadline
        manifest = OperationManifest(operationType: .uninstall, items: [
            OperationManifestItem(identity: proof.identity, canonicalPath: proof.path, fileType: .directory,
                                  logicalBytes: proof.bytes, modifiedAt: proof.modifiedAt, riskLevel: .r3)
        ])
    }

    /// 本体移动前必须仍仅有原副本；本体成功后则不应出现同标识的新副本。
    func valid(appMoved: Bool) -> Bool {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        let current = catalog.scan()
        let key = selected.installation
        guard !current.wasTruncated, !current.hasUnverifiedSkips, current.rootIssues.isEmpty,
              current.skippedReferences == references,
              Set(current.scannedRoots.map { Data($0.utf8) }) == roots,
              NSRunningApplication.runningApplications(withBundleIdentifier: key.bundleID).isEmpty else { return false }
        let copies = current.apps.filter { $0.info.bundleID.lowercased() == key.bundleID.lowercased() }
        if appMoved {
            var source = stat()
            guard copies.isEmpty, lstat(selected.path, &source) != 0, errno == ENOENT else { return false }
        } else {
            guard copies.count == 1, let only = copies.first, only.installation == key,
                  only.path.utf8.elementsEqual(selected.path.utf8) else { return false }
        }
        let (_, live) = SelectedAppCacheCandidateProbe().manualCandidate(installation: key)
        return live == proof && !Task.isCancelled && ContinuousClock.now < deadline
    }
}
