import Foundation

/// 正向匹配只用明确提供的组件，不做 Unicode 或大小写折叠去扩大匹配面。
struct RulePath: Sendable, Equatable {
    let components: [Substring]

    init?(_ path: String) {
        guard path.utf8.count <= 4_096, path.hasPrefix("/") else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy(Self.isValidComponent) else { return nil }
        components = parts
    }

    static func isValidSelector(_ input: String) -> Bool {
        guard !input.contains(where: { "*?[]{}\\".contains($0) }) else { return false }
        if input.hasPrefix("~/") { return RulePath(String(input.dropFirst())) != nil }
        return RulePath(input) != nil
    }

    static func absoluteSelector(_ input: String, home: String) -> String {
        input.hasPrefix("~/") ? home + input.dropFirst() : input
    }

    func distance(from root: RulePath) -> Int? {
        guard components.count >= root.components.count,
              zip(components, root.components).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else {
            return nil
        }
        return components.count - root.components.count
    }

    private static func isValidComponent(_ component: Substring) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
