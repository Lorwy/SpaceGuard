import Foundation
import SpaceGuardCore

/// Protocol v1 请求构建与响应强校验编解码器（仅产出结构化类别与粗粒度统计，绝不泄漏真实目录或文件名）。
public enum ProtocolV1Codec {
    /// 受控允许透传的通用文件扩展名桶（其余一律归类为 `other`）
    private static let allowedExtensionBuckets: Set<String> = [
        "cache", "log", "tmp", "o", "a", "dylib", "swiftmodule",
        "json", "sqlite", "db", "bin", "tar", "gz", "zip"
    ]

    /// 构建严格结构化脱敏的 Protocol v1 请求信封。
    public static func buildRequestEnvelope(
        rawPath: String,
        homeDirectory: String,
        locale: AILocale,
        nodeType: FileEntryType,
        allocatedBytes: UInt64,
        logicalBytes: UInt64,
        fileCount: Int,
        extensionHistogram: [String: Int],
        sampleEntries: [String],
        timestamps: TimestampSet,
        gitStatusSummary: AIGitStatusSummary?
    ) throws -> AIRequestEnvelopeV1 {
        let maskedCategory = try classifyAndMaskPath(rawPath, homeDirectory: homeDirectory)
        let structuredHistogram = sanitizeExtensionHistogram(extensionHistogram)
        let structuredSamples = summarizeSampleEntryBuckets(
            sampleEntries: sampleEntries,
            fileCount: max(0, fileCount),
            allocatedBytes: allocatedBytes
        )
        let safeFileCount = max(0, fileCount)

        return AIRequestEnvelopeV1(
            locale: locale,
            maskedPath: maskedCategory.rawValue,
            nodeType: nodeType,
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes,
            fileCount: safeFileCount,
            extensionHistogram: structuredHistogram,
            sampleEntries: structuredSamples,
            timestamps: timestamps,
            gitStatusSummary: gitStatusSummary
        )
    }

    /// 公共路径验证与规范化 helper，避免重复逻辑。
    private static func normalizeTargetAndHome(
        _ rawPath: String,
        homeDirectory: String
    ) throws -> (normalizedTarget: String, normalizedHome: String) {
        guard !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawPath.contains("\0"),
              !rawPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AIInterpreterError.invalidInputPath(reason: "路径包含非法字符")
        }

        let denylist = HardcodedDenylist(homeDirectory: homeDirectory)
        guard let normalizedHome = denylist.homeDirectory,
              let normalizedTarget = denylist.normalizePath(rawPath) else {
            throw AIInterpreterError.invalidInputPath(reason: "路径规范化失败")
        }
        return (normalizedTarget, normalizedHome)
    }

    /// 仅在用户主目录直属首段生效的 Agent 工作区目录组件（全小写精确匹配）
    private static let agentWorkspaceRootSegments: Set<String> = [
        ".agent", ".codex", ".claude", ".gemini"
    ]

    /// 仅在已知用户主目录内按精确路径组件匹配的开发构建产物目录名（全小写精确匹配）
    private static let buildArtifactSegments: Set<String> = [
        "deriveddata", ".build", "target", "node_modules"
    ]

    /// 将输入路径映射为受控结构化路径类别（`AIPathCategory`），彻底剥离个人用户名、项目名与具体子目录名。
    /// 仅在已知 `homeDirectory` 边界内按精确路径组件匹配；系统路径、其他用户路径与越界穿越一律归类为 `.systemOrRootLocation`。
    public static func classifyAndMaskPath(_ rawPath: String, homeDirectory: String) throws -> AIPathCategory {
        let (normalizedTarget, normalizedHome) = try normalizeTargetAndHome(rawPath, homeDirectory: homeDirectory)
        guard normalizedHome != "/" else {
            return .systemOrRootLocation
        }

        if normalizedTarget == normalizedHome {
            return .userSubdirectory
        }
        guard normalizedTarget.hasPrefix(normalizedHome + "/") else {
            return .systemOrRootLocation
        }

        let rel = normalizedTarget.dropFirst(normalizedHome.count + 1)
        let segments = rel
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.lowercased() }

        if segments.count >= 2 && segments[0] == "library" {
            switch segments[1] {
            case "caches":
                return .userLibraryCache
            case "logs":
                return .userLibraryLogs
            case "containers":
                return .userLibraryContainer
            default:
                break
            }
        }
        if let first = segments.first, agentWorkspaceRootSegments.contains(first) {
            return .userAgentWorkspace
        }
        if segments.contains(where: { buildArtifactSegments.contains($0) }) {
            return .userDevBuildArtifact
        }
        return .userSubdirectory
    }

    /// 兼容调用的轻量脱敏辅助：仅做本地 `~` 规则路径规范化与校验（不用于外部 AI 请求体）。
    public static func maskPathForLocalRule(_ rawPath: String, homeDirectory: String) throws -> String {
        let (normalizedTarget, normalizedHome) = try normalizeTargetAndHome(rawPath, homeDirectory: homeDirectory)
        if normalizedTarget == normalizedHome {
            return "~"
        }
        if normalizedTarget.hasPrefix(normalizedHome + "/") {
            return "~" + String(normalizedTarget.dropFirst(normalizedHome.count))
        }
        return normalizedTarget
    }

    /// 仅保留受控扩展名桶，将任意非常规或自定义扩展名折叠为 `"other"`，最多保留 10 个桶。
    public static func sanitizeExtensionHistogram(_ raw: [String: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (ext, count) in raw where count > 0 {
            let normalized = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bucket = allowedExtensionBuckets.contains(normalized) ? normalized : "other"
            result[bucket, default: 0] += count
        }
        if result.count > 10 {
            let sorted = result.sorted { $0.value > $1.value }
            var bounded: [String: Int] = [:]
            for (index, pair) in sorted.enumerated() {
                if index < 9 {
                    bounded[pair.key] = pair.value
                } else {
                    bounded["other", default: 0] += pair.value
                }
            }
            return bounded
        }
        return result
    }

    /// 将样本条目压缩为有界、结构化的粗粒度统计标签（绝不发送任何真实文件名，最多 20 项）。
    public static func summarizeSampleEntryBuckets(
        sampleEntries: [String],
        fileCount: Int,
        allocatedBytes: UInt64
    ) -> [String] {
        let countBucket: String
        switch fileCount {
        case 0: countBucket = "files:0"
        case 1...10: countBucket = "files:1-10"
        case 11...100: countBucket = "files:11-100"
        case 101...1000: countBucket = "files:101-1000"
        default: countBucket = "files:1000+"
        }

        let sizeBucket: String
        switch allocatedBytes {
        case 0: sizeBucket = "size:0"
        case 1..<(10 * 1024 * 1024): sizeBucket = "size:<10MB"
        case (10 * 1024 * 1024)..<(500 * 1024 * 1024): sizeBucket = "size:10MB-500MB"
        default: sizeBucket = "size:500MB+"
        }

        let sampleCountBucket = "sample_bucket_count:\(min(sampleEntries.count, 20))"
        return [countBucket, sizeBucket, sampleCountBucket]
    }

    /// 将 Protocol v1 请求信封编码为确定性 UTF-8 JSON 数据（用于预览与实际发送使用同一字节序列）。
    public static func encodeRequestEnvelope(
        _ envelope: AIRequestEnvelopeV1,
        prettyPrinted: Bool = true
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        }
        return try encoder.encode(envelope)
    }

    /// 对 AI 响应 JSON 数据执行强校验解码，对外仅返回固定脱敏错误文案。
    public static func decodeResponse(_ data: Data) throws -> AIResponseSchemaV1 {
        guard !data.isEmpty,
              !data.contains(0),
              String(data: data, encoding: .utf8) != nil else {
            throw AIInterpreterError.invalidResponseJSON(reason: "响应体非合法 UTF-8 JSON")
        }
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(AIResponseSchemaV1.self, from: data)
        } catch let error as AIInterpreterError {
            throw error
        } catch {
            throw AIInterpreterError.invalidResponseJSON(reason: "响应结构校验失败")
        }
    }

    /// 对 AI 响应 JSON 字符串执行强校验解码。
    public static func decodeResponse(from jsonString: String) throws -> AIResponseSchemaV1 {
        guard let data = jsonString.data(using: .utf8) else {
            throw AIInterpreterError.invalidResponseJSON(reason: "响应文本编码无效")
        }
        return try decodeResponse(data)
    }
}
