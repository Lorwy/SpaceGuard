import Foundation
import SpaceGuardCore

/// 单个已验签 OTA 规则包的完整原始签名材料档案条目。
/// 仅保留原始签名三元组，不在档案中重复存储未签名的 `packVersion`、`publishedAt` 或 `expiresAt`，
/// 所有版本与时间字段在加载和回滚时均直接从已验签 `manifestData` 解码核对。
public struct OTASignedArchiveRecord: Codable, Sendable, Equatable {
    /// `manifest.json` 原始字节流（Ed25519 签名覆盖对象）
    public let manifestData: Data

    /// `rules.json` 原始字节流（SHA-256 摘要覆盖对象）
    public let rulesData: Data

    /// 64 字节原始 Ed25519 签名
    public let signatureData: Data

    /// 创建签名包档案记录。
    public init(
        manifestData: Data,
        rulesData: Data,
        signatureData: Data
    ) {
        self.manifestData = manifestData
        self.rulesData = rulesData
        self.signatureData = signatureData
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

/// 档案加载结果：严格区分「首次启动文件不存在」与「文件存在且读取成功」。
/// 读取失败、JSON 损坏或格式非法时抛出结构化错误，绝不降级返回空档案。
public enum OTASignedArchiveLoadResult: Sendable, Equatable {
    /// 档案文件确实不存在（仅此时允许按首次启动初始化）
    case notFound
    /// 档案文件存在并成功解码
    case loaded(OTASignedArchiveState)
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

    /// 从磁盘读取单一持久化档案，不依赖 `fileExists` 预判，直接按实际读取错误区分「确实不存在」与「不可访问/读取失败」。
    public func load() throws -> OTASignedArchiveLoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isDefiniteFileNotFoundError(error) {
                return .notFound
            }
            throw SpaceGuardError.storageError(
                reason: "读取 OTA 持久化档案失败: \(error.localizedDescription)"
            )
        }

        do {
            let state = try JSONDecoder().decode(OTASignedArchiveState.self, from: data)
            guard state.schemaVersion == 1 else {
                throw SpaceGuardError.storageError(reason: "不支持的 OTA 档案格式版本: \(state.schemaVersion)")
            }
            return .loaded(state)
        } catch let error as SpaceGuardError {
            throw error
        } catch {
            throw SpaceGuardError.storageError(
                reason: "OTA 持久化档案解码失败: \(error.localizedDescription)"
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

    /// 若当前磁盘存在原档案文件，则在同级目录生成只读取证备份；若文件确实不存在则返回 `nil`。
    public func backupCorruptedArchiveIfPresent(suffix: String) throws -> URL? {
        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isDefiniteFileNotFoundError(error) {
                return nil
            }
            throw SpaceGuardError.storageError(
                reason: "读取待备份的损坏 OTA 档案失败: \(error.localizedDescription)"
            )
        }

        let sanitizedSuffix = suffix.replacingOccurrences(of: "/", with: "_")
        let backupURL = archiveURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(archiveURL.lastPathComponent).corrupt.\(sanitizedSuffix).bak")
        do {
            try rawData.write(to: backupURL, options: [.atomic])
            return backupURL
        } catch {
            throw SpaceGuardError.storageError(
                reason: "写入损坏 OTA 档案取证备份失败: \(error.localizedDescription)"
            )
        }
    }

    /// 仅当系统明确报告文件不存在（`NSFileReadNoSuchFileError` 且底层非权限错误，或 `POSIXError.ENOENT`）时返回 `true`。
    private static func isDefiniteFileNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSPOSIXErrorDomain {
                return underlying.code == ENOENT
            }
            return true
        }
        return false
    }
}
