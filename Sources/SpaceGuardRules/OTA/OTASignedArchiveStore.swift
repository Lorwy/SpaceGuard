import Foundation
import SpaceGuardCore

/// 单个已验签 OTA 规则包的完整原始签名材料档案条目。
/// 用于在启动恢复、一键回滚与运行期重验时完整重建并重新验证 Ed25519 签名与 SHA-256 摘要。
public struct OTASignedArchiveRecord: Codable, Sendable, Equatable {
    /// 规则包版本号
    public let packVersion: String

    /// `manifest.json` 原始字节流（Ed25519 签名覆盖对象）
    public let manifestData: Data

    /// `rules.json` 原始字节流（SHA-256 摘要覆盖对象）
    public let rulesData: Data

    /// 64 字节原始 Ed25519 签名
    public let signatureData: Data

    /// 清单发布时间（用于防版本倒退水位线校验）
    public let publishedAt: Date

    /// 清单过期时间（用于恢复、回滚与运行期缓存失效检查）
    public let expiresAt: Date

    /// 创建签名包档案记录。
    public init(
        packVersion: String,
        manifestData: Data,
        rulesData: Data,
        signatureData: Data,
        publishedAt: Date,
        expiresAt: Date
    ) {
        self.packVersion = packVersion
        self.manifestData = manifestData
        self.rulesData = rulesData
        self.signatureData = signatureData
        self.publishedAt = publishedAt
        self.expiresAt = expiresAt
    }
}

/// 单一原子持久化事实档案：统一承载活跃版本、有序回滚栈、防倒退水位线与完整签名包原始材料。
public struct OTASignedArchiveState: Codable, Sendable, Equatable {
    /// 档案格式版本
    public var schemaVersion: Int

    /// 当前活跃的 OTA 规则包版本号；`nil` 表示已停用 OTA，仅使用 `local + builtin` 基线
    public var activeVersion: String?

    /// 有序可回滚版本栈（按激活路径从旧到新排列）
    public var rollbackStack: [String]

    /// 防版本倒退水位线：已接纳过的最高清单发布时间
    public var highestPublishedAt: Date?

    /// 已接纳过的全部版本号集合（防止同版重放或旧版降级）
    public var seenVersions: Set<String>

    /// 按版本号索引的完整签名包原始材料
    public var records: [String: OTASignedArchiveRecord]

    /// 创建空的 OTA 持久化档案状态。
    public init(
        schemaVersion: Int = 1,
        activeVersion: String? = nil,
        rollbackStack: [String] = [],
        highestPublishedAt: Date? = nil,
        seenVersions: Set<String> = [],
        records: [String: OTASignedArchiveRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.activeVersion = activeVersion
        self.rollbackStack = rollbackStack
        self.highestPublishedAt = highestPublishedAt
        self.seenVersions = seenVersions
        self.records = records
    }
}

/// 基于单文件原子写入（`Data.write(..., options: .atomic)`）的单一持久化事实存储。
/// 每次激活、回滚与停用都在同一个档案文件中一次性原子提交，杜绝双写分裂与部分提交。
public struct OTASignedArchiveStore: Sendable {
    /// 单一持久化档案文件路径
    public let archiveURL: URL

    /// 创建单一原子档案存储。
    public init(archiveURL: URL) {
        self.archiveURL = archiveURL
    }

    /// 从磁盘读取单一持久化档案；若文件尚未创建则返回初始空状态。
    public func load() throws -> OTASignedArchiveState {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            return OTASignedArchiveState()
        }
        do {
            let data = try Data(contentsOf: archiveURL)
            let state = try JSONDecoder().decode(OTASignedArchiveState.self, from: data)
            guard state.schemaVersion == 1 else {
                throw SpaceGuardError.storageError(reason: "不支持的 OTA 档案格式版本: \(state.schemaVersion)")
            }
            return state
        } catch let error as SpaceGuardError {
            throw error
        } catch {
            throw SpaceGuardError.storageError(
                reason: "读取 OTA 持久化档案失败: \(error.localizedDescription)"
            )
        }
    }

    /// 将完整档案状态一次性原子写入磁盘；若写入失败则原档案文件完整保留。
    public func save(_ state: OTASignedArchiveState) throws {
        do {
            let directory = archiveURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: archiveURL, options: [.atomic])
        } catch {
            throw SpaceGuardError.storageError(
                reason: "原子写入 OTA 持久化档案失败: \(error.localizedDescription)"
            )
        }
    }
}
