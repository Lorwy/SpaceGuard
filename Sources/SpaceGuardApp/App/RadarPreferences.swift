import Foundation
import Observation
import SpaceGuardScanner

/// 暴增雷达监控配置的持久化存储协议（支持生产 `UserDefaults` 与单测内存替身）。
protocol RadarPreferencesStoring: Sendable {
    func loadMaxDepth() -> Int?
    func saveMaxDepth(_ value: Int)
    func loadBurstThresholdMB() -> Int?
    func saveBurstThresholdMB(_ value: Int)
}

/// 基于 `UserDefaults` 的暴增雷达默认持久化实现。
struct UserDefaultsRadarPreferencesStore: RadarPreferencesStoring, @unchecked Sendable {
    private let defaults: UserDefaults
    private let depthKey = "spaceguard.radar.maxDepth"
    private let thresholdMBKey = "spaceguard.radar.burstThresholdMB"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadMaxDepth() -> Int? {
        guard defaults.object(forKey: depthKey) != nil else { return nil }
        return defaults.integer(forKey: depthKey)
    }

    func saveMaxDepth(_ value: Int) {
        defaults.set(value, forKey: depthKey)
    }

    func loadBurstThresholdMB() -> Int? {
        guard defaults.object(forKey: thresholdMBKey) != nil else { return nil }
        return defaults.integer(forKey: thresholdMBKey)
    }

    func saveBurstThresholdMB(_ value: Int) {
        defaults.set(value, forKey: thresholdMBKey)
    }
}

/// 内存态配置存储（供隔离单元测试使用，不污染本机偏好设置）。
final class InMemoryRadarPreferencesStore: RadarPreferencesStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var maxDepth: Int?
    private var burstThresholdMB: Int?

    init(maxDepth: Int? = nil, burstThresholdMB: Int? = nil) {
        self.maxDepth = maxDepth
        self.burstThresholdMB = burstThresholdMB
    }

    func loadMaxDepth() -> Int? {
        lock.withLock { maxDepth }
    }

    func saveMaxDepth(_ value: Int) {
        lock.withLock { maxDepth = value }
    }

    func loadBurstThresholdMB() -> Int? {
        lock.withLock { burstThresholdMB }
    }

    func saveBurstThresholdMB(_ value: Int) {
        lock.withLock { burstThresholdMB = value }
    }
}

/// 暴增雷达监控的全局设置模型（默认：根目录下沉最多 5 层，暴增告警阈值 100 MB）。
@MainActor
@Observable
final class RadarPreferences {
    static let defaultMaxDepth = 5
    static let allowedDepthRange = VolumeScan.depths
    static let defaultBurstThresholdMB = 100
    static let allowedBurstThresholdMBRange = 10...10_240
    static let presetThresholdMBs = [50, 100, 200, 500, 1024]

    private let store: any RadarPreferencesStoring

    /// 根目录最大下沉层级（默认 5 层，可在设置页修改，超过该层的增量自动归并到最末层目录）。
    var maxDepth: Int {
        didSet {
            let clamped = Self.clampDepth(maxDepth)
            if clamped != maxDepth {
                maxDepth = clamped
                return
            }
            store.saveMaxDepth(clamped)
        }
    }

    /// 暴增告警阈值（单位 MB，默认 100 MB，可在设置页修改）。
    var burstThresholdMB: Int {
        didSet {
            let clamped = Self.clampThresholdMB(burstThresholdMB)
            if clamped != burstThresholdMB {
                burstThresholdMB = clamped
                return
            }
            store.saveBurstThresholdMB(clamped)
        }
    }

    /// 以十进制字节表示的暴增告警阈值（与 macOS Finder / `ByteCountFormatter(.file)` 口径一致）。
    var burstThresholdBytes: Int64 {
        Int64(burstThresholdMB) * 1_000_000
    }

    init(store: any RadarPreferencesStoring = UserDefaultsRadarPreferencesStore()) {
        self.store = store
        self.maxDepth = Self.clampDepth(store.loadMaxDepth() ?? Self.defaultMaxDepth)
        self.burstThresholdMB = Self.clampThresholdMB(store.loadBurstThresholdMB() ?? Self.defaultBurstThresholdMB)
    }

    static func clampDepth(_ value: Int) -> Int {
        min(max(value, allowedDepthRange.lowerBound), allowedDepthRange.upperBound)
    }

    static func clampThresholdMB(_ value: Int) -> Int {
        min(max(value, allowedBurstThresholdMBRange.lowerBound), allowedBurstThresholdMBRange.upperBound)
    }
}
