import Foundation

/// 仅采用 SpaceGuard 仓库预设的协议；不表示系统已注册该 Scheme 或另一 App 已实现。
enum CompanionSpaceGuardTab: String, CaseIterable, Sendable {
    case overview, radar, growth, clean, uninstall
}

/// 只保存协议的本地路径文字。没有解析磁盘路径、读取内容或授予权限的 API。
struct CompanionTargetReference: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    fileprivate let text: String

    init(localPathText: String) throws {
        guard localPathText.utf8.count <= 4_096, localPathText.hasPrefix("/"),
              !localPathText.hasPrefix("//"),
              !localPathText.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CompanionWireError.invalidReference
        }
        text = localPathText
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // 绑定精确文字，不把不同 Unicode 写法误作同一授权对象。
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    var description: String { "<CompanionTargetReference>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

enum CompanionRoute: Equatable, Sendable {
    case openSpaceGuard(tab: CompanionSpaceGuardTab, target: CompanionTargetReference?)
    case photoHarborSimilarScan(target: CompanionTargetReference)
}

/// 错误不得携带原始协议字符串或目标文字。
enum CompanionWireError: Error, Equatable, Sendable {
    case invalidFormat
    case unsupportedRoute
    case invalidParameters
    case invalidReference
    case sizeLimit
}

/// 构建与解析均为纯内存操作；`source` 只是格式字段，不是对方身份或授权凭据。
enum CompanionURLCodec {
    private static let maximumWireBytes = 13_000
    private static let unreservedValue = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func decode(_ wireText: String) throws -> CompanionRoute {
        guard wireText.utf8.count <= maximumWireBytes else { throw CompanionWireError.sizeLimit }
        // 只接受已经编码的输入；不让 Foundation 自动改写不符合协议的原始文字。
        guard let syntax = URL(string: wireText, encodingInvalidCharacters: false),
              let parts = URLComponents(url: syntax, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme, let action = parts.host,
              parts.percentEncodedPath.isEmpty, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil else {
            throw CompanionWireError.invalidFormat
        }
        switch (scheme, action) {
        case ("spaceguard", "open"):
            let values = try parameters(parts.queryItems, required: ["source", "tab"], optional: ["path"])
            guard values["source"] == "photoharbor", let tabName = values["tab"],
                  let tab = CompanionSpaceGuardTab(rawValue: tabName) else {
                throw CompanionWireError.invalidParameters
            }
            return try .openSpaceGuard(tab: tab, target: values["path"].map(CompanionTargetReference.init(localPathText:)))
        case ("photoharbor", "scan"):
            let values = try parameters(parts.queryItems, required: ["source", "mode", "path"])
            guard values["source"] == "spaceguard", values["mode"] == "similar", let path = values["path"] else {
                throw CompanionWireError.invalidParameters
            }
            return try .photoHarborSimilarScan(target: CompanionTargetReference(localPathText: path))
        default:
            throw CompanionWireError.unsupportedRoute
        }
    }

    /// 返回未执行的协议文本。
    static func encode(_ route: CompanionRoute) throws -> String {
        var parts = URLComponents()
        let fields: [(String, String)]
        switch route {
        case let .openSpaceGuard(tab, reference):
            parts.scheme = "spaceguard"
            parts.host = "open"
            let parameters = [("tab", tab.rawValue), ("source", "photoharbor")]
            fields = parameters + (reference.map { [("path", $0.text)] } ?? [])
        case let .photoHarborSimilarScan(reference):
            parts.scheme = "photoharbor"
            parts.host = "scan"
            fields = [("path", reference.text), ("mode", "similar"), ("source", "spaceguard")]
        }
        // 对参数值单独编码；保留文件名中的空格、加号、百分号及多语言文字。
        parts.percentEncodedQuery = try fields.map { key, value in
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: unreservedValue) else {
                throw CompanionWireError.invalidParameters
            }
            return key + "=" + encoded
        }.joined(separator: "&")
        guard let result = parts.string else { throw CompanionWireError.invalidFormat }
        guard result.utf8.count <= maximumWireBytes else { throw CompanionWireError.sizeLimit }
        return result
    }

    private static func parameters(
        _ items: [URLQueryItem]?, required: Set<String>, optional: Set<String> = []
    ) throws -> [String: String] {
        guard let items, required.count <= items.count, items.count <= required.count + optional.count else {
            throw CompanionWireError.invalidParameters
        }
        var values: [String: String] = [:]
        for item in items {
            guard required.contains(item.name) || optional.contains(item.name),
                  let value = item.value, !value.isEmpty,
                  values.updateValue(value, forKey: item.name) == nil else {
                throw CompanionWireError.invalidParameters
            }
        }
        guard required.isSubset(of: values.keys) else { throw CompanionWireError.invalidParameters }
        return values
    }
}
