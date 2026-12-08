import Foundation
import SpaceGuardCore

/// Protocol v1 请求构建与响应强校验编解码器。
public enum ProtocolV1Codec {
    /// 构建严格脱敏的 Protocol v1 请求信封。
    /// - Parameters:
    ///   - rawPath: 原始目标路径（仅支持绝对路径或 `~/...`）。
    ///   - homeDirectory: 当前用户主目录绝对路径，用于执行 `~` 前缀脱敏与校验。
    ///   - locale: 当前界面语言标识。
    ///   - nodeType: 条目类型。
    ///   - allocatedBytes: 实际磁盘占用字节数。
    ///   - logicalBytes: 逻辑字节数。
    ///   - fileCount: 包含文件数量。
    ///   - extensionHistogram: 扩展名计数分布。
    ///   - sampleEntries: 子项名称列表（自动清洗并截断至最多 20 项，绝不含路径分隔符）。
    ///   - timestamps: 四时间维度集合。
    ///   - gitStatusSummary: 可选 Git 状态摘要。
    /// - Returns: 已脱敏且 `fileContentsRead == false` 的请求信封。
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
        let maskedPath = try maskAndValidatePath(rawPath, homeDirectory: homeDirectory)
        let sanitizedEntries = sanitizeSampleEntries(sampleEntries)
        let safeFileCount = max(0, fileCount)

        return AIRequestEnvelopeV1(
            locale: locale,
            maskedPath: maskedPath,
            nodeType: nodeType,
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes,
            fileCount: safeFileCount,
            extensionHistogram: extensionHistogram,
            sampleEntries: sanitizedEntries,
            timestamps: timestamps,
            gitStatusSummary: gitStatusSummary
        )
    }

    /// 将路径中的用户主目录前缀强制脱敏为 `~`，并拒绝任何非法字符或未脱敏用户目录泄漏。
    public static func maskAndValidatePath(_ rawPath: String, homeDirectory: String) throws -> String {
        guard !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawPath.contains("\0"),
              !rawPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AIInterpreterError.invalidInputPath(reason: "路径为空、含 NUL 字节或控制字符")
        }

        let denylist = HardcodedDenylist(homeDirectory: homeDirectory)
        guard let normalizedHome = denylist.homeDirectory,
              let normalizedTarget = denylist.normalizePath(rawPath) else {
            throw AIInterpreterError.invalidInputPath(reason: "无法规范化路径或主目录配置无效")
        }

        let masked: String
        if normalizedTarget == normalizedHome {
            masked = "~"
        } else if normalizedTarget.hasPrefix(normalizedHome + "/") {
            masked = "~" + String(normalizedTarget.dropFirst(normalizedHome.count))
        } else {
            masked = normalizedTarget
        }

        // 防止路径中残留未脱敏的真实用户主目录或 `/Users/<username>` 片段
        let homeComponents = URL(fileURLWithPath: normalizedHome).pathComponents
        if masked.contains(normalizedHome) {
            throw AIInterpreterError.invalidInputPath(reason: "脱敏后路径仍包含真实用户主目录")
        }
        if homeComponents.count >= 3, homeComponents[1] == "Users" {
            let userPrefix = "/Users/" + homeComponents[2]
            if masked == userPrefix || masked.hasPrefix(userPrefix + "/") {
                throw AIInterpreterError.invalidInputPath(reason: "脱敏后路径仍包含未脱敏的用户名路径")
            }
        }

        return masked
    }

    /// 清洗抽样条目名称：仅保留纯文件名，移除空项与含路径分隔符/控制字符的条目，并限制最多 20 项。
    public static func sanitizeSampleEntries(_ entries: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(entries.count, 20))
        for raw in entries {
            guard result.count < 20 else { break }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("\0"),
                  !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                continue
            }
            let component = URL(fileURLWithPath: trimmed).lastPathComponent
            guard !component.isEmpty, component != "/", component != ".", component != ".." else {
                continue
            }
            result.append(component)
        }
        return result
    }

    /// 将 Protocol v1 请求信封编码为 UTF-8 JSON 数据。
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

    /// 将 Protocol v1 请求信封编码为可读 JSON 字符串（用于发送前折叠预览）。
    public static func encodeRequestEnvelopeJSONString(_ envelope: AIRequestEnvelopeV1) throws -> String {
        let data = try encodeRequestEnvelope(envelope, prettyPrinted: true)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AIInterpreterError.invalidResponseJSON(reason: "请求信封 UTF-8 编码失败")
        }
        return text
    }

    /// 对 AI 响应 JSON 数据执行强校验解码，拒绝缺失字段、非法枚举、越界置信度及错误 Schema 版本。
    public static func decodeResponse(_ data: Data) throws -> AIResponseSchemaV1 {
        guard !data.isEmpty,
              !data.contains(0),
              String(data: data, encoding: .utf8) != nil else {
            throw AIInterpreterError.invalidResponseJSON(reason: "响应体为空或非合法 UTF-8 JSON")
        }
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(AIResponseSchemaV1.self, from: data)
        } catch let error as AIInterpreterError {
            throw error
        } catch {
            throw AIInterpreterError.invalidResponseJSON(reason: error.localizedDescription)
        }
    }

    /// 对 AI 响应 JSON 字符串执行强校验解码。
    public static func decodeResponse(from jsonString: String) throws -> AIResponseSchemaV1 {
        guard let data = jsonString.data(using: .utf8) else {
            throw AIInterpreterError.invalidResponseJSON(reason: "响应字符串无法转换为 UTF-8 数据")
        }
        return try decodeResponse(data)
    }
}
