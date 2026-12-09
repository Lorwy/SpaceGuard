import SpaceGuardCore
import Testing
@testable import SpaceGuardAI

struct NLQueryTests {
    @Test func chineseQueryProducesOnlyExactTypedConditions() throws {
        let result = try NLQueryParser.parse("查找缓存 且 至少占用2 GiB 且 最后修改超过30天 且 按修改时间从新到旧 且 最多10条").get()
        #expect(result.target == .category(.userLibraryCache))
        #expect(result.minimumAllocatedBytes == 2_147_483_648)
        #expect(result.modifiedMoreThanDays == 30)
        #expect(result.sort == .modifiedNewestFirst)
        #expect(result.limit == 10)
    }

    @Test func englishQueryIgnoresCaseAndOnlyUsesApprovedSorting() throws {
        let result = try NLQueryParser.parse(
            "  SHOW build artifacts AND using at least 3 GB and sort by allocated size descending and limit 5 "
        ).get()
        #expect(result.target == .category(.userDevBuildArtifact))
        #expect(result.minimumAllocatedBytes == 3_000_000_000)
        #expect(result.modifiedMoreThanDays == nil)
        #expect(result.sort == .allocatedBytesDescending)
        #expect(result.limit == 5)
    }

    @Test func documentsSimpleDefaultsAndDifferentNodeAndCategorySemantics() throws {
        let result = try NLQueryParser.parse("列出 目录").get()
        #expect(result.target == .node(.directory))
        #expect(result.minimumAllocatedBytes == nil && result.modifiedMoreThanDays == nil)
        #expect(result.sort == .allocatedBytesDescending)
        #expect(result.limit == 20)
        #expect(try NLQueryParser.parse("list files").get().target == .node(.regularFile))
        #expect(try NLQueryParser.parse("显示日志").get().target == .category(.userLibraryLogs))
    }

    @Test(arguments: [
        "删除临时文件", "查找缓存然后保存结果", "查找文件且不要删除",
        "列出目录然后执行命令", "查找缓存并写入摘要", "list files and delete them",
        "list folders and then save a copy", "find logs and run a command", "show files and rename a document"
    ])
    func mixedOrMutatingIntentReturnsNoPartialPlan(phrase: String) {
        #expect(NLQueryParser.parse(phrase) == .failure(.readOnlyOnly))
    }

    @Test(arguments: [
        "查找缓存或者日志", "列出文件且", "查找缓存且 limit 2",
        "显示缓存的真实内容", "find cache files and include contents",
        "list files and sort by nickname", "list files with task label", "find logs and not caches",
        "find logs and limit 8 then also show folders", "list files\nshow logs",
        "find logs and and limit 2", "list files and"
    ])
    func unknownOrPartiallyParsedInputIsRejectedWhole(phrase: String) {
        #expect(NLQueryParser.parse(phrase) == .failure(.unsupportedQuery))
    }

    @Test(arguments: [
        "list files and limit 2 and limit 2", "find logs and sort by most recently modified and sort by allocated size descending",
        "查找缓存且至少占用2GB且至少占用3GB", "显示日志且最后修改超过10天且最后修改超过30天"
    ])
    func repeatedFieldsHaveNoOverrideSemantics(phrase: String) {
        #expect(NLQueryParser.parse(phrase) == .failure(.conflictingCondition))
    }

    @Test(arguments: [
        "list files and limit 0", "list files and limit 101", "list files and using at least 0 GB",
        "list files and using at least 1 buckets", "list files and using at least 1.5 GB",
        "list files and using at least 18446744073709551615 KiB", "list files and using at least 18446744073709551616 B",
        "list files and modified more than 36501 days ago", "显示文件且最后修改超过0天", "显示文件且最多二十条"
    ])
    func invalidUnitValueAndOverflowCannotBeCoerced(phrase: String) {
        #expect(NLQueryParser.parse(phrase) == .failure(.invalidValue))
    }

    @Test func maximumAllowedValuesAndExactStorageUnitSemantics() throws {
        let english = try NLQueryParser.parse(
            "find files and using at least 1 KB and modified more than 36500 days ago and limit 100"
        ).get()
        #expect(english.minimumAllocatedBytes == 1_000)
        #expect(english.modifiedMoreThanDays == 36_500)
        #expect(english.limit == 100)
        let chinese = try NLQueryParser.parse("筛选开发构建产物且至少占用1KiB").get()
        #expect(chinese.target == .category(.userDevBuildArtifact))
        #expect(chinese.minimumAllocatedBytes == 1_024)
    }

    @Test func limitsRawUtf8AndClauseCountBeforeWorkingOnGrammar() {
        #expect(NLQueryParser.parse("  \t  ") == .failure(.empty))
        #expect(NLQueryParser.parse(String(repeating: " ", count: 256)) == .failure(.empty))
        #expect(NLQueryParser.parse(String(repeating: " ", count: 257)) == .failure(.inputTooLong))
        #expect(NLQueryParser.parse(String(repeating: "界", count: 86)) == .failure(.inputTooLong))
        #expect(NLQueryParser.parse(
            "列出缓存且最多1条且最多2条且最多3条且最多4条且最多5条"
        ) == .failure(.tooManyConditions))
    }

    @Test func fixedLocalizedMessagesDoNotRetainOrEchoUnknownInput() {
        let suppliedLabel = "私人示例标签"
        let outcome = NLQueryParser.parse("查找文件且按\(suppliedLabel)分组")
        guard case let .failure(error) = outcome else {
            Issue.record("未识别的条件必须拒绝")
            return
        }
        #expect(error == .unsupportedQuery)
        #expect(!error.message(locale: .zhHans).contains(suppliedLabel))
        #expect(!error.message(locale: .en).contains(suppliedLabel))
        #expect(NLQueryFailure.readOnlyOnly.message(locale: .zhHans).contains("只读"))
        #expect(NLQueryFailure.readOnlyOnly.message(locale: .en).contains("read-only"))
        #expect(error.message(locale: .zhHans) != error.message(locale: .en))
    }
}
