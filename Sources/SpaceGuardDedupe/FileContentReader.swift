import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 精确去重内容读取协议（支持在单元测试中注入防漂移替身与恶意变异模拟）。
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

/// 基于 POSIX `open(..., O_RDONLY | O_NOFOLLOW)` 与 `fstat` 身份防漂移复核的本地文件内容读取器。
///
/// 全程在 Apple TN3150 `DatalessPolicyGuard.withMaterializationDisabled` 同步区间内执行，
/// 严禁触发云占位实体化，并在读取前后核对 `(volumeID, fileID, logicalBytes, modifiedAt)` 与 `SF_DATALESS`。
public struct LocalDedupeContentReader: DedupeContentReading {
    /// 允许的 `mtime` 浮点转换容差（1 毫秒）
    private static let mtimeToleranceSeconds: TimeInterval = 0.001

    /// 创建本地内容读取器。
    public init() {}

    public func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        let clampedSample = max(1, sampleByteCount)
        return try readWithIdentityGuard(entry: entry) { fd, fileSize in
            var hasher = SHA256()
            if fileSize <= Int64(clampedSample) * 2 {
                // 小文件直接一次顺序读完，避免无意义的 seek 开销
                try Self.streamAllBytes(fd: fd, chunkSize: 65_536, into: &hasher, path: entry.path)
            } else {
                // 大文件分别采样头部前 N 字节与尾部后 N 字节
                let headData = try Self.readExactChunk(fd: fd, count: clampedSample, path: entry.path)
                hasher.update(data: headData)

                let tailOffset = fileSize - Int64(clampedSample)
                let seekResult = Darwin.lseek(fd, off_t(tailOffset), SEEK_SET)
                if seekResult == -1 {
                    throw SpaceGuardError.systemCallFailed(
                        operation: "lseek",
                        path: entry.path,
                        errnoCode: errno
                    )
                }
                let tailData = try Self.readExactChunk(fd: fd, count: clampedSample, path: entry.path)
                hasher.update(data: tailData)
            }
            return Self.hexDigest(hasher.finalize())
        }
    }

    public func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        let clampedChunk = max(1024, chunkSize)
        return try readWithIdentityGuard(entry: entry) { fd, _ in
            var hasher = SHA256()
            try Self.streamAllBytes(fd: fd, chunkSize: clampedChunk, into: &hasher, path: entry.path)
            return Self.hexDigest(hasher.finalize())
        }
    }

    // MARK: - 内部防漂移与安全读取实现

    private func readWithIdentityGuard<T>(
        entry: DedupeCandidateEntry,
        _ body: (_ fd: Int32, _ fileSize: Int64) throws -> T
    ) throws -> T {
        guard let resolvedPath = entry.resolvedPath, !resolvedPath.isEmpty else {
            throw SpaceGuardError.toctouMismatch(
                path: entry.path,
                reason: "缺少已确认的真实路径，拒绝打开文件"
            )
        }

        // 在禁用云占位隐式实体化的同步线程策略区间内打开并读取文件
        return try DatalessPolicyGuard.withMaterializationDisabled {
            errno = 0
            let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW)
            if fd == -1 {
                let err = errno
                if err == EACCES || err == EPERM {
                    throw SpaceGuardError.permissionDenied(path: resolvedPath, errnoCode: err)
                }
                if err == ELOOP {
                    throw SpaceGuardError.toctouMismatch(
                        path: resolvedPath,
                        reason: "打开目标时检测到符号链接（ELOOP），拒绝跟随"
                    )
                }
                throw SpaceGuardError.systemCallFailed(operation: "open", path: resolvedPath, errnoCode: err)
            }
            defer {
                _ = Darwin.close(fd)
            }

            var stBefore = Darwin.stat()
            if Darwin.fstat(fd, &stBefore) != 0 {
                throw SpaceGuardError.systemCallFailed(operation: "fstat(before)", path: resolvedPath, errnoCode: errno)
            }
            try Self.verifyStatMatchesEntry(stBefore, entry: entry, phase: "读取前")

            let result = try body(fd, Int64(stBefore.st_size))

            var stAfter = Darwin.stat()
            if Darwin.fstat(fd, &stAfter) != 0 {
                throw SpaceGuardError.systemCallFailed(operation: "fstat(after)", path: resolvedPath, errnoCode: errno)
            }
            try Self.verifyStatMatchesEntry(stAfter, entry: entry, phase: "读取后")
            try Self.verifyStatUnchanged(before: stBefore, after: stAfter, path: resolvedPath)

            return result
        }
    }

    private static func verifyStatMatchesEntry(
        _ st: Darwin.stat,
        entry: DedupeCandidateEntry,
        phase: String
    ) throws {
        // 必须是普通文件
        if (st.st_mode & S_IFMT) != S_IFREG {
            throw SpaceGuardError.toctouMismatch(
                path: entry.path,
                reason: "\(phase) fstat 检测到非普通文件类型"
            )
        }
        // 严禁读取带有 SF_DATALESS 标记的云占位文件
        if (st.st_flags & UInt32(SF_DATALESS)) != 0 {
            throw SpaceGuardError.toctouMismatch(
                path: entry.path,
                reason: "\(phase) fstat 检测到 SF_DATALESS 云占位标记"
            )
        }
        let actualVolumeID = UInt64(st.st_dev)
        let actualFileID = UInt64(st.st_ino)
        if actualVolumeID != entry.identity.volumeID || actualFileID != entry.identity.fileID {
            throw SpaceGuardError.toctouMismatch(
                path: entry.path,
                reason: "\(phase) 文件身份漂移: 期望(\(entry.identity.volumeID),\(entry.identity.fileID))，实际(\(actualVolumeID),\(actualFileID))"
            )
        }
        let actualSize = Int64(st.st_size)
        if actualSize != entry.logicalBytes {
            throw SpaceGuardError.toctouMismatch(
                path: entry.path,
                reason: "\(phase) 文件大小变化: 期望 \(entry.logicalBytes)，实际 \(actualSize)"
            )
        }
        if let expectedMtime = entry.modifiedAt {
            let actualMtime = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            if abs(actualMtime - expectedMtime.timeIntervalSince1970) > mtimeToleranceSeconds {
                throw SpaceGuardError.toctouMismatch(
                    path: entry.path,
                    reason: "\(phase) 文件修改时间 mtime 发生漂移"
                )
            }
        }
    }

    private static func verifyStatUnchanged(
        before: Darwin.stat,
        after: Darwin.stat,
        path: String
    ) throws {
        if before.st_dev != after.st_dev
            || before.st_ino != after.st_ino
            || before.st_size != after.st_size
            || before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec
            || before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec
            || before.st_flags != after.st_flags {
            throw SpaceGuardError.toctouMismatch(
                path: path,
                reason: "读取期间文件元数据发生变更，结果已作废"
            )
        }
    }

    private static func readExactChunk(fd: Int32, count: Int, path: String) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var totalRead = 0
        while totalRead < count {
            let remaining = count - totalRead
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else {
                    return -1
                }
                return Darwin.read(fd, baseAddress.advanced(by: totalRead), remaining)
            }
            if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                throw SpaceGuardError.systemCallFailed(operation: "read", path: path, errnoCode: errno)
            }
            if bytesRead == 0 {
                break
            }
            totalRead += bytesRead
        }
        return Data(buffer.prefix(totalRead))
    }

    private static func streamAllBytes(
        fd: Int32,
        chunkSize: Int,
        into hasher: inout SHA256,
        path: String
    ) throws {
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else {
                    return -1
                }
                return Darwin.read(fd, baseAddress, chunkSize)
            }
            if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                throw SpaceGuardError.systemCallFailed(operation: "read", path: path, errnoCode: errno)
            }
            if bytesRead == 0 {
                break
            }
            buffer.withUnsafeBytes { rawBuffer in
                if let base = rawBuffer.baseAddress {
                    let slice = UnsafeRawBufferPointer(start: base, count: bytesRead)
                    hasher.update(bufferPointer: slice)
                }
            }
        }
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
