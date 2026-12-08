import Foundation

/// OTA 规则包签名清单，强绑定规则包版本、有效期与 `rules.json` 原始字节流 SHA-256 摘要。
public struct OTAManifest: Sendable, Codable, Hashable {
    /// 清单 Schema 版本（当前仅支持 `1`）
    public let schemaVersion: Int

    /// 规则包语义版本号（需与 `rules.json` 内的 `packVersion` 完全一致）
    public let packVersion: String

    /// 清单发布时间
    public let publishedAt: Date

    /// 清单过期时间（必须晚于 `publishedAt`）
    public let expiresAt: Date

    /// `rules.json` 原始字节流的 64 位小写十六进制 SHA-256 摘要
    public let rulesSHA256: String

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case packVersion
        case publishedAt
        case expiresAt
        case rulesSHA256
    }

    /// 创建 OTA 规则包清单。
    public init(
        schemaVersion: Int,
        packVersion: String,
        publishedAt: Date,
        expiresAt: Date,
        rulesSHA256: String
    ) {
        self.schemaVersion = schemaVersion
        self.packVersion = packVersion
        self.publishedAt = publishedAt
        self.expiresAt = expiresAt
        self.rulesSHA256 = rulesSHA256
    }

    /// 兼容标准数值时间戳与 ISO-8601 字符串时间戳的严格解码器。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        packVersion = try container.decode(String.self, forKey: .packVersion)
        publishedAt = try Self.decodeDate(from: container, forKey: .publishedAt)
        expiresAt = try Self.decodeDate(from: container, forKey: .expiresAt)
        rulesSHA256 = try container.decode(String.self, forKey: .rulesSHA256)
    }

    private static func decodeDate(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> Date {
        if let seconds = try? container.decode(Double.self, forKey: key) {
            guard seconds.isFinite else {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: container,
                    debugDescription: "非有限时间数值"
                )
            }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        let isoString = try container.decode(String.self, forKey: key)
        if let parsed = Self.parseISO8601(isoString) {
            return parsed
        }
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: container,
            debugDescription: "无效的 ISO-8601 时间格式"
        )
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }
}

/// 线上拉取到的 OTA 原始三元组载荷（清单、规则体与 Ed25519 签名）。
public struct OTAFetchPayload: Sendable, Equatable {
    /// `manifest.json` 原始 UTF-8 字节流（Ed25519 签名覆盖对象）
    public let manifestData: Data

    /// `rules.json` 原始 UTF-8 字节流（SHA-256 摘要覆盖对象）
    public let rulesData: Data

    /// 64 字节原始 Ed25519 签名，或 88 字符 Base64 编码签名
    public let signatureData: Data

    /// 创建 OTA 拉取载荷。
    public init(manifestData: Data, rulesData: Data, signatureData: Data) {
        self.manifestData = manifestData
        self.rulesData = rulesData
        self.signatureData = signatureData
    }
}

/// 可注入的 OTA 规则包拉取协议（生产环境可由 URLSession 实现，测试环境使用 Mock 避免触网）。
public protocol OTAFetching: Sendable {
    /// 拉取最新 OTA 清单、规则字节流与签名数据。
    func fetchLatest() async throws -> OTAFetchPayload
}
