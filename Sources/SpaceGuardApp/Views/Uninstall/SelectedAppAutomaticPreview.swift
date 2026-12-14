import Foundation
import SpaceGuardUninstaller
import SwiftUI

/// 正式单选入口独享。打开页面不做 I/O，只有选择器完成后才请求这一个安装副本。
struct SelectedAppAutomaticPreview: Sendable {
    typealias Reader = @Sendable (URL) async throws -> SelectedAppAutomaticPreview

    let info: SelectedLocalAppInfo
    let usage: AppLastUseRow
    let cache: SelectedAppCacheCandidateProbe.Outcome

    private(set) var manualCache: ManualCacheEvidence? = nil

    static func read(_ url: URL) async throws -> Self {
        try await read(url, expected: nil)
    }

    static func read(_ url: URL, expected: AppInstallationKey?) async throws -> Self {
        let task = Task.detached(priority: .userInitiated) { try inspect(url, expected: expected) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    static func inspect(
        _ url: URL, spotlight: SelectedAppSpotlightReader = .init(),
        expected: AppInstallationKey? = nil,
        probe: ((AppInstallationKey) -> SelectedAppCacheCandidateProbe.Outcome)? = nil
    ) throws -> Self {
        // 若由列表项传入预期安装键，在查询 Spotlight 与探测缓存路径之前先核对实际对象身份，避免探测未选中的替换副本。
        if let expected {
            let initial = try spotlight.observe(url)
            guard expected.isValid,
                  initial.installation == expected,
                  initial.installation.bundleID.utf8.elementsEqual(expected.bundleID.utf8),
                  initial.info.bundleID.utf8.elementsEqual(expected.bundleID.utf8) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        guard let record = spotlight.read(url), record.installation.path.utf8.elementsEqual(url.path.utf8)
        else { throw CocoaError(.fileReadUnknown) }
        let app = record.installation
        let key = app.installation
        if let expected {
            guard key == expected,
                  key.bundleID.utf8.elementsEqual(expected.bundleID.utf8) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        try Task.checkCancellation()
        let cache: SelectedAppCacheCandidateProbe.Outcome
        let proof: ManualCacheEvidence?
        if let probe {
            (cache, proof) = (probe(key), nil)
        } else if expected != nil {
            (cache, proof) = SelectedAppCacheCandidateProbe().manualCandidate(installation: key)
        } else {
            (cache, proof) = (SelectedAppCacheCandidateProbe().observe(installation: key), nil)
        }
        try Task.checkCancellation()
        // 即使缓存检查无结果，也不能把先前的观测交给后来同名、同标识的副本。
        let final = try spotlight.observe(url)
        guard final.installation == key,
              final.installation.bundleID.utf8.elementsEqual(key.bundleID.utf8),
              final.info.bundleID.utf8.elementsEqual(key.bundleID.utf8),
              final.info.name.utf8.elementsEqual(app.displayName.utf8),
              final.info.version.map({ Data($0.utf8) }) == record.version.map({ Data($0.utf8) })
        else { throw CocoaError(.fileReadUnknown) }
        let directory = AppLastUsePresenter.build(
            installations: [app],
            evidences: [.init(installation: key, kind: record.date.map(AppLastUseEvidence.Kind.lastOpened) ?? .unavailable)],
            now: Date(), calendar: .current
        )
        guard let row = directory.recordedOldestFirst.first ?? directory.unknown.first
        else { throw CocoaError(.fileReadUnknown) }
        var result = Self(info: final.info, usage: row, cache: cache)
        result.manualCache = proof
        return result
    }
}

struct SelectedAppAutomaticDetails: View {
    let preview: SelectedAppAutomaticPreview
    let isEnglish: Bool

    var manual: Bool = false

    var body: some View {
        Text(verbatim: preview.usage.label(isEnglish: isEnglish))
        Text(isEnglish ? "This location’s record may refer to an earlier copy."
             : "此位置的系统记录可能来自较早的副本。").font(.caption).foregroundStyle(.secondary)
        switch preview.cache {
        case .unverified(let path):
            Text(isEnglish ? "Possible cache · exact Bundle ID name" : "可能关联的缓存 · 目录名与 Bundle ID 完全一致")
                .font(.headline)
            Text(verbatim: path).font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if manual {
                Text(isEnglish ? "Possible match only. Ownership is unverified. Only metadata was checked."
                     : "仅为可能关联，不能证明独占。只核对元数据，未读取文件内容。")
                    .foregroundStyle(.secondary)
            } else {
                Text(isEnglish ? "Ownership unverified. Contents not read. This folder will be kept."
                     : "归属未核实，未读目录内容。卸载时会保留此目录。").foregroundStyle(.secondary)
            }
        case .missing:
            Text(isEnglish ? "No exact Bundle ID folder in ~/Library/Caches. Other data may exist."
                 : "在 ~/Library/Caches 下未发现与 Bundle ID 同名的目录，仍可能存在其他数据。")
        case .protected:
            Text(isEnglish ? "Protected cache location. Not checked." : "缓存位置受保护，未检查。")
        case .readDenied:
            Text(verbatim: UninstallAccessDiagnosis.readDenied(.cache).message(isEnglish: isEnglish))
        case .unavailable:
            Text(verbatim: UninstallAccessDiagnosis.readUnverified(.cache).message(isEnglish: isEnglish))
        }
    }
}
