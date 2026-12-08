import CryptoKit
import Foundation
import SpaceGuardCore

/// 已通过 Ed25519 验签、SHA-256 完整性校验与声明式解析的 OTA 规则包。
public struct VerifiedOTABundle: Sendable, Equatable {
    /// 已验签的清单元数据
    public let manifest: OTAManifest

    /// 已解析的声明式规则包（`source == .ota` 且全部规则 `defaultSelected == false`）
    public let pack: DeclarativeRulePack

    /// 规范化后的 64 字节原始 Ed25519 签名
    public let signatureEd25519: Data

    /// 已校验 SHA-256 的原始 `rules.json` 字节流
    public let rulesData: Data

    /// 创建已验证的 OTA 载荷包。
    public init(
        manifest: OTAManifest,
        pack: DeclarativeRulePack,
        signatureEd25519: Data,
        rulesData: Data
    ) {
        self.manifest = manifest
        self.pack = pack
        self.signatureEd25519 = signatureEd25519
        self.rulesData = rulesData
    }
}

/// OTA 规则包 Ed25519 强绑定验签器（严格 Fail-Closed）。
public struct OTASignatureVerifier: Sendable {
    /// 内置信任的 Ed25519 公钥
    public let publicKey: Curve25519.Signing.PublicKey

    /// 可注入时钟，用于校验清单有效期
    public let clock: @Sendable () -> Date

    /// 创建 Ed25519 验签器。
    /// - Parameters:
    ///   - publicKey: 用于验证 `manifest.json` 签名的 Ed25519 公钥。
    ///   - clock: 获取当前时间的时钟闭包，默认返回系统当前时间。
    public init(
        publicKey: Curve25519.Signing.PublicKey,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.publicKey = publicKey
        self.clock = clock
    }

    /// 对 OTA 载荷执行全链路强绑定校验：
    /// 1. 解析并校验 64 字节 Ed25519 签名（支持原始 64 字节或 88 字符 Base64 编码）；
    /// 2. 使用公钥对 `manifestData` 验证 Ed25519 签名；
    /// 3. 解码 `OTAManifest` 并校验 `schemaVersion == 1`、`publishedAt < expiresAt` 与时钟未过期；
    /// 4. 校验 `SHA256.hash(data: rulesData)` 与 `manifest.rulesSHA256`（64 位小写 hex）完全一致；
    /// 5. 使用 `RulePackParser.parse(rulesData, source: .ota)` 解析规则包并确认 `packVersion` 一致。
    public func verify(payload: OTAFetchPayload) throws -> VerifiedOTABundle {
        try verify(payload: payload, enforceExpiration: true)
    }

    /// 执行 Ed25519 验签、SHA-256 与声明式解析校验，可选是否强制校验时钟过期（供档案完整性核对复用）。
    func verify(payload: OTAFetchPayload, enforceExpiration: Bool) throws -> VerifiedOTABundle {
        let rawSignature = try Self.decodeEd25519Signature(payload.signatureData)

        guard !payload.manifestData.isEmpty, !payload.manifestData.contains(0) else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 清单数据为空或包含非法空字节")
        }

        guard publicKey.isValidSignature(rawSignature, for: payload.manifestData) else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "Ed25519 签名校验失败")
        }

        let manifest: OTAManifest
        do {
            manifest = try JSONDecoder().decode(OTAManifest.self, from: payload.manifestData)
        } catch {
            throw SpaceGuardError.signatureVerificationFailed(
                reason: "OTA 清单 JSON 解析失败: \(error.localizedDescription)"
            )
        }

        guard manifest.schemaVersion == 1 else {
            throw SpaceGuardError.signatureVerificationFailed(
                reason: "不支持的 OTA 清单 Schema 版本: \(manifest.schemaVersion)"
            )
        }
        guard !manifest.packVersion.isEmpty else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 清单版本号为空")
        }
        guard manifest.publishedAt < manifest.expiresAt else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 清单发布时间晚于或等于过期时间")
        }

        if enforceExpiration {
            let now = clock()
            guard now < manifest.expiresAt else {
                throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 规则包已过期")
            }
        }

        guard Self.isLowercaseSHA256Hex(manifest.rulesSHA256) else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 清单 rulesSHA256 格式非法")
        }

        let actualDigest = Self.sha256Hex(for: payload.rulesData)
        guard actualDigest == manifest.rulesSHA256 else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "rules.json SHA-256 摘要与已签名清单不匹配")
        }

        let pack = try RulePackParser.parse(payload.rulesData, source: .ota)
        guard pack.packVersion == manifest.packVersion else {
            throw SpaceGuardError.signatureVerificationFailed(
                reason: "rules.json 版本 (\(pack.packVersion)) 与清单版本 (\(manifest.packVersion)) 不一致"
            )
        }

        return VerifiedOTABundle(
            manifest: manifest,
            pack: pack,
            signatureEd25519: rawSignature,
            rulesData: payload.rulesData
        )
    }

    /// 规范化签名输入：仅接受 64 字节原始签名或 88 字符标准 Base64 编码的 64 字节签名。
    static func decodeEd25519Signature(_ data: Data) throws -> Data {
        if data.count == 64 {
            return data
        }
        if let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           text.count == 88,
           let decoded = Data(base64Encoded: text),
           decoded.count == 64 {
            return decoded
        }
        throw SpaceGuardError.signatureVerificationFailed(reason: "Ed25519 签名长度或编码格式非法")
    }

    /// 计算数据的 64 位小写十六进制 SHA-256 摘要。
    static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// 校验字符串是否为严格的 64 位小写十六进制摘要。
    private static func isLowercaseSHA256Hex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }
}
