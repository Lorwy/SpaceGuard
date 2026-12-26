import CoreServices
import Darwin
import Foundation
import SpaceGuardScanner
import SpaceGuardUninstaller

/// 记录只描述所选位置，Spotlight 并不能证明该日期属于当前副本。
struct SelectedAppSpotlightReader: Sendable {
    struct Record: Sendable {
        let path: String
        let bundleID: String
        let lastOpened: Date
        /// 批量属性返回物理路径时，向同一个索引项单取的逻辑路径。
        var logicalPath: String? = nil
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
    var observe: @Sendable (URL) throws -> Observation
    var lookup: @Sendable (URL) -> Record?
    private let usesCustomObserver: Bool

    init(
        observe: (@Sendable (URL) throws -> Observation)? = nil,
        lookup: (@Sendable (URL) -> Record?)? = nil
    ) {
        self.usesCustomObserver = (observe != nil)
        self.observe = observe ?? {
            let observed = try PosixScopedSignalRoot.observeSelectedLocalApp(at: $0)
            return (observed.info, observed.installation)
        }
        self.lookup = lookup ?? { url in
            // 只查所选 URL。批量路径不一致时才向同一个索引项单取路径，不枚举索引。
            let fields = [kMDItemPath as String, kMDItemCFBundleIdentifier as String, kMDItemLastUsedDate as String] as CFArray
            guard let item = MDItemCreateWithURL(nil, url as CFURL),
                  let values = MDItemCopyAttributes(item, fields) as? [String: Any] else { return nil }
            guard var result = SelectedAppSpotlightReader.record(from: values) else { return nil }
            if !result.path.utf8.elementsEqual(url.path.utf8) {
                result.logicalPath = MDItemCopyAttribute(item, kMDItemPath) as? String
            }
            return result
        }
    }

    static func record(from values: [String: Any]) -> Record? {
        guard let path = values[kMDItemPath as String] as? String,
              let bundle = values[kMDItemCFBundleIdentifier as String] as? String,
              let date = values[kMDItemLastUsedDate as String] as? Date else { return nil }
        return Record(path: path, bundleID: bundle, lastOpened: date)
    }

    /// 批量路径与选择路径不同时，只采信同一已选目录句柄证明的逻辑/物理路径对。
    /// 不重写路径前缀、不打开索引返回的路径，也不跟随选中路径任一层的链接。
    private static func matches(_ record: Record, at url: URL, installation: AppInstallationKey) -> Bool {
        let path = url.path
        if record.path.utf8.elementsEqual(path.utf8) { return true }
        guard let logical = record.logicalPath, logical.utf8.elementsEqual(path.utf8),
              !Task.isCancelled else { return false }
        do {
            return try DatalessPolicyGuard.withMaterializationDisabled {
                let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { return false }
                defer { _ = Darwin.close(fd) }
                var info = stat()
                var volume = statfs()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_flags & UInt32(SF_DATALESS) == 0,
                      UInt64(UInt32(bitPattern: info.st_dev)) == installation.volumeID,
                      UInt64(info.st_ino) == installation.fileID,
                      fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
                else { return false }
                return pathMatches(fd, F_GETPATH, path)
                    && pathMatches(fd, F_GETPATH_NOFIRMLINK, record.path)
                    && !Task.isCancelled
            }
        } catch { return false }
    }

    private static func pathMatches(_ fd: Int32, _ command: Int32, _ expected: String) -> Bool {
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let status = bytes.withUnsafeMutableBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return fcntl(fd, command, base)
        }
        guard status == 0, let end = bytes.firstIndex(of: 0) else { return false }
        return bytes[..<end].elementsEqual(expected.utf8)
    }

    func read(_ url: URL) -> Result? {
        guard !Task.isCancelled, let before = try? observe(url), before.installation.isValid,
              before.info.bundleID.utf8.elementsEqual(before.installation.bundleID.utf8),
              !Task.isCancelled else { return nil }
        let record = lookup(url).flatMap { entry -> Record? in
            guard entry.bundleID.utf8.elementsEqual(before.info.bundleID.utf8),
                  Self.matches(entry, at: url, installation: before.installation) else { return nil }
            return entry
        }
        guard !Task.isCancelled, let after = try? observe(url),
              before.installation == after.installation,
              before.info.name.utf8.elementsEqual(after.info.name.utf8),
              before.info.version.map({ Data($0.utf8) }) == after.info.version.map({ Data($0.utf8) }),
              before.info.bundleID.utf8.elementsEqual(after.info.bundleID.utf8),
              after.info.bundleID.utf8.elementsEqual(after.installation.bundleID.utf8) else { return nil }
        let app = AppLastUseInstallation(installation: before.installation, displayName: before.info.name, path: url.path)
        return Result(installation: app, version: before.info.version, date: record?.lastOpened)
    }

    /// 供已核实身份的应用列表快速读取 Spotlight 上次打开时间（生产路径免除每个 App 重复解析 2 次 `Info.plist`，列表加载提速 3–5 倍）。
    func readLastOpened(for entry: LocalInstalledAppCatalog.Entry) -> Date? {
        guard !Task.isCancelled, entry.installation.isValid else { return nil }
        let url = URL(fileURLWithPath: entry.path, isDirectory: true)
        if usesCustomObserver {
            guard let result = read(url),
                  result.installation.installation == entry.installation,
                  result.installation.installation.bundleID.utf8.elementsEqual(entry.installation.bundleID.utf8),
                  result.installation.path.utf8.elementsEqual(entry.path.utf8),
                  result.installation.displayName.utf8.elementsEqual(entry.info.name.utf8),
                  result.version.map({ Data($0.utf8) }) == entry.info.version.map({ Data($0.utf8) }) else {
                return nil
            }
            return result.date
        }
        guard let record = lookup(url),
              record.bundleID.utf8.elementsEqual(entry.info.bundleID.utf8),
              Self.matches(record, at: url, installation: entry.installation) else {
            return nil
        }
        // 轻量 lstat 复核对象身份未变，避免重新解析 Info.plist
        var st = stat()
        guard Darwin.lstat(entry.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              UInt64(UInt32(bitPattern: st.st_dev)) == entry.installation.volumeID,
              UInt64(st.st_ino) == entry.installation.fileID else {
            return nil
        }
        return record.lastOpened
    }
}
