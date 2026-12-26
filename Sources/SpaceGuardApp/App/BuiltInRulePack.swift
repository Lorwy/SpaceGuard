import Foundation
import SpaceGuardCore
import SpaceGuardRules

/// SpaceGuard 出厂内置声明式规则包（纯真实本机路径规则，全部 `defaultSelected: false`）。
enum BuiltInRulePack {
    static let version = "1.0.0-builtin"

    /// 解析出厂内置声明式规则包。
    static func load() throws -> DeclarativeRulePack {
        let entries: [[String: Any]] = [
            makeRule(
                id: "builtin.macos.user.caches",
                path: "~/Library/Caches",
                scope: "children",
                entryType: "directory",
                category: "cache",
                risk: "R1",
                regenerable: true,
                titleZH: "用户应用缓存目录",
                titleEN: "User App Caches",
                notesZH: "用户级应用缓存子目录，通常可由应用重建；实际清理前仍须核验覆盖与占用。",
                notesEN: "Per-user application cache subdirectories, typically regenerable after verification."
            ),
            makeRule(
                id: "builtin.macos.user.logs",
                path: "~/Library/Logs",
                scope: "children",
                entryType: "any",
                category: "maintenance",
                risk: "R0",
                regenerable: false,
                titleZH: "用户应用日志",
                titleEN: "User Application Logs",
                notesZH: "应用诊断日志目录或文件，仅作空间归因说明（R0 只读）。",
                notesEN: "Diagnostic logs for read-only space attribution (R0)."
            ),
            makeRule(
                id: "builtin.macos.xcode.derived_data",
                path: "~/Library/Developer/Xcode/DerivedData",
                scope: "children",
                entryType: "directory",
                category: "cache",
                risk: "R1",
                regenerable: true,
                titleZH: "Xcode 构建派生缓存",
                titleEN: "Xcode DerivedData",
                notesZH: "Xcode 编译中间产物目录，可在下次构建时重新生成。",
                notesEN: "Xcode intermediate build artifacts that regenerate on next build."
            ),
            makeRule(
                id: "builtin.macos.user.app_support",
                path: "~/Library/Application Support",
                scope: "children",
                entryType: "directory",
                category: "userData",
                risk: "R3",
                regenerable: false,
                titleZH: "用户应用支持数据",
                titleEN: "Application Support Data",
                notesZH: "可能包含数据库、配置与用户业务数据（R3 高风险），严禁未经核验删除。",
                notesEN: "May contain databases and user data (R3 high risk)."
            )
        ]

        let data = try JSONSerialization.data(
            withJSONObject: [
                "schemaVersion": 1,
                "packVersion": version,
                "rules": entries
            ],
            options: [.sortedKeys]
        )
        return try RulePackParser.parse(data, source: .builtIn)
    }

    /// 基于当前真实用户主目录与出厂内置规则构建 `RuleEngine`。
    static func makeEngine(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws -> RuleEngine {
        let pack = try load()
        return try RuleEngine(packs: [pack], homeDirectory: homeDirectory)
    }

    private static func makeRule(
        id: String,
        path: String,
        scope: String,
        entryType: String,
        category: String,
        risk: String,
        regenerable: Bool,
        titleZH: String,
        titleEN: String,
        notesZH: String,
        notesEN: String
    ) -> [String: Any] {
        [
            "id": id,
            "schemaVersion": 1,
            "packVersion": version,
            "title_i18n": ["zh-Hans": titleZH, "en": titleEN],
            "notes_i18n": ["zh-Hans": notesZH, "en": notesEN],
            "category": category,
            "risk": risk,
            "regenerable": regenerable,
            "defaultSelected": false,
            "match": [
                "path": path,
                "scope": scope,
                "entryType": entryType
            ]
        ]
    }
}
