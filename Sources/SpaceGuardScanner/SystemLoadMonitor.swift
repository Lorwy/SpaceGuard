import Darwin
import Foundation
import os

/// 系统当前计算负载与热压力只读快照（用于自动错峰与温柔限流）。
public struct SystemLoadSnapshot: Sendable, Equatable {
    /// 系统全机 CPU 占用率（`0.0 ... 1.0`）；首次采样尚未建立差分基准时为 `nil`。
    public let cpuUsageRatio: Double?
    public let thermalState: ProcessInfo.ThermalState
    public let isLowPowerMode: Bool

    public init(
        cpuUsageRatio: Double?,
        thermalState: ProcessInfo.ThermalState,
        isLowPowerMode: Bool
    ) {
        self.cpuUsageRatio = cpuUsageRatio
        self.thermalState = thermalState
        self.isLowPowerMode = isLowPowerMode
    }

    /// 触发后台自动复扫错峰的默认全机 CPU 占用阈值（75%）。
    public static let defaultBusyThreshold: Double = 0.75
    /// 解除错峰并恢复自动复扫的默认全机 CPU 占用阈值（65%，保留 10% 迟滞区间防频繁抖动）。
    public static let defaultResumeThreshold: Double = 0.65

    /// 整数百分比形式的 CPU 占用率（例如 `68` 代表 `68%`）。
    public var cpuUsagePercent: Int? {
        guard let ratio = cpuUsageRatio else { return nil }
        return Int((min(max(ratio, 0), 1) * 100).rounded())
    }

    /// 判断当前是否应推迟后台自动复扫（默认全机 CPU ≥ 75% 或处于严重热节流时礼让其他程序）。
    public func shouldDeferBackgroundRescan(busyThreshold: Double = Self.defaultBusyThreshold) -> Bool {
        if thermalState == .serious || thermalState == .critical {
            return true
        }
        if let ratio = cpuUsageRatio, ratio >= busyThreshold {
            return true
        }
        return false
    }

    /// 判断已因高负载推迟的后台复扫是否可以安全恢复（带 10% 迟滞区间防频繁抖动）。
    public func shouldResumeDeferredRescan(resumeThreshold: Double = Self.defaultResumeThreshold) -> Bool {
        if thermalState == .serious || thermalState == .critical {
            return false
        }
        if let ratio = cpuUsageRatio {
            return ratio < resumeThreshold
        }
        return true
    }

    /// 根据当前负载为后台扫描工作线程推荐每次批次后的微让步时长（微秒）。
    public var recommendedPacingMicroseconds: useconds_t {
        if thermalState == .serious || thermalState == .critical {
            return 8_000
        }
        if let ratio = cpuUsageRatio {
            if ratio >= 0.80 { return 6_000 }
            if ratio >= 0.65 { return 3_000 }
        }
        if isLowPowerMode {
            return 2_500
        }
        return 1_000
    }
}

/// 可注入的系统负载采样器协议（生产走 Mach 内核只读查询，单元测试可注入确定性负载状态）。
public protocol SystemLoadSampling: Sendable {
    func sample() -> SystemLoadSnapshot
}

/// 零子进程、零堆分配的 Mach 内核 CPU 负载监测器（通过 `HOST_CPU_LOAD_INFO` 差分计算真实整机 CPU 占比）。
public final class SystemLoadMonitor: SystemLoadSampling, Sendable {
    public static let shared = SystemLoadMonitor()

    private struct TicksState: Sendable {
        var user: UInt32
        var system: UInt32
        var idle: UInt32
        var nice: UInt32
        var lastSampledRatio: Double?
        var lastSampleTime: ContinuousClock.Instant
    }

    private let state = OSAllocatedUnfairLock<TicksState?>(initialState: nil)
    /// 两次硬件滴答差分的最小间隔，避免极短时间内连续采样产生剧烈抖动。
    private let minSampleInterval: Duration

    public init(minSampleInterval: Duration = .milliseconds(800)) {
        self.minSampleInterval = minSampleInterval
    }

    public func sample() -> SystemLoadSnapshot {
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let ratio = readSystemCPURatio()
        return SystemLoadSnapshot(
            cpuUsageRatio: ratio,
            thermalState: thermal,
            isLowPowerMode: lowPower
        )
    }

    private func readSystemCPURatio() -> Double? {
        guard let current = readRawCPUTicks() else { return nil }
        let now = ContinuousClock.now
        return state.withLock { previous -> Double? in
            guard var prev = previous else {
                previous = TicksState(
                    user: current.user,
                    system: current.system,
                    idle: current.idle,
                    nice: current.nice,
                    lastSampledRatio: nil,
                    lastSampleTime: now
                )
                return nil
            }
            if (now - prev.lastSampleTime) < minSampleInterval {
                return prev.lastSampledRatio
            }
            let dUser = UInt64(current.user &- prev.user)
            let dSystem = UInt64(current.system &- prev.system)
            let dIdle = UInt64(current.idle &- prev.idle)
            let dNice = UInt64(current.nice &- prev.nice)
            let total = dUser + dSystem + dIdle + dNice
            let ratio: Double? = total > 0
                ? Double(dUser + dSystem + dNice) / Double(total)
                : prev.lastSampledRatio
            prev = TicksState(
                user: current.user,
                system: current.system,
                idle: current.idle,
                nice: current.nice,
                lastSampledRatio: ratio,
                lastSampleTime: now
            )
            previous = prev
            return ratio
        }
    }

    private func readRawCPUTicks() -> (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)? {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info_data_t()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(host, HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )
    }
}

/// 内存足迹主动回收工具：在大型扫盘、批量算体积或离开重页面后提示 macOS `libmalloc` 将空闲堆页归还内核，
/// 防止常驻物理内存（Physical Footprint / RSS）在单次波峰后长期滞留不降。
public enum MemoryFootprintRelief {
    /// 请求默认堆分配器立即归还可回收的空闲页（零破坏性、线程安全）。
    public static func releaseUnusedHeapPages() {
        _ = Darwin.malloc_zone_pressure_relief(nil, 0)
    }
}
