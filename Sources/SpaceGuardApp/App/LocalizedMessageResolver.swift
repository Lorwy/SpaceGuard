import Foundation
import SpaceGuardCore

extension LocalizedCatalog {
    /// 解析来自底层模块的 `LocalizedMessage`。
    func resolve(_ message: LocalizedMessage, localeIdentifier: String) -> String {
        format(
            key: message.key,
            arguments: message.arguments,
            localeIdentifier: localeIdentifier,
            fallback: message.fallback.isEmpty ? message.key : message.fallback
        )
    }
}

extension LocalizationController {
    /// 解析来自底层模块的 `LocalizedMessage`。
    func resolve(_ message: LocalizedMessage) -> String {
        catalog.resolve(message, localeIdentifier: effectiveLocaleIdentifier)
    }
}
