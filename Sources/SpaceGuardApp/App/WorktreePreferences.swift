import Foundation
import Observation
import os
import Security
import SpaceGuardUninstaller

/// 定期守护巡检周期选项（100% 只读发现，绝不自动删除）。
enum WorktreePatrolInterval: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    case off
    case every6Hours
    case daily
    case weekly

    var id: String { rawValue }

    var titleKey: String {
        "worktree.patrol.interval.\(rawValue)"
    }

    /// 两次后台巡检之间的最小时间间隔（秒）；关闭时返回 `nil`。
    var intervalSeconds: TimeInterval? {
        switch self {
        case .off: return nil
        case .every6Hours: return 6 * 3600
        case .daily: return 24 * 3600
        case .weekly: return 7 * 24 * 3600
        }
    }
}

/// Worktree 治理与守护的持久化偏好快照。
struct WorktreePreferencesSnapshot: Sendable, Equatable, Codable {
    var roots: [GitWorktreeScanRoot]
    var idleThresholdDays: Int
    var patrolInterval: WorktreePatrolInterval
    var enableRemoteVerification: Bool
    var hostMappings: [GitHostPlatformMapping]
    var ignoredRepoPaths: Set<String>
    var ignoredWorktreeFingerprints: Set<String>
    var snoozedUntil: Date?

    static func makeDefault(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> WorktreePreferencesSnapshot {
        WorktreePreferencesSnapshot(
            roots: GitWorktreeScanRoot.defaultRoots(homeDirectory: homeDirectory),
            idleThresholdDays: WorktreePreferences.defaultIdleThresholdDays,
            patrolInterval: .every6Hours,
            enableRemoteVerification: false,
            hostMappings: [],
            ignoredRepoPaths: [],
            ignoredWorktreeFingerprints: [],
            snoozedUntil: nil
        )
    }
}

/// Worktree 偏好持久化协议（支持生产 `UserDefaults` 与单测内存替身）。
protocol WorktreePreferencesStoring: Sendable {
    func loadSnapshot() -> WorktreePreferencesSnapshot?
    func saveSnapshot(_ snapshot: WorktreePreferencesSnapshot)
}

/// 基于 `UserDefaults` 的 Worktree 偏好存储实现。
struct UserDefaultsWorktreePreferencesStore: WorktreePreferencesStoring, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "spaceguard.worktree.preferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadSnapshot() -> WorktreePreferencesSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(WorktreePreferencesSnapshot.self, from: data)
    }

    func saveSnapshot(_ snapshot: WorktreePreferencesSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }
}

/// 内存态 Worktree 偏好存储（供隔离单元测试使用）。
final class InMemoryWorktreePreferencesStore: WorktreePreferencesStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<WorktreePreferencesSnapshot?>(initialState: nil)

    init(initial: WorktreePreferencesSnapshot? = nil) {
        lock.withLock { $0 = initial }
    }

    func loadSnapshot() -> WorktreePreferencesSnapshot? {
        lock.withLock { $0 }
    }

    func saveSnapshot(_ snapshot: WorktreePreferencesSnapshot) {
        lock.withLock { $0 = snapshot }
    }
}

/// 可写只读 PAT 存储协议（支持生产 macOS Keychain 与单测内存替身）。
protocol ChangeRequestTokenManaging: ChangeRequestTokenProviding {
    func configuredHosts() -> [String]
    @discardableResult
    func saveToken(_ token: String, forHost host: String) -> Bool
    @discardableResult
    func deleteToken(forHost host: String) -> Bool
}

/// 基于 Apple 原生 `Security.framework`（macOS Keychain）的只读 PAT 安全存储。
/// 仅在本地钥匙串按域名存放最小权限只读 Token（GitLab `read_api` / GitHub 只读），绝不落盘明文、绝不写日志。
struct KeychainChangeRequestTokenStore: ChangeRequestTokenManaging {
    private let service: String

    init(service: String = "com.lorwy.spaceguard.git-readonly-pat") {
        self.service = service
    }

    func token(forHost host: String) -> String? {
        let account = normalizedHost(host)
        guard !account.isEmpty else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func configuredHosts() -> [String] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[CFString: Any]] else {
            return []
        }
        let hosts = items.compactMap { dict in
            (dict[kSecAttrAccount] as? String)?.lowercased()
        }
        return Array(Set(hosts)).sorted()
    }

    @discardableResult
    func saveToken(_ token: String, forHost host: String) -> Bool {
        let account = normalizedHost(host)
        let cleanedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !cleanedToken.isEmpty,
              let data = cleanedToken.data(using: .utf8) else {
            return false
        }

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        var addQuery = baseQuery
        for (k, v) in attributes {
            addQuery[k] = v
        }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func deleteToken(forHost host: String) -> Bool {
        let account = normalizedHost(host)
        guard !account.isEmpty else { return false }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func normalizedHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// 内存态只读 PAT 存储（供单元测试使用，绝不触碰真实系统钥匙串）。
final class InMemoryChangeRequestTokenStore: ChangeRequestTokenManaging, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    init(initial: [String: String] = [:]) {
        var normalized: [String: String] = [:]
        for (k, v) in initial {
            normalized[k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = v
        }
        let snapshot = normalized
        lock.withLock { $0 = snapshot }
    }

    func token(forHost host: String) -> String? {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lock.withLock { $0[key] }
    }

    func configuredHosts() -> [String] {
        lock.withLock { Array($0.keys).sorted() }
    }

    @discardableResult
    func saveToken(_ token: String, forHost host: String) -> Bool {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !cleaned.isEmpty else { return false }
        lock.withLock { $0[key] = cleaned }
        return true
    }

    @discardableResult
    func deleteToken(forHost host: String) -> Bool {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        lock.withLock { _ = $0.removeValue(forKey: key) }
        return true
    }
}

/// Git Worktree 治理与定期守护的全局可观测偏好模型。
@MainActor
@Observable
final class WorktreePreferences {
    nonisolated static let defaultIdleThresholdDays = 7
    static let allowedIdleDaysRange = 1...180
    static let presetIdleDays = [3, 7, 14, 30]

    private let store: any WorktreePreferencesStoring
    let tokenStore: any ChangeRequestTokenManaging
    private let homeDirectory: String

    var roots: [GitWorktreeScanRoot] {
        didSet { persist() }
    }

    var idleThresholdDays: Int {
        didSet {
            let clamped = Self.clampIdleDays(idleThresholdDays)
            if clamped != idleThresholdDays {
                idleThresholdDays = clamped
                return
            }
            persist()
        }
    }

    var patrolInterval: WorktreePatrolInterval {
        didSet { persist() }
    }

    var enableRemoteVerification: Bool {
        didSet { persist() }
    }

    var hostMappings: [GitHostPlatformMapping] {
        didSet { persist() }
    }

    var ignoredRepoPaths: Set<String> {
        didSet { persist() }
    }

    var ignoredWorktreeFingerprints: Set<String> {
        didSet { persist() }
    }

    var snoozedUntil: Date? {
        didSet { persist() }
    }

    /// 供设置页展示当前已配置 Keychain Token 的域名列表（仅域名，永不回显密钥内容）。
    private(set) var configuredTokenHosts: [String] = []

    init(
        store: any WorktreePreferencesStoring = UserDefaultsWorktreePreferencesStore(),
        tokenStore: (any ChangeRequestTokenManaging)? = nil,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.store = store
        self.tokenStore = tokenStore ?? (LocalStateStorageLayout.isRunningUnderUnitTests
            ? InMemoryChangeRequestTokenStore()
            : KeychainChangeRequestTokenStore())
        self.homeDirectory = homeDirectory

        let snapshot = store.loadSnapshot() ?? WorktreePreferencesSnapshot.makeDefault(homeDirectory: homeDirectory)
        self.roots = snapshot.roots
        self.idleThresholdDays = Self.clampIdleDays(snapshot.idleThresholdDays)
        self.patrolInterval = snapshot.patrolInterval
        self.enableRemoteVerification = snapshot.enableRemoteVerification
        self.hostMappings = snapshot.hostMappings
        self.ignoredRepoPaths = snapshot.ignoredRepoPaths
        self.ignoredWorktreeFingerprints = snapshot.ignoredWorktreeFingerprints
        self.snoozedUntil = snapshot.snoozedUntil
        self.configuredTokenHosts = self.tokenStore.configuredHosts()
    }

    static func clampIdleDays(_ days: Int) -> Int {
        min(max(days, allowedIdleDaysRange.lowerBound), allowedIdleDaysRange.upperBound)
    }

    func addCustomRoot(path: String) {
        let cleaned = (path as NSString).standardizingPath
        guard !cleaned.isEmpty, cleaned.hasPrefix("/") else { return }
        if let idx = roots.firstIndex(where: { $0.path == cleaned }) {
            roots[idx].isEnabled = true
            return
        }
        roots.append(
            GitWorktreeScanRoot(
                path: cleaned,
                kind: .custom,
                isDefault: false,
                isEnabled: true
            )
        )
    }

    func removeRoot(id: String) {
        roots.removeAll { $0.id == id && !$0.isDefault }
    }

    func setRootEnabled(id: String, enabled: Bool) {
        guard let idx = roots.firstIndex(where: { $0.id == id }) else { return }
        roots[idx].isEnabled = enabled
    }

    func resetDefaultRoots() {
        let defaults = GitWorktreeScanRoot.defaultRoots(homeDirectory: homeDirectory)
        let custom = roots.filter { !$0.isDefault }
        roots = defaults + custom
    }

    func upsertHostMapping(host: String, kind: GitHostingKind) {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty, cleaned.contains("."), kind != .unknown else { return }
        hostMappings.removeAll { $0.host.lowercased() == cleaned }
        hostMappings.append(GitHostPlatformMapping(host: cleaned, kind: kind))
        hostMappings.sort { $0.host < $1.host }
    }

    func removeHostMapping(host: String) {
        let lowered = host.lowercased()
        hostMappings.removeAll { $0.host.lowercased() == lowered }
    }

    @discardableResult
    func saveHostToken(host: String, token: String, platform: GitHostingKind? = nil) -> Bool {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanedHost.isEmpty else { return false }
        if let platform, platform != .unknown,
           cleanedHost != "github.com", cleanedHost != "gitlab.com" {
            upsertHostMapping(host: cleanedHost, kind: platform)
        }
        let ok = tokenStore.saveToken(token, forHost: cleanedHost)
        if ok {
            configuredTokenHosts = tokenStore.configuredHosts()
        }
        return ok
    }

    func deleteHostToken(host: String) {
        _ = tokenStore.deleteToken(forHost: host)
        configuredTokenHosts = tokenStore.configuredHosts()
    }

    func ignoreWorktree(fingerprint: String) {
        ignoredWorktreeFingerprints.insert(fingerprint)
    }

    func ignoreRepo(path: String) {
        ignoredRepoPaths.insert(path)
    }

    func clearIgnoredItems() {
        ignoredRepoPaths.removeAll()
        ignoredWorktreeFingerprints.removeAll()
    }

    var ignoredCount: Int {
        ignoredRepoPaths.count + ignoredWorktreeFingerprints.count
    }

    func snoozeReminders(days: Int = 7, now: Date = Date()) {
        snoozedUntil = now.addingTimeInterval(TimeInterval(max(1, days) * 86_400))
    }

    func clearSnooze() {
        snoozedUntil = nil
    }

    func isReminderSnoozed(now: Date = Date()) -> Bool {
        guard let snoozedUntil else { return false }
        return snoozedUntil > now
    }

    func isIgnored(item: GitWorktreeItem) -> Bool {
        ignoredRepoPaths.contains(item.mainRepoPath)
            || ignoredWorktreeFingerprints.contains(item.fingerprint)
    }

    func makeScanConfiguration(throttleDiskIO: Bool = false) -> GitWorktreeScanConfiguration {
        GitWorktreeScanConfiguration(
            roots: roots,
            idleThresholdDays: idleThresholdDays,
            enableRemoteVerification: enableRemoteVerification,
            hostMappings: hostMappings,
            throttleDiskIO: throttleDiskIO
        )
    }

    private func persist() {
        store.saveSnapshot(
            WorktreePreferencesSnapshot(
                roots: roots,
                idleThresholdDays: idleThresholdDays,
                patrolInterval: patrolInterval,
                enableRemoteVerification: enableRemoteVerification,
                hostMappings: hostMappings,
                ignoredRepoPaths: ignoredRepoPaths,
                ignoredWorktreeFingerprints: ignoredWorktreeFingerprints,
                snoozedUntil: snoozedUntil
            )
        )
    }
}
