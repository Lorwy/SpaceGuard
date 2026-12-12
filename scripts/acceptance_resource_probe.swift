import Foundation

/// 只验证解包后的真实资源加载路径与中英文词条，不初始化应用界面和用户偏好。
@main
enum AcceptanceResourceProbe {
    static func main() throws {
        let expected = try require(Bundle.main.resourceURL)
        let packaged = Bundle.module
        guard packaged.bundleURL.deletingLastPathComponent().standardizedFileURL.path == expected.standardizedFileURL.path else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let catalog = LocalizedCatalog.load()
        guard !catalog.allKeys.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let keys = [
            "app.name",
            "app.readonly.badge",
            "nav.overview.title",
            "nav.radar.title",
            "nav.growth.title",
            "nav.clean.title",
            "nav.uninstall.title",
            "nav.leftovers.title",
            "nav.operations.title",
            "settings.title",
            "settings.button.open",
            "menubar.radar.not_enabled",
        ]
        for language in ["zh-Hans", "en"] {
            let missing = catalog.missingKeys(for: language)
            guard missing.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for key in keys {
                let value = catalog.string(forKey: key, localeIdentifier: language)
                guard catalog.allKeys.contains(key), !value.isEmpty, value != key else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        print("Bundle.module → Contents/Resources; LocalizedCatalog: \(catalog.allKeys.count) entries; checked \(keys.count) core/route keys; zh-Hans/en zero-missing smoke passed")
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}
