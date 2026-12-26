import Foundation

/// 跨模块结构化国际化消息契约：
/// 底层引擎（`SpaceGuardCore` / `SpaceGuardScanner` / `SpaceGuardUninstaller`）仅发射稳定语义 `key` 与动态参数，
/// 不持有任何多语言文案分支；应用层统一通过 `Localizable.xcstrings` 查表渲染，便于社区无缝扩展任意语言。
public struct LocalizedMessage: Sendable, Equatable, Hashable, Codable {
    /// 对应 `Localizable.xcstrings` 中的词条键（如 `"uninstall.artifact.preferences"`）。
    public let key: String
    /// 按位置替换 `{0}`、`{1}`… 占位符的动态参数（例如目录名、数量、路径）。
    public let arguments: [String]
    /// 词典未命中或纯无 UI 场景（如命令行/底层日志）时的兜底可读文本。
    public let fallback: String

    public init(
        key: String,
        arguments: [String] = [],
        fallback: String = ""
    ) {
        self.key = key
        self.arguments = arguments
        self.fallback = fallback
    }

    /// 创建一个原样透传动态文本的直出消息（例如文件名、系统路径等无需翻译的标识符）。
    public static func literal(_ text: String) -> LocalizedMessage {
        LocalizedMessage(key: "", arguments: [], fallback: text)
    }

    /// 用给定模板按 `{0}`、`{1}`… 顺序安全替换占位符（零 C `format` 崩溃风险，支持译文自由调整语序）。
    public func render(template: String) -> String {
        guard !arguments.isEmpty else { return template }
        var output = template
        for (index, argument) in arguments.enumerated() {
            output = output.replacingOccurrences(of: "{\(index)}", with: argument)
        }
        return output
    }
}
