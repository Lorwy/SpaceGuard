import CoreFoundation
import Foundation
import SpaceGuardCore

/// 单一 JSON 入口供内置资源和未来的已验签载荷使用。解析不读取文件，不解释或执行文本。
public enum RulePackParser {
    public static func parse(_ data: Data, source: RuleSource) throws -> DeclarativeRulePack {
        // 系统 JSON 解析器可自动识别其他编码；拒绝原始 NUL，确保键检查与解析使用同一 UTF-8 语义。
        guard !data.isEmpty, data.count <= 262_144, !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw invalid("规则包必须是有界的 UTF-8 JSON")
        }
        try UniqueJSONKeys.check(data)
        guard let document = try? JSONSerialization.jsonObject(with: data) else {
            throw invalid("规则包 JSON 无效")
        }
        let envelope = try object(document, required: ["schemaVersion", "packVersion", "rules"])
        try requireVersionOne(envelope["schemaVersion"])
        let version = try token(envelope["packVersion"])
        guard let entries = envelope["rules"] as? [Any], entries.count <= 256 else {
            throw invalid("规则列表无效或超出数量上限")
        }
        var ids: Set<String> = []
        let rules = try entries.map { entry in
            let rule = try parseRule(entry, version: version, source: source)
            guard ids.insert(rule.id).inserted else { throw invalid("规则标识重复") }
            return rule
        }
        return DeclarativeRulePack(source: source, schemaVersion: 1, packVersion: version, rules: rules)
    }

    private static func parseRule(_ entry: Any, version: String, source: RuleSource) throws -> CleanupRuleDefinition {
        let item = try object(
            entry,
            required: ["id", "schemaVersion", "packVersion", "title_i18n", "notes_i18n", "category",
                       "match", "regenerable", "risk", "defaultSelected"],
            optional: ["owner"]
        )
        try requireVersionOne(item["schemaVersion"])
        let ruleVersion = try token(item["packVersion"])
        guard ruleVersion == version else { throw invalid("条目版本与规则包版本不一致") }
        let selector = try object(item["match"], required: ["path", "scope", "entryType"])
        guard let path = selector["path"] as? String, RulePath.isValidSelector(path) else {
            throw invalid("匹配路径须为规范的绝对路径或用户根相对路径")
        }
        let category: RuleCategory = try code(item["category"])
        let risk: RiskLevel = try code(item["risk"])
        let regenerable = try flag(item["regenerable"])
        let selects = try flag(item["defaultSelected"])
        guard risk != .r1 || (regenerable && category == .cache) else {
            throw invalid("R1 规则必须声明为可再生缓存")
        }
        guard !selects || risk.allowsDefaultSelection else {
            throw invalid("只有 R1 规则可请求默认勾选")
        }
        return try CleanupRuleDefinition(
            id: token(item["id"]), schemaVersion: 1, packVersion: ruleVersion,
            title: localized(item["title_i18n"]), notes: localized(item["notes_i18n"]),
            owner: item["owner"].map { try token($0) }, category: category,
            match: RuleSelector(path: path, scope: code(selector["scope"]), entryType: code(selector["entryType"])),
            regenerable: regenerable, risk: risk, defaultSelected: source != .ota && selects
        )
    }

    private static func object(
        _ value: Any?, required: Set<String>, optional: Set<String> = []
    ) throws -> [String: Any] {
        guard let object = value as? [String: Any],
              required.isSubset(of: object.keys),
              object.keys.allSatisfy({ required.contains($0) || optional.contains($0) }) else {
            throw invalid("规则对象缺少必填字段或包含未支持字段")
        }
        return object
    }

    private static func requireVersionOne(_ value: Any?) throws {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), number == NSNumber(value: 1) else {
            throw invalid("不支持的规则 Schema 版本")
        }
    }

    private static func flag(_ value: Any?) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw invalid("布尔规则字段无效")
        }
        return number.boolValue
    }

    private static func localized(_ value: Any?) throws -> [String: String] {
        guard let strings = value as? [String: String], strings.count <= 16,
              strings["zh-Hans"] != nil, strings["en"] != nil,
              strings.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  && $0.utf8.count <= 2_048 && !$0.utf8.contains(0) }) else {
            throw invalid("缺少有效的简体中文或英文规则文案")
        }
        for key in strings.keys { _ = try token(key) }
        return strings
    }

    private static func token(_ value: Any?) throws -> String {
        guard let string = value as? String, (1...128).contains(string.utf8.count),
              string.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else {
            throw invalid("规则标识、语言或版本不是受支持的标记")
        }
        return string
    }

    private static func code<T: RawRepresentable>(_ value: Any?) throws -> T where T.RawValue == String {
        guard let string = value as? String, let result = T(rawValue: string) else {
            throw invalid("枚举规则字段无效")
        }
        return result
    }
}

private func invalid(_ reason: String) -> SpaceGuardError { .invalidRulePack(reason: reason) }

/// Foundation 解码前先拒绝同一对象的重复键和过深嵌套；语法和数值仍由系统 JSON 解析器验证。
private enum UniqueJSONKeys {
    private struct Level {
        let end: UInt8
        var keys: Set<String> = []
    }

    static func check(_ data: Data) throws {
        let bytes = Array(data)
        var levels: [Level] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 123, 91:
                guard levels.count < 16 else { throw invalid("规则 JSON 嵌套过深") }
                levels.append(Level(end: byte == 123 ? 125 : 93))
            case 125, 93:
                guard levels.popLast()?.end == byte else { throw invalid("规则 JSON 括号不匹配") }
            case 34:
                let start = index
                index = try endOfString(bytes, after: index)
                var next = index + 1
                while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58 {
                    guard levels.last?.end == 125,
                          let decoded = try? JSONSerialization.jsonObject(
                            with: Data(bytes[start...index]), options: .fragmentsAllowed
                          ),
                          let key = decoded as? String,
                          levels[levels.count - 1].keys.insert(key).inserted else {
                        throw invalid("规则 JSON 中存在重复或无效的对象键")
                    }
                }
            default:
                break
            }
            index += 1
        }
        guard levels.isEmpty else { throw invalid("规则 JSON 未闭合") }
    }

    private static func endOfString(_ bytes: [UInt8], after opening: Int) throws -> Int {
        var index = opening + 1
        while index < bytes.count {
            if bytes[index] == 34 { return index }
            index += bytes[index] == 92 ? 2 : 1
        }
        throw invalid("规则 JSON 字符串未闭合")
    }
}
