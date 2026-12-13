import CoreServices
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage

/// 每卷一个槽。回调不保留路径，不读事件指向的文件；丢失优先于普通变化。
final class VolumeRootSignals {
    enum Pulse: Sendable { case clean, dirty, gap }

    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Pulse.clean
        private var stopped = false
        let privateRoots: [PrivateRoot]

        init(_ roots: [PrivateRoot]) { privateRoots = roots }

        func offer(_ value: Pulse) {
            lock.withLock {
                if !stopped, pending != .gap { pending = value }
            }
        }

        func take() -> Pulse {
            lock.withLock {
                defer { pending = .clean }
                return pending
            }
        }

        func close() { lock.withLock { stopped = true; pending = .clean } }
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

    init(target: VolumeScanTarget, support: URL) throws {
        let error = SpaceGuardError.invalidPath(path: "", reason: "Cannot start volume monitor")
        guard let id = UInt32(exactly: target.rootIdentity.volumeID), target.volumeUUID != nil, id != 0 else { throw error }
        self.target = target
        device = dev_t(bitPattern: id)
        let roots = [DiskDepthHistory.directoryName, "SpaceGuard-GrowthHistory"].compactMap {
            PrivateRoot(support.appendingPathComponent($0, isDirectory: true), target: target)
        }
        inbox = Inbox(roots)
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

    private static let callback: FSEventStreamCallback = { _, context, count, raw, flags, _ in
        guard let context else { return }
        let inbox = Unmanaged<Inbox>.fromOpaque(context).takeUnretainedValue()
        guard (0...1_024).contains(count) else { inbox.offer(.gap); return }
        let paths = raw.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
        let lost = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        var dirty = false
        var left = 128 * 1_024
        for i in 0..<count {
            guard flags[i] & lost == 0 else { inbox.offer(.gap); return }
            if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 || dirty { continue }
            guard let pointer = paths[i] else { inbox.offer(.gap); return }
            let length = strnlen(pointer, 4_097)
            guard length <= 4_096, length <= left else { inbox.offer(.gap); return }
            left -= length
            let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
            if !inbox.privateRoots.contains(where: { $0.excludes(bytes) }) { dirty = true }
        }
        if dirty { inbox.offer(.dirty) }
    }
}
