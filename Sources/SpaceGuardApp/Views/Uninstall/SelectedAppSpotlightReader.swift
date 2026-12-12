import CoreServices
import Foundation
import SpaceGuardUninstaller

/// 记录只描述所选位置，Spotlight 并不能证明该日期属于当前副本。
struct SelectedAppSpotlightReader: Sendable {
    struct Record: Sendable {
        let path: String
        let bundleID: String
        let lastOpened: Date
    }

    struct Result: Sendable {
        let installation: AppLastUseInstallation
        let version: String?
        let date: Date?

        func sameObject(as other: Self) -> Bool {
            let a = installation.installation
            let b = other.installation.installation
            return a.volumeID == b.volumeID && a.fileID == b.fileID
        }

        func sameIdentifier(as other: Self) -> Bool {
            installation.installation.bundleID.utf8.elementsEqual(other.installation.installation.bundleID.utf8)
        }
    }

    typealias Observation = (info: SelectedLocalAppInfo, installation: AppInstallationKey)
    var observe: @Sendable (URL) throws -> Observation = { try PosixScopedSignalRoot.observeSelectedLocalApp(at: $0) }
    var lookup: @Sendable (URL) -> Record? = { url in
        // 仅一个 URL，一次取回用于关联的两个字段和日期，不创建查询或枚举索引。
        let fields = [kMDItemPath as String, kMDItemCFBundleIdentifier as String, kMDItemLastUsedDate as String] as CFArray
        guard let item = MDItemCreateWithURL(nil, url as CFURL),
              let values = MDItemCopyAttributes(item, fields) as? [String: Any] else { return nil }
        return SelectedAppSpotlightReader.record(from: values)
    }

    static func record(from values: [String: Any]) -> Record? {
        guard let path = values[kMDItemPath as String] as? String,
              let bundle = values[kMDItemCFBundleIdentifier as String] as? String,
              let date = values[kMDItemLastUsedDate as String] as? Date else { return nil }
        return Record(path: path, bundleID: bundle, lastOpened: date)
    }

    func read(_ url: URL) -> Result? {
        guard !Task.isCancelled, let before = try? observe(url), before.installation.isValid,
              before.info.bundleID.utf8.elementsEqual(before.installation.bundleID.utf8),
              !Task.isCancelled else { return nil }
        let record = lookup(url)
        guard !Task.isCancelled, let after = try? observe(url),
              before.installation == after.installation,
              before.info.name.utf8.elementsEqual(after.info.name.utf8),
              before.info.version.map({ Data($0.utf8) }) == after.info.version.map({ Data($0.utf8) }),
              before.info.bundleID.utf8.elementsEqual(after.info.bundleID.utf8),
              after.info.bundleID.utf8.elementsEqual(after.installation.bundleID.utf8) else { return nil }
        let app = AppLastUseInstallation(installation: before.installation, displayName: before.info.name, path: url.path)
        guard let record, record.path.utf8.elementsEqual(url.path.utf8),
              record.bundleID.utf8.elementsEqual(before.info.bundleID.utf8) else {
            return Result(installation: app, version: before.info.version, date: nil)
        }
        return Result(installation: app, version: before.info.version, date: record.lastOpened)
    }
}
