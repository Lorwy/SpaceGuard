import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 精确去重内容读取协议（支持在单元测试或已授权上下文中注入只读内容读取器）。
public protocol DedupeContentReading: Sendable {
    /// 计算候选文件的首尾采样预哈希（小写十六进制 `SHA-256`）。
    /// - Parameters:
    ///   - entry: 待读取的候选条目。
    ///   - sampleByteCount: 头部与尾部分别采样的字节上限（例如 `4096`）。
    /// - Returns: 首尾采样数据的 `SHA-256` 小写十六进制字符串。
    func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String

    /// 计算候选文件的完整流式 `SHA-256`（小写十六进制）。
    /// - Parameters:
    ///   - entry: 待读取的候选条目。
    ///   - chunkSize: 流式分块读取大小（字节）。
    /// - Returns: 完整文件内容的 `SHA-256` 小写十六进制字符串。
    func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String
}

/// 默认停用的文件内容读取器。
///
/// 阶段性只读流水线尚未接入已验证扫描根与当前读取授权前，默认拒绝打开任何真实磁盘文件内容，
/// 必须显式注入经过授权或测试替身的 `DedupeContentReading` 实现。
public struct DisabledDedupeContentReader: DedupeContentReading {
    /// 创建默认停用的内容读取器。
    public init() {}

    public func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
    }

    public func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
    }
}

/// 只有已验证授权范围的同包调用方可以签发；本类型不解析路径，也不建立文件选择授权。
package final class AuthorizedDedupeReadCapability: Sendable {
    fileprivate let descriptor: Int32
    fileprivate let evidence: DedupeDescriptorEvidence
    private let pathLabel: Data
    private let resolvedLabel: Data

    /// 借用一个已由可信调用方核验的本地只读描述符；在此调用返回前，调用方须保持原描述符打开。
    /// 成功后，本能力独立拥有其副本；原描述符由调用方负责，即使本调用失败也不转移所有权。
    /// 仅接受专用于读取的文件，调用方不得把依赖进程级 POSIX 记录锁的文件交给此处。
    package init(borrowingVerifiedDescriptor fd: Int32, expected entry: DedupeCandidateEntry) throws {
        try DescriptorDedupeContentReader.checkCancellation()
        let label = try DescriptorDedupeContentReader.validateCandidate(entry)
        let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw DescriptorDedupeContentReader.systemError("fcntl(F_DUPFD_CLOEXEC)", entry) }
        do {
            let snapshot = try DatalessPolicyGuard.withMaterializationDisabled {
                try DedupeDescriptorEvidence.read(duplicate, entry: entry)
            }
            guard snapshot.matches(entry) else {
                throw DescriptorDedupeContentReader.changed(entry)
            }
            try DescriptorDedupeContentReader.checkCancellation()
            descriptor = duplicate
            evidence = snapshot
            pathLabel = Data(entry.path.utf8)
            resolvedLabel = Data(label.utf8)
        } catch {
            _ = Darwin.close(duplicate)
            throw error
        }
    }

    deinit { _ = Darwin.close(descriptor) }

    fileprivate func covers(_ entry: DedupeCandidateEntry, resolvedLabel: String) -> Bool {
        pathLabel == Data(entry.path.utf8) && self.resolvedLabel == Data(resolvedLabel.utf8) && evidence.matches(entry)
    }
}

/// 只在明确注入能力的调用点工作。默认去重流水线仍使用停用读取器。
/// 读前后元数据一致性不是文件系统原子快照；取消在分块边界生效，不打断正在执行的系统调用。
package struct DescriptorDedupeContentReader: DedupeContentReading {
    private static let maximumSample = 64 * 1024
    private static let maximumChunk = 1024 * 1024
    private let capability: @Sendable (DedupeCandidateEntry) throws -> AuthorizedDedupeReadCapability?

    package init(capability: @escaping @Sendable (DedupeCandidateEntry) throws -> AuthorizedDedupeReadCapability?) {
        self.capability = capability
    }

    package func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        try Self.validateBufferSize(sampleByteCount, limit: Self.maximumSample, entry: entry)
        return try digest(entry, bufferSize: sampleByteCount) { size in
            let head = min(size, Int64(sampleByteCount))
            let tail = min(size - head, Int64(sampleByteCount))
            // 短文件至多读一次完整范围；长文件只读首尾两段。
            return [0..<head, (size - tail)..<size]
        }
    }

    package func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        try Self.validateBufferSize(chunkSize, limit: Self.maximumChunk, entry: entry)
        return try digest(entry, bufferSize: chunkSize) { [0..<$0] }
    }

    private func digest(
        _ entry: DedupeCandidateEntry, bufferSize: Int, sections: (Int64) -> [Range<Int64>]
    ) throws -> String {
        try Self.checkCancellation()
        let label = try Self.validateCandidate(entry)
        guard let grant = try capability(entry), grant.covers(entry, resolvedLabel: label) else {
            throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
        }
        return try withExtendedLifetime(grant) {
            try DatalessPolicyGuard.withMaterializationDisabled {
                try Self.checkCancellation()
                let initial = try DedupeDescriptorEvidence.read(grant.descriptor, entry: entry)
                guard initial == grant.evidence else { throw Self.changed(entry) }

                var digest = SHA256()
                var buffer = [UInt8](repeating: 0, count: bufferSize)
                for section in sections(initial.bytes) {
                    var offset = section.lowerBound
                    while offset < section.upperBound {
                        try Self.checkCancellation()
                        let requested = Int(min(Int64(bufferSize), section.upperBound - offset))
                        let count = buffer.withUnsafeMutableBytes { bytes in
                            Darwin.pread(grant.descriptor, bytes.baseAddress, requested, offset)
                        }
                        if count < 0 {
                            let code = errno
                            if code == EINTR { continue }
                            throw Self.systemError("pread", entry, code: code)
                        }
                        guard count > 0 else { throw Self.changed(entry) }
                        buffer.withUnsafeBytes { bytes in digest.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[..<count])) }
                        offset += Int64(count)
                    }
                }
                try Self.checkCancellation()
                let final = try DedupeDescriptorEvidence.read(grant.descriptor, entry: entry)
                guard final == initial else { throw Self.changed(entry) }
                try Self.checkCancellation()
                return digest.finalize().map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    fileprivate static func validateCandidate(_ entry: DedupeCandidateEntry) throws -> String {
        let policy = HardcodedDenylist()
        guard let resolved = entry.resolvedPath, entry.path.hasPrefix("/"), resolved.hasPrefix("/"),
              policy.normalizePath(entry.path) != nil, policy.normalizePath(resolved) != nil,
              entry.entryType == .regularFile, entry.logicalBytes >= 0,
              entry.identity.volumeID != 0, entry.identity.fileID != 0,
              entry.permissionState == .accessible, entry.datalessState == .local,
              let modifiedAt = entry.modifiedAt, modifiedAt.timeIntervalSince1970.isFinite else {
            throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
        }
        if let match = policy.match(path: entry.path, resolvedPath: resolved, isDirectory: false) {
            throw SpaceGuardError.denylistBlocked(path: entry.path, matchedRule: match.matchedRule)
        }
        return resolved
    }

    private static func validateBufferSize(_ bytes: Int, limit: Int, entry: DedupeCandidateEntry) throws {
        guard bytes > 0, bytes <= limit else {
            throw systemError("dedupe.hash.bufferSize", entry, code: EINVAL)
        }
    }

    fileprivate static func checkCancellation() throws {
        if Task.isCancelled { throw SpaceGuardError.cancelled }
    }

    fileprivate static func systemError(
        _ operation: String, _ entry: DedupeCandidateEntry, code: Int32 = errno
    ) -> SpaceGuardError {
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: entry.path, errnoCode: code)
        }
        return .systemCallFailed(operation: operation, path: entry.path, errnoCode: code)
    }

    fileprivate static func changed(_ entry: DedupeCandidateEntry) -> SpaceGuardError {
        .toctouMismatch(path: entry.path, reason: "Descriptor evidence no longer matches the authorized file.")
    }
}

/// 纳秒时间字段保留原始精度；与候选的 Date 绑定时使用与扫描器相同的转换。
struct DedupeDescriptorEvidence: Equatable, Sendable {
    struct Stamp: Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int
        var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000) }

        init?(_ raw: timespec) {
            guard raw.tv_sec != 0 || raw.tv_nsec != 0, (0..<1_000_000_000).contains(raw.tv_nsec) else { return nil }
            seconds = raw.tv_sec
            nanoseconds = raw.tv_nsec
        }
    }

    let identity: FileIdentity
    let bytes: Int64
    let mode: mode_t
    let flags: UInt32
    let links: UInt16
    let generation: UInt32
    let modified: Stamp
    let changed: Stamp

    func matches(_ entry: DedupeCandidateEntry) -> Bool {
        identity == entry.identity && bytes == entry.logicalBytes && modified.date == entry.modifiedAt
            && (entry.linkCount.map { $0 == UInt64(links) } ?? true)
    }

    fileprivate static func read(_ fd: Int32, entry: DedupeCandidateEntry) throws -> Self {
        let openFlags = fcntl(fd, F_GETFL)
        guard openFlags >= 0 else { throw DescriptorDedupeContentReader.systemError("fcntl(F_GETFL)", entry) }
        guard openFlags & O_ACCMODE == O_RDONLY else {
            throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
        }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw DescriptorDedupeContentReader.systemError("fstatfs", entry) }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw DescriptorDedupeContentReader.systemError("fstat", entry) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_dev != 0, info.st_ino != 0,
              info.st_size >= 0, info.st_nlink > 0,
              let modified = Stamp(info.st_mtimespec), let changed = Stamp(info.st_ctimespec) else {
            throw DescriptorDedupeContentReader.changed(entry)
        }
        return Self(
            identity: FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino)),
            bytes: info.st_size, mode: info.st_mode, flags: info.st_flags, links: info.st_nlink, generation: info.st_gen,
            modified: modified, changed: changed
        )
    }
}
