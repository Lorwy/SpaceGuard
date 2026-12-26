import Foundation
import Observation

/// 应用界面语言偏好（三态：跟随系统 / 简体中文 / English）。
enum AppLanguagePreference: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case en

    var id: String { rawValue }

    /// 对应的多语言选项显示名称 key。
    var displayKey: String {
        switch self {
        case .system:
            return "settings.language.system"
        case .zhHans:
            return "settings.language.zh_hans"
        case .en:
            return "settings.language.en"
        }
    }

    /// 根据系统首选语言列表解析当前生效的标准 Locale 标识符（仅输出 `"zh-Hans"` 或 `"en"`）。
    func resolvedLocaleIdentifier(
        systemLanguageCodes: [String] = Locale.preferredLanguages
    ) -> String {
        switch self {
        case .zhHans:
            return "zh-Hans"
        case .en:
            return "en"
        case .system:
            if let primary = systemLanguageCodes.first?.lowercased(),
               primary.hasPrefix("zh") {
                return "zh-Hans"
            }
            return "en"
        }
    }
}

/// 语言偏好持久化存储抽象，便于单元测试注入内存实现。
protocol LanguagePreferenceStore: Sendable {
    func loadPreference() -> AppLanguagePreference
    func savePreference(_ preference: AppLanguagePreference)
}

/// 基于内存的语言偏好存储，用于单元测试隔离验证。
final class InMemoryLanguagePreferenceStore: LanguagePreferenceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedPreference: AppLanguagePreference

    init(initial: AppLanguagePreference = .system) {
        self.storedPreference = initial
    }

    func loadPreference() -> AppLanguagePreference {
        lock.lock()
        defer { lock.unlock() }
        return storedPreference
    }

    func savePreference(_ preference: AppLanguagePreference) {
        lock.lock()
        defer { lock.unlock() }
        storedPreference = preference
    }
}

/// 基于 `UserDefaults` 的语言偏好持久化实现。
final class UserDefaultsLanguagePreferenceStore: LanguagePreferenceStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "SpaceGuard.LanguagePreference"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    func loadPreference() -> AppLanguagePreference {
        guard let rawValue = defaults.string(forKey: storageKey),
              let preference = AppLanguagePreference(rawValue: rawValue) else {
            return .system
        }
        return preference
    }

    func savePreference(_ preference: AppLanguagePreference) {
        defaults.set(preference.rawValue, forKey: storageKey)
    }
}

/// `.xcstrings` 词典解析结果，支持按有效 Locale 标识符同步查表与 `{0}` 占位符安全格式化，实现应用内即时语言切换。
struct LocalizedCatalog: Sendable {
    /// 进程内共享的只读默认词典（不可变值类型，零并发开销）。
    static let shared = LocalizedCatalog.load()

    let sourceLanguage: String
    private let translationsByKey: [String: [String: String]]

    init(sourceLanguage: String = "zh-Hans", translationsByKey: [String: [String: String]]) {
        self.sourceLanguage = sourceLanguage
        self.translationsByKey = translationsByKey
    }

    /// 将 SwiftUI `Locale` 映射为 `Localizable.xcstrings` 使用的标准化语言标识（支持未来社区新增语言）。
    static func normalizedLocaleIdentifier(from locale: Locale) -> String {
        let identifier = locale.identifier.lowercased()
        if identifier.hasPrefix("zh") {
            return "zh-Hans"
        }
        if let code = locale.language.languageCode?.identifier, !code.isEmpty {
            return code
        }
        return "en"
    }

    /// 从指定 Bundle 加载并解析多语言词典（默认读取 `Bundle.module`）。
    ///
    /// 跨工具链双格式兼容：
    /// 1. 优先读取 Xcode / SwiftPM 编译产出的标准 `*.lproj/Localizable.strings`（支持文本与二进制 plist 两种 `.strings` 格式）；
    /// 2. 若资源包保留了未编译的原始 `Localizable.xcstrings` JSON，则无缝回退解析 `.xcstrings`。
    static func load(from bundle: Bundle = .module) -> LocalizedCatalog {
        if let compiled = loadFromCompiledLprojStrings(in: bundle) {
            return compiled
        }
        return loadFromRawXCStringCatalog(in: bundle) ?? LocalizedCatalog(translationsByKey: [:])
    }

    /// 加载所有 `*.lproj/Localizable.strings`（兼容 Xcode String Catalog 编译产物，自动支持未来新增语言）。
    private static func loadFromCompiledLprojStrings(in bundle: Bundle) -> LocalizedCatalog? {
        let lprojURLs: [URL]
        if let discovered = bundle.urls(forResourcesWithExtension: "lproj", subdirectory: nil), !discovered.isEmpty {
            lprojURLs = discovered
        } else if let resourceRoot = bundle.resourceURL,
                  let entries = try? FileManager.default.contentsOfDirectory(
                      at: resourceRoot,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  ) {
            lprojURLs = entries.filter { $0.pathExtension.lowercased() == "lproj" }
        } else {
            return nil
        }

        var map: [String: [String: String]] = [:]
        var loadedLocales = Set<String>()
        for lprojURL in lprojURLs {
            let localeID = lprojURL.deletingPathExtension().lastPathComponent
            guard !localeID.isEmpty, localeID != "Base" else { continue }
            let stringsURL = lprojURL.appendingPathComponent("Localizable.strings")
            guard FileManager.default.fileExists(atPath: stringsURL.path),
                  let dict = NSDictionary(contentsOf: stringsURL) as? [String: String],
                  !dict.isEmpty else {
                continue
            }
            loadedLocales.insert(localeID)
            for (key, value) in dict {
                map[key, default: [:]][localeID] = value
            }
        }
        guard !map.isEmpty else { return nil }
        let devLocale = bundle.developmentLocalization
        let sourceLanguage: String
        if let devLocale, loadedLocales.contains(devLocale) {
            sourceLanguage = devLocale
        } else if loadedLocales.contains("zh-Hans") {
            sourceLanguage = "zh-Hans"
        } else {
            sourceLanguage = loadedLocales.sorted().first ?? "zh-Hans"
        }
        return LocalizedCatalog(sourceLanguage: sourceLanguage, translationsByKey: map)
    }

    /// 回退解析未编译的原始 `Localizable.xcstrings` JSON 文件。
    private static func loadFromRawXCStringCatalog(in bundle: Bundle) -> LocalizedCatalog? {
        guard let url = bundle.url(forResource: "Localizable", withExtension: "xcstrings"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(XCStringCatalogDocument.self, from: data) else {
            return nil
        }

        var map: [String: [String: String]] = [:]
        for (key, entry) in decoded.strings {
            var localeValues: [String: String] = [:]
            for (locale, localization) in entry.localizations {
                localeValues[locale] = localization.stringUnit.value
            }
            map[key] = localeValues
        }
        return LocalizedCatalog(sourceLanguage: decoded.sourceLanguage, translationsByKey: map)
    }

    /// 全部已定义的词条 Key（按字典序排序）。
    var allKeys: [String] {
        translationsByKey.keys.sorted()
    }

    /// 判断词典中是否存在指定 Key。
    func containsKey(_ key: String) -> Bool {
        translationsByKey[key] != nil
    }

    /// 查询指定 Key 在特定 Locale 下的文案，缺失时回退至 `sourceLanguage` 或 Key 本身。
    func string(forKey key: String, localeIdentifier: String) -> String {
        guard let entry = translationsByKey[key] else {
            return key
        }
        if let exact = entry[localeIdentifier] {
            return exact
        }
        if let fallback = entry[sourceLanguage] {
            return fallback
        }
        return key
    }

    /// 按 `{0}`、`{1}`… 占位符安全格式化指定 Key 的本地化文案。
    func format(
        key: String,
        arguments: [String],
        localeIdentifier: String,
        fallback: String? = nil
    ) -> String {
        guard !key.isEmpty else {
            return fallback ?? ""
        }
        let template: String
        if containsKey(key) {
            template = string(forKey: key, localeIdentifier: localeIdentifier)
        } else {
            template = fallback ?? key
        }
        guard !arguments.isEmpty else { return template }
        var rendered = template
        for (index, value) in arguments.enumerated() {
            rendered = rendered.replacingOccurrences(of: "{\(index)}", with: value)
        }
        return rendered
    }

    /// 检查给定 Locale 集合是否完整覆盖所有词条。
    func missingKeys(for localeIdentifier: String) -> [String] {
        allKeys.filter { key in
            guard let entry = translationsByKey[key],
                  let value = entry[localeIdentifier] else {
                return true
            }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

private struct XCStringCatalogDocument: Decodable {
    let sourceLanguage: String
    let strings: [String: XCStringEntry]
}

private struct XCStringEntry: Decodable {
    let localizations: [String: XCStringLocalization]
}

private struct XCStringLocalization: Decodable {
    let stringUnit: XCStringUnit
}

private struct XCStringUnit: Decodable {
    let state: String
    let value: String
}

/// 主线程多语言控制器：管理三态语言设置并即时驱动 UI 文案刷新。
@MainActor
@Observable
final class LocalizationController {
    private let store: any LanguagePreferenceStore
    let catalog: LocalizedCatalog
    private let systemLanguagesProvider: @Sendable () -> [String]

    /// 当前用户选择的语言偏好（跟随系统 / 简体中文 / English）。
    private(set) var preference: AppLanguagePreference

    init(
        store: any LanguagePreferenceStore = UserDefaultsLanguagePreferenceStore(),
        catalog: LocalizedCatalog = LocalizedCatalog.load(),
        systemLanguagesProvider: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        self.store = store
        self.catalog = catalog
        self.systemLanguagesProvider = systemLanguagesProvider
        self.preference = store.loadPreference()
    }

    /// 当前生效的标准化 Locale 标识符（供 UI、规则引擎 `*_i18n` 与 AI Protocol v1 透传）。
    var effectiveLocaleIdentifier: String {
        preference.resolvedLocaleIdentifier(systemLanguageCodes: systemLanguagesProvider())
    }

    /// 供 SwiftUI `.environment(\.locale, ...)` 注入的 Locale 实例。
    var locale: Locale {
        Locale(identifier: effectiveLocaleIdentifier)
    }

    /// 更新语言偏好并立即持久化，触发观察者视图同步刷新。
    func setPreference(_ newPreference: AppLanguagePreference) {
        preference = newPreference
        store.savePreference(newPreference)
    }

    /// 获取当前有效语言下的本地化文本。
    func text(_ key: String) -> String {
        catalog.string(forKey: key, localeIdentifier: effectiveLocaleIdentifier)
    }

    /// 获取当前有效语言下的本地化文本并按 `{0}`、`{1}`… 安全替换动态参数。
    func text(_ key: String, _ arguments: String...) -> String {
        catalog.format(key: key, arguments: arguments, localeIdentifier: effectiveLocaleIdentifier)
    }

    /// 获取底层词典中所有可用 Key。
    func availableKeys() -> [String] {
        catalog.allKeys
    }
}
