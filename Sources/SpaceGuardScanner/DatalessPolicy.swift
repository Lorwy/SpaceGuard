import Darwin
import Foundation
import SpaceGuardCore

/// 云占位文件（Dataless / iCloud）状态。
public enum DatalessState: String, Sendable, Hashable, Codable, CaseIterable {
    /// 已确认本地驻留的普通条目
    case local
    /// 带有 `SF_DATALESS` 标记或未下载的云占位条目
    case dataless
    /// 无法确定是否已本地驻留（例如部分云元数据缺失或查询受限）
    case unknown
}

/// Apple TN3150 云占位防实体化线程策略护栏。
///
/// 仅在**同步**文件系统元数据 I/O 区间内将当前线程的 `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES`
/// 设为 `IOPOL_MATERIALIZE_DATALESS_FILES_OFF`，并在 `defer` 中恢复原策略。
/// 通过同步闭包签名从编译期保证绝不跨越 `await` 假定线程继承。
public enum DatalessPolicyGuard {
    /// 策略观测回调钩子（用于诊断或单元测试验证策略切换区间）。
    public typealias PolicyObserver = @Sendable (_ activePolicy: Int32) -> Void

    /// 查询当前线程的 Dataless 实体化 I/O 策略。
    /// - Returns: 当前策略值（如 `IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT` 或 `IOPOL_MATERIALIZE_DATALESS_FILES_OFF`）。
    public static func currentThreadMaterializationPolicy() throws -> Int32 {
        errno = 0
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if policy == -1 {
            let err = errno
            throw SpaceGuardError.systemCallFailed(
                operation: "getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES)",
                path: "",
                errnoCode: err
            )
        }
        return policy
    }

    /// 在禁用云占位隐式实体化的同步区间内执行只读元数据操作，并在退出时恢复原线程策略。
    /// - Parameters:
    ///   - observer: 可选观测回调，在策略生效后、执行 `body` 前触发，便于测试验证。
    ///   - body: 同步只读元数据操作闭包（严禁跨 `await`）。
    /// - Returns: `body` 的返回值。
    public static func withMaterializationDisabled<T>(
        observer: PolicyObserver? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let previousPolicy = try currentThreadMaterializationPolicy()

        if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
            errno = 0
            let setResult = setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            )
            if setResult == -1 {
                let err = errno
                throw SpaceGuardError.systemCallFailed(
                    operation: "setiopolicy_np(IOPOL_MATERIALIZE_DATALESS_FILES_OFF)",
                    path: "",
                    errnoCode: err
                )
            }
        }

        defer {
            if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
                _ = setiopolicy_np(
                    IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                    IOPOL_SCOPE_THREAD,
                    previousPolicy
                )
            }
        }

        if let observer {
            let active = try currentThreadMaterializationPolicy()
            observer(active)
        }

        return try body()
    }

    /// 结合 `lstat` 标志位与可选的 `URLResourceValues` 元数据判断云占位状态。
    /// 绝不打开或读取文件内容，避免触发隐式下载。
    /// - Parameters:
    ///   - statFlags: `stat.st_flags` 原始标志位。
    ///   - isUbiquitousItem: 来自 `URLResourceValues.isUbiquitousItem` 的可选值。
    ///   - downloadingStatus: 来自 `URLResourceValues.ubiquitousItemDownloadingStatus` 的可选值。
    ///   - metadataUnavailable: 若获取云状态元数据失败，应传入 `true` 标记为 `.unknown`。
    /// - Returns: 判定的 `DatalessState`。
    public static func classifyDatalessState(
        statFlags: UInt32,
        isUbiquitousItem: Bool? = nil,
        downloadingStatus: URLUbiquitousItemDownloadingStatus? = nil,
        metadataUnavailable: Bool = false
    ) -> DatalessState {
        // 优先依据内核级 SF_DATALESS 标志位判定云占位文件
        if (statFlags & UInt32(SF_DATALESS)) != 0 {
            return .dataless
        }

        if let isUbiquitousItem, isUbiquitousItem {
            if let downloadingStatus {
                switch downloadingStatus {
                case .notDownloaded:
                    return .dataless
                case .downloaded, .current:
                    return .local
                default:
                    return .unknown
                }
            }
            // 是云端条目但缺少下载状态，保守归为未知占位状态
            return .unknown
        }

        if metadataUnavailable {
            return .unknown
        }

        return .local
    }
}

/// 线程级磁盘 I/O 限速策略护栏（严格对称于 `DatalessPolicyGuard`）：
/// 仅在同步区间内将当前线程的 `IOPOL_TYPE_DISK` 调整为 `IOPOL_THROTTLE`，退出时通过 `defer` 恢复原策略，
/// 避免污染并发线程池复用线程上的后续任务。
public enum DiskIOPolicyGuard {
    /// 查询当前线程的磁盘 I/O 策略；系统调用失败时返回 `nil`。
    public static func currentThreadDiskIOPolicy() -> Int32? {
        errno = 0
        let policy = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
        return policy == -1 ? nil : policy
    }

    /// 在启用（或透传）线程级磁盘 I/O 限速的同步区间内执行操作，退出时自动恢复原线程策略。
    public static func withThrottledDiskIO<T>(
        enabled: Bool,
        _ body: () throws -> T
    ) rethrows -> T {
        guard enabled else {
            return try body()
        }
        let previous = currentThreadDiskIOPolicy()
        var didChange = false
        if let previous, previous != IOPOL_THROTTLE {
            errno = 0
            if setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE) == 0 {
                didChange = true
            }
        }
        defer {
            if didChange, let previous {
                _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
    }
}
