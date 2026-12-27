import CoreServices
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 每卷一个槽。回调不保留路径，不读事件指向的文件；丢失优先于普通变化。
final class VolumeRootSignals {
    enum Pulse: Sendable { case clean, dirty, gap }

    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Pulse.clean
        private var hotCounts: [String: Int] = [:]
        private var stopped = false
        let privateRoots: [PrivateRoot]
        let rootPath: String
        let maxDepth: Int
        let strictReclaim: Bool

        init(_ roots: [PrivateRoot], rootPath: String, maxDepth: Int, strictReclaim: Bool) {
            self.strictReclaim = strictReclaim
            self.privateRoots = roots
            self.rootPath = rootPath
            self.maxDepth = max(1, maxDepth)
        }

        func offer(_ value: Pulse) {
            lock.withLock {
                if !stopped, pending != .gap { pending = value }
            }
        }

        func recordHotPaths(_ paths: [String]) {
            guard !paths.isEmpty else { return }
            lock.withLock {
                guard !stopped else { return }
                for path in paths {
                    if hotCounts[path] != nil || hotCounts.count < 256 {
                        hotCounts[path, default: 0] += 1
                    }
                }
            }
        }

        func take() -> Pulse {
            lock.withLock {
                defer { pending = .clean }
                return pending
            }
        }

        func takeHotPaths() -> [String: Int] {
            lock.withLock {
                defer { hotCounts.removeAll(keepingCapacity: true) }
                return hotCounts
            }
        }

        func close() {
            lock.withLock {
                stopped = true
                pending = .clean
                hotCounts.removeAll()
            }
        }
    }

    /// 同一个私有目录的后代才排除；同名兄弟、根自身变更与身份不明一律触发复核。
    struct PrivateRoot: Sendable {
        let path: String
        let identity: FileIdentity
        let prefixes: [[UInt8]]

        init?(_ url: URL, target: VolumeScanTarget) {
            guard let info = Self.inspect(url.path), info.volumeID == target.rootIdentity.volumeID else { return nil }
            let root = target.rootPath + "/"
            let relative: String
            if url.path.utf8.starts(with: root.utf8) {
                relative = String(url.path.dropFirst(root.count))
            } else if target.rootPath == VolumeScanTarget.startupData, url.path.hasPrefix("/Users/") {
                relative = String(url.path.dropFirst())
            } else { return nil }
            self.path = url.path
            identity = info
            prefixes = [root, "/", ""].map { Array(($0 + relative + "/").utf8) }
        }

        private static func inspect(_ path: String) -> FileIdentity? {
            try? DatalessPolicyGuard.withMaterializationDisabled {
                let fd = open(path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RDONLY)
                guard fd >= 0 else { return nil }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
                return FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
            }
        }

        func excludes(_ bytes: UnsafeRawBufferPointer) -> Bool {
            guard let prefix = prefixes.first(where: { bytes.starts(with: $0) }), bytes.count > prefix.count else {
                return false
            }
            let tail = bytes.dropFirst(prefix.count)
            return tail.allSatisfy { $0 != 47 } && !tail.elementsEqual(".".utf8) &&
                !tail.elementsEqual("..".utf8) && Self.inspect(path) == identity
        }
    }

    private let delivery = DispatchQueue(label: "SpaceGuard.volume.events", qos: .utility)
    private let inbox: Inbox
    private var stream: FSEventStreamRef?
    private let target: VolumeScanTarget
    private let device: dev_t
    private var journal: UUID?

    private static func journalID(_ device: dev_t) -> UUID? {
        guard device != 0, let uuid = FSEventsCopyUUIDForDevice(device),
              let value = CFUUIDCreateString(nil, uuid) else { return nil }
        return UUID(uuidString: value as String)
    }

    init(target: VolumeScanTarget, support: URL, maxDepth: Int = 5, strictReclaim: Bool = false) throws {
        let error = SpaceGuardError.invalidPath(path: "", reason: "Cannot start volume monitor")
        guard let id = UInt32(exactly: target.rootIdentity.volumeID), target.volumeUUID != nil, id != 0 else { throw error }
        self.target = target
        device = dev_t(bitPattern: id)
        let names = ["SpaceGuard-DiskDepthHistory", "SpaceGuard-GrowthHistory"] + (strictReclaim ? ["SpaceGuard/State"] : [])
        let roots = names.compactMap {
            PrivateRoot(support.appendingPathComponent($0, isDirectory: true), target: target)
        }
        inbox = Inbox(roots, rootPath: target.rootPath, maxDepth: maxDepth, strictReclaim: strictReclaim)
        guard (try? VolumeScanTarget.select(URL(fileURLWithPath: target.rootPath, isDirectory: true))) == target else { throw error }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(inbox).toOpaque(),
            retain: { pointer in
                if let pointer { _ = Unmanaged<Inbox>.fromOpaque(pointer).retain() }
                return pointer
            }, release: { pointer in
                if let pointer { Unmanaged<Inbox>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        // SDK 规定相对设备的根是空串，设备 0 会被系统忽略，绝不降级成主机全局监听。
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let value = FSEventStreamCreateRelativeToDevice(nil, Self.callback, &context, device,
                                                              [""] as CFArray, UInt64.max, 0.15, flags) else { throw error }
        FSEventStreamSetDispatchQueue(value, delivery)
        guard FSEventStreamGetDeviceBeingWatched(value) == device, FSEventStreamStart(value) else {
            FSEventStreamInvalidate(value)
            FSEventStreamRelease(value)
            throw error
        }
        // 不续读游标；新挂载设备可能尚无事件日志，启动后才固定日志身份。
        stream = value
        journal = Self.journalID(device)
        guard valid() else { stop(); throw error }
    }

    func valid() -> Bool {
        let root = URL(fileURLWithPath: target.rootPath, isDirectory: true)
        return (try? VolumeScanTarget.select(root)) == target && Self.journalID(device) == journal
    }

    func take() -> Pulse { inbox.take() }

    /// 空间释放使用独立订阅；无效日志、路径过多或丢事件时回退全量。
    func changesForReclaim(root: String) -> Set<String>? {
        guard valid(), let stream else { return nil }
        FSEventStreamFlushSync(stream)
        delivery.sync {}
        let pulse = take()
        let paths = takeHotPaths()
        guard pulse != .gap, paths.count < 256, pulse == .clean || !paths.isEmpty else { return nil }
        let prefix = target.rootPath == VolumeScanTarget.startupData ? "/" : target.rootPath + "/"
        let changed = Set(paths.keys.map { prefix + $0 })
        if target.rootPath == root { return changed }
        guard !changed.contains(where: { root.hasPrefix($0 + "/") }) else { return nil }
        return changed.filter { $0 == root || $0.hasPrefix(root + "/") }
    }

    /// 取出并清空本轮 `FSEvents` 捕获并归并至 `maxDepth` 层内的活跃写入目录计数。
    func takeHotPaths() -> [String: Int] { inbox.takeHotPaths() }

    /// 将原始事件相对/绝对路径按卷根截断归并至最多 `maxDepth` 层（例如 5 层以下归入第 5 层目录）。
    static func rollUpPath(_ rawPath: String, rootPath: String, maxDepth: Int) -> String? {
        guard maxDepth >= 1 else { return nil }
        var normalized = rawPath
        let dataPrefix = VolumeScanTarget.startupData + "/"
        if rootPath == VolumeScanTarget.startupData {
            if normalized.hasPrefix(dataPrefix) {
                normalized = String(normalized.dropFirst(dataPrefix.count))
            } else if normalized == VolumeScanTarget.startupData {
                return nil
            }
        } else {
            let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
            if normalized.hasPrefix(rootPrefix) {
                normalized = String(normalized.dropFirst(rootPrefix.count))
            } else if normalized == rootPath {
                return nil
            }
        }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
        guard !segments.isEmpty else { return nil }
        // 若事件路径看起来指向具体文件（且不是单段顶层项），向上归并到其父目录后再截断至 maxDepth 层。
        let dirSegments: [String]
        if segments.count > maxDepth {
            dirSegments = Array(segments.prefix(maxDepth))
        } else if segments.count >= 2 {
            dirSegments = Array(segments.dropLast())
        } else {
            dirSegments = segments
        }
        guard !dirSegments.isEmpty else { return nil }
        return dirSegments.joined(separator: "/")
    }

    func stop() {
        inbox.close()
        guard let value = stream else { return }
        stream = nil
        FSEventStreamStop(value)
        FSEventStreamInvalidate(value)
        FSEventStreamRelease(value)
        delivery.sync {}
    }

    deinit { stop() }

    /// 雷达只需热点样本，空间释放依赖完整失效集合，样本溢出时必须放弃增量。
    static func collect(_ path: String?, into paths: inout [String], strictReclaim: Bool) -> Pulse {
        guard paths.count < 128, let path else { return strictReclaim ? .gap : .dirty }
        paths.append(path)
        return .dirty
    }

    private static let callback: FSEventStreamCallback = { _, context, count, raw, flags, _ in
        guard let context else { return }
        autoreleasepool {
            let inbox = Unmanaged<Inbox>.fromOpaque(context).takeUnretainedValue()
            guard (0...1_024).contains(count) else { inbox.offer(.gap); return }
            let paths = raw.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            let lost = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged |
                kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            var dirty = false
            var rolledPaths: [String] = []
            var left = 128 * 1_024
            for i in 0..<count {
                guard flags[i] & lost == 0 else { inbox.offer(.gap); return }
                if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { continue }
                guard let pointer = paths[i] else { inbox.offer(.gap); return }
                let length = strnlen(pointer, 4_097)
                guard length <= 4_096, length <= left else { inbox.offer(.gap); return }
                left -= length
                let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
                if !inbox.privateRoots.contains(where: { $0.excludes(bytes) }) {
                    dirty = true
                    let rolled = rolledPaths.count < 128 ? String(bytes: bytes, encoding: .utf8).flatMap {
                        rollUpPath($0, rootPath: inbox.rootPath, maxDepth: inbox.maxDepth)
                    } : nil
                    if collect(rolled, into: &rolledPaths, strictReclaim: inbox.strictReclaim) == .gap {
                        inbox.offer(.gap)
                        return
                    }
                }
            }
            if !rolledPaths.isEmpty { inbox.recordHotPaths(rolledPaths) }
            if dirty { inbox.offer(.dirty) }
        }
    }
}
