import Foundation
import SpaceGuardCore

/// 解析器只产出对既有索引的筛选数据，不代表扫描、读取内容或执行任何操作的授权。
package enum NLQueryTarget: Sendable, Equatable {
    case node(FileEntryType)
    case category(AIPathCategory)
}

package enum NLQuerySort: Sendable, Equatable {
    case allocatedBytesDescending
    case modifiedNewestFirst
}

/// 严格语法的只读计划，不含路径、命令、原文或自由拼接字段。
package struct NLQueryPlan: Sendable, Equatable {
    package let target: NLQueryTarget
    package let minimumAllocatedBytes: UInt64?
    package let modifiedMoreThanDays: Int?
    package let sort: NLQuerySort
    package let limit: Int

    fileprivate init(
        target: NLQueryTarget, minimumAllocatedBytes: UInt64?, modifiedMoreThanDays: Int?,
        sort: NLQuerySort, limit: Int
    ) {
        self.target = target
        self.minimumAllocatedBytes = minimumAllocatedBytes
        self.modifiedMoreThanDays = modifiedMoreThanDays
        self.sort = sort
        self.limit = limit
    }
}

package enum NLQueryFailure: Error, Sendable, Equatable {
    case empty
    case inputTooLong
    case readOnlyOnly
    case unsupportedQuery
    case conflictingCondition
    case invalidValue
    case tooManyConditions

    package func message(locale: AILocale) -> String {
        switch (self, locale) {
        case (.empty, .zhHans): return "请输入要查找的内容。"
        case (.inputTooLong, .zhHans): return "输入过长，请缩短查询。"
        case (.readOnlyOnly, .zhHans): return "这里只支持只读筛选，不支持删除、写入或运行命令。"
        case (.unsupportedQuery, .zhHans): return "暂不支持这个筛选。试试「列出缓存且最多10条」。"
        case (.conflictingCondition, .zhHans): return "同一筛选条件不能重复设置。"
        case (.invalidValue, .zhHans): return "请检查数字、单位和取值范围；最多100条。"
        case (.tooManyConditions, .zhHans): return "最多可组合4个筛选条件。"
        case (.empty, .en): return "Enter what you want to find."
        case (.inputTooLong, .en): return "The query is too long. Try a shorter request."
        case (.readOnlyOnly, .en): return "Only read-only filters are supported. Deleting, writing, and running commands are not supported."
        case (.unsupportedQuery, .en): return "That filter is not supported. Try “list caches and limit 10”."
        case (.conflictingCondition, .en): return "Each filter can appear only once."
        case (.invalidValue, .en): return "Check the number, unit, and allowed range. The result limit is 100."
        case (.tooManyConditions, .en): return "Use at most four filter conditions."
        }
    }
}

package enum NLQueryParser {
    private static let maximumInputBytes = 256
    private static let maximumConditions = 4
    private static let maximumLimit = 100
    private static let maximumAgeDays = 36_500

    /// 支持「查找缓存且至少占用2GiB且最多10条」和同一白名单的英文形式。
    /// 大小是占用字节下限（含等于），最后修改时间是距求值时刻严格超过给定天数。
    /// 缺省按占用从高到低取前 20 条。这里只生成计划，不在此处选择时钟或读取数据。
    package static func parse(_ input: String) -> Result<NLQueryPlan, NLQueryFailure> {
        // 限制原始 UTF-8：归一化之前先拒绝超长输入，不展开整个字符串。
        guard input.utf8.prefix(maximumInputBytes + 1).count <= maximumInputBytes else {
            return .failure(.inputTooLong)
        }
        let normalized = input.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ").lowercased()
        guard !normalized.isEmpty else { return .failure(.empty) }
        if containsExplicitChangeRequest(normalized) { return .failure(.readOnlyOnly) }
        guard normalized.unicodeScalars.allSatisfy(isGrammarScalar) else { return .failure(.unsupportedQuery) }

        do {
            return .success(try parseStatement(normalized))
        } catch {
            return .failure(error)
        }
    }

    private static func parseStatement(_ text: String) throws(NLQueryFailure) -> NLQueryPlan {
        let language: Language = chinesePrefixes.contains(where: { text.hasPrefix($0) }) ? .chinese : .english
        let separator = language == .chinese ? "且" : " and "
        let pieces = text.components(separatedBy: separator).map(trim)
        guard let heading = pieces.first else { throw .unsupportedQuery }
        guard pieces.count <= maximumConditions + 1 else { throw .tooManyConditions }
        guard let target = language.target(from: heading) else { throw .unsupportedQuery }

        var builder = FilterBuilder()
        for piece in pieces.dropFirst() {
            try builder.add(parseCondition(piece, language: language))
        }
        return NLQueryPlan(
            target: target,
            minimumAllocatedBytes: builder.bytes,
            modifiedMoreThanDays: builder.age,
            sort: builder.sort ?? .allocatedBytesDescending,
            limit: builder.limit ?? 20
        )
    }

    private static let chinesePrefixes = ["查找", "列出", "显示", "筛选"]
    private static let englishPrefixes = ["find ", "list ", "show ", "filter "]

    private static let chineseChangeTerms = [
        "删除", "删掉", "清空", "清理", "移除", "丢进废纸篓", "移到废纸篓", "粉碎",
        "写入", "改写", "保存", "复制", "覆盖", "改名", "重命名", "修改文件", "修改内容", "修改权限",
        "运行", "执行"
    ]
    private static let englishChangeWords: Set<String> = [
        "delete", "remove", "erase", "cleanup", "clean", "trash", "empty", "purge", "rm",
        "write", "overwrite", "save", "rename", "move", "copy", "modify", "truncate", "chmod",
        "run", "execute", "launch"
    ]

    /// 这些关键词只选择较明确的拒绝文案；是否接受请求仍完全由整句白名单语法决定。
    private static func containsExplicitChangeRequest(_ text: String) -> Bool {
        if chineseChangeTerms.contains(where: { text.contains($0) }) { return true }
        return text.unicodeScalars.split {
            !(97...122).contains($0.value)
        }.contains { word in
            englishChangeWords.contains(String(String.UnicodeScalarView(word)))
        }
    }

    private static func isGrammarScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 32, 46, 48...57, 97...122, 0x4E00...0x9FFF: return true
        default: return false
        }
    }

    private enum Language {
        case chinese, english

        func target(from header: String) -> NLQueryTarget? {
            let prefixes = self == .chinese ? chinesePrefixes : englishPrefixes
            guard let verb = prefixes.first(where: { header.hasPrefix($0) }) else { return nil }
            let subject = trim(String(header.dropFirst(verb.count)))
            switch (self, subject) {
            case (.chinese, "文件"), (.english, "files"): return .node(.regularFile)
            case (.chinese, "目录"), (.english, "folders"): return .node(.directory)
            case (.chinese, "缓存"), (.english, "caches"): return .category(.userLibraryCache)
            case (.chinese, "日志"), (.english, "logs"): return .category(.userLibraryLogs)
            case (.chinese, "开发构建产物"), (.english, "build artifacts"): return .category(.userDevBuildArtifact)
            default: return nil
            }
        }
    }

    private enum Condition {
        case bytes(UInt64)
        case age(Int)
        case sort(NLQuerySort)
        case limit(Int)
    }

    private struct FilterBuilder {
        var bytes: UInt64?
        var age: Int?
        var sort: NLQuerySort?
        var limit: Int?

        mutating func add(_ condition: Condition) throws(NLQueryFailure) {
            switch condition {
            case let .bytes(value): try Self.assign(value, to: &bytes)
            case let .age(value): try Self.assign(value, to: &age)
            case let .sort(value): try Self.assign(value, to: &sort)
            case let .limit(value): try Self.assign(value, to: &limit)
            }
        }

        private static func assign<T>(_ value: T, to slot: inout T?) throws(NLQueryFailure) {
            guard slot == nil else { throw .conflictingCondition }
            slot = value
        }
    }

    private static func parseCondition(_ text: String, language: Language) throws(NLQueryFailure) -> Condition {
        switch (language, text) {
        case (.chinese, "按占用从大到小"), (.english, "sort by allocated size descending"):
            return .sort(.allocatedBytesDescending)
        case (.chinese, "按修改时间从新到旧"), (.english, "sort by most recently modified"):
            return .sort(.modifiedNewestFirst)
        default:
            break
        }

        switch language {
        case .chinese:
            if let raw = after("至少占用", in: text) { return .bytes(try bytes(raw)) }
            if let raw = after("最后修改超过", in: text) {
                return .age(try bounded(raw, suffixes: ["天"], maximum: maximumAgeDays))
            }
            if let raw = after("最多", in: text) {
                return .limit(try bounded(raw, suffixes: ["条"], maximum: maximumLimit))
            }
        case .english:
            if let raw = after("using at least ", in: text) { return .bytes(try bytes(raw)) }
            if let raw = after("modified more than ", in: text) {
                return .age(try bounded(raw, suffixes: ["day ago", "days ago"], maximum: maximumAgeDays))
            }
            if let raw = after("limit ", in: text) {
                guard !raw.contains(" ") else { throw .unsupportedQuery }
                return .limit(try bounded(raw, suffixes: [""], maximum: maximumLimit))
            }
        }
        throw .unsupportedQuery
    }

    private static func after(_ prefix: String, in text: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        return trim(String(text.dropFirst(prefix.count)))
    }

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }

    private static let unitMultipliers: [String: UInt64] = [
        "b": 1,
        "kb": 1_000, "mb": 1_000_000, "gb": 1_000_000_000, "tb": 1_000_000_000_000,
        "kib": 1 << 10, "mib": 1 << 20, "gib": 1 << 30, "tib": 1 << 40
    ]

    private static func bytes(_ raw: String) throws(NLQueryFailure) -> UInt64 {
        let (count, unit) = try positiveIntegerAndSuffix(raw)
        guard let multiplier = unitMultipliers[unit] else { throw .invalidValue }
        let (value, overflow) = count.multipliedReportingOverflow(by: multiplier)
        guard !overflow else { throw .invalidValue }
        return value
    }

    private static func bounded(_ raw: String, suffixes: [String], maximum: Int) throws(NLQueryFailure) -> Int {
        let (count, suffix) = try positiveIntegerAndSuffix(raw)
        guard suffixes.contains(suffix), count <= UInt64(maximum) else { throw .invalidValue }
        return Int(count)
    }

    private static func positiveIntegerAndSuffix(_ raw: String) throws(NLQueryFailure) -> (UInt64, String) {
        let digits = raw.utf8.prefix(while: { (48...57).contains($0) })
        guard let count = UInt64(String(decoding: digits, as: UTF8.self)), count > 0 else { throw .invalidValue }
        let suffix = String(decoding: raw.utf8.dropFirst(digits.count), as: UTF8.self)
        return (count, trim(suffix))
    }
}
