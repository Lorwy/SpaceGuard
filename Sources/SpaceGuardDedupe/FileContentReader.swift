import Darwin
import Foundation
import SpaceGuardCore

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
