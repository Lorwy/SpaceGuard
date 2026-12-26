import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// 卸载预览阶段的应用安装副本标识（严格按安装副本区分，不按 Bundle ID 合并）。
struct AppLastUseInstallation: Sendable, Equatable {
    let installation: AppInstallationKey
    let displayName: String
    let path: String
}

/// 注入的应用最近使用或运行态证据（不包含文件修改、安装或扫描时间，禁止拿无关时间填补）。
struct AppLastUseEvidence: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// 当前正在运行
        case running
        /// 系统上次记录打开时间
        case lastOpened(Date)
        /// 来源不可用或无法取得记录
        case unavailable
    }

    let installation: AppInstallationKey?
    let kind: Kind
}

/// 最近记录打开时间归为未知的具体原因。
enum AppLastUseUnknownReason: Sendable, Equatable {
    /// 安装副本标识非法（零卷号、零节点号或空 Bundle ID）
    case invalidInstallation
    /// 无匹配记录或仅不可用记录
    case noRecord
    /// 存在同 Bundle ID 其他副本或无副本标识的记录，但无法匹配当前安装副本
    case unmatchedInstallation
    /// 记录时间晚于当前参照时间或非有限值
    case futureTimestamp
    /// 同一安装副本出现相互矛盾的时间或状态记录
    case conflictingRecords
}

/// 应用最近使用与运行态的只读展示状态。
enum AppLastUseState: Sendable, Equatable {
    case running
    case recordedLastOpened(Date)
    case unknown(AppLastUseUnknownReason)
}

/// 单条应用安装副本的只读时间展示模型。
struct AppLastUseRow: Sendable, Equatable, Identifiable {
    let installation: AppInstallationKey
    let displayName: String
    let path: String
    let state: AppLastUseState
    let elapsedDays: Int?
    let formattedDate: String?

    var id: AppInstallationKey { installation }

    /// 结构化本地化展示消息（绝不使用「从未使用」或 `"Never used"`）。
    var labelMessage: LocalizedMessage {
        switch state {
        case .running:
            return LocalizedMessage(key: "uninstall.last_use.running", fallback: "运行中")
        case .recordedLastOpened:
            guard let formattedDate, let elapsedDays else {
                return LocalizedMessage(key: "uninstall.last_use.unknown", fallback: "系统上次记录打开 · 未知")
            }
            if elapsedDays == 0 {
                return LocalizedMessage(
                    key: "uninstall.last_use.today",
                    arguments: [formattedDate],
                    fallback: "系统上次记录打开 · 今天（\(formattedDate)）"
                )
            }
            return LocalizedMessage(
                key: "uninstall.last_use.days_ago",
                arguments: ["\(elapsedDays)", formattedDate],
                fallback: "系统上次记录打开 · \(elapsedDays) 天前（\(formattedDate)）"
            )
        case .unknown:
            return LocalizedMessage(key: "uninstall.last_use.unknown", fallback: "系统上次记录打开 · 未知")
        }
    }

    /// 兼容既有单测的便捷方法：内部委托标准 `Localizable.xcstrings` 目录解析。
    func label(isEnglish: Bool) -> String {
        LocalizedCatalog.shared.resolve(labelMessage, localeIdentifier: isEnglish ? "en" : "zh-Hans")
    }
}

/// 分类与稳定排序后的只读应用时间目录（运行中与未知均单列，不当成闲置）。
struct AppLastUseDirectory: Sendable, Equatable {
    /// 已知记录打开时间，按最久未记录打开优先升序排列
    let recordedOldestFirst: [AppLastUseRow]
    /// 当前运行中的应用副本（单列，不参与闲置排序）
    let running: [AppLastUseRow]
    /// 无法确认最近记录打开时间的应用副本（单列，不参与闲置排序）
    let unknown: [AppLastUseRow]
}

/// 纯值只读时间展示与排序构建器：仅消费注入的时间、日历与合成安装身份，不读取真实应用或系统活动。
enum AppLastUsePresenter {
    static func build(
        installations: [AppLastUseInstallation],
        evidences: [AppLastUseEvidence],
        now: Date,
        calendar: Calendar
    ) -> AppLastUseDirectory {
        // 先按包含 displayName 的完整确定性顺序排序再去重，防止同副本不同显示名受输入顺序影响。
        var seen: Set<AppInstallationKey> = []
        var uniqueInstallations: [AppLastUseInstallation] = []
        let sortedInputs = installations.sorted(by: compareInstallations)
        for item in sortedInputs {
            if seen.insert(item.installation).inserted {
                uniqueInstallations.append(item)
            }
        }

        var recorded: [AppLastUseRow] = []
        var running: [AppLastUseRow] = []
        var unknown: [AppLastUseRow] = []

        for target in uniqueInstallations {
            let row = resolveRow(for: target, evidences: evidences, now: now, calendar: calendar)
            switch row.state {
            case .recordedLastOpened:
                recorded.append(row)
            case .running:
                running.append(row)
            case .unknown:
                unknown.append(row)
            }
        }

        recorded.sort { lhs, rhs in
            if case let (.recordedLastOpened(lDate), .recordedLastOpened(rDate)) = (lhs.state, rhs.state),
               lDate != rDate {
                return lDate < rDate
            }
            return compareRows(lhs, rhs)
        }
        running.sort(by: compareRows)
        unknown.sort(by: compareRows)

        return AppLastUseDirectory(
            recordedOldestFirst: recorded,
            running: running,
            unknown: unknown
        )
    }

    private static func resolveRow(
        for target: AppLastUseInstallation,
        evidences: [AppLastUseEvidence],
        now: Date,
        calendar: Calendar
    ) -> AppLastUseRow {
        guard target.installation.isValid else {
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .unknown(.invalidInstallation),
                elapsedDays: nil,
                formattedDate: nil
            )
        }

        var matchedEvidences: [AppLastUseEvidence] = []
        var sawUnmatchedForSameBundle = false

        for evidence in evidences {
            if let key = evidence.installation {
                if key == target.installation && key.bundleID.utf8.elementsEqual(target.installation.bundleID.utf8) {
                    matchedEvidences.append(evidence)
                } else if key.bundleID.utf8.elementsEqual(target.installation.bundleID.utf8) {
                    sawUnmatchedForSameBundle = true
                }
            } else {
                sawUnmatchedForSameBundle = true
            }
        }

        guard !matchedEvidences.isEmpty else {
            let reason: AppLastUseUnknownReason = sawUnmatchedForSameBundle ? .unmatchedInstallation : .noRecord
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .unknown(reason),
                elapsedDays: nil,
                formattedDate: nil
            )
        }

        var isRunning = false
        var validDates: Set<Date> = []
        var sawFutureOrInvalidDate = false

        for evidence in matchedEvidences {
            switch evidence.kind {
            case .running:
                isRunning = true
            case let .lastOpened(date):
                if !date.timeIntervalSinceReferenceDate.isFinite || !now.timeIntervalSinceReferenceDate.isFinite || date > now {
                    sawFutureOrInvalidDate = true
                } else {
                    validDates.insert(date)
                }
            case .unavailable:
                break
            }
        }

        // 运行中是独立的实时证据，不能被历史打开时间的未来值或冲突值吞掉；同时不展示有问题的历史日期。
        if isRunning {
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .running,
                elapsedDays: nil,
                formattedDate: nil
            )
        }

        if sawFutureOrInvalidDate {
            let reason: AppLastUseUnknownReason = !validDates.isEmpty ? .conflictingRecords : .futureTimestamp
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .unknown(reason),
                elapsedDays: nil,
                formattedDate: nil
            )
        }

        if validDates.count > 1 {
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .unknown(.conflictingRecords),
                elapsedDays: nil,
                formattedDate: nil
            )
        }

        if let date = validDates.first {
            let startDay = calendar.startOfDay(for: date)
            let nowDay = calendar.startOfDay(for: now)
            let dayDelta = max(0, calendar.dateComponents([.day], from: startDay, to: nowDay).day ?? 0)
            let formatted = formatDate(date, calendar: calendar)
            return AppLastUseRow(
                installation: target.installation,
                displayName: target.displayName,
                path: target.path,
                state: .recordedLastOpened(date),
                elapsedDays: dayDelta,
                formattedDate: formatted
            )
        }

        return AppLastUseRow(
            installation: target.installation,
            displayName: target.displayName,
            path: target.path,
            state: .unknown(.noRecord),
            elapsedDays: nil,
            formattedDate: nil
        )
    }

    /// 确定性 `yyyy-MM-dd` 格式化（不依赖可变 `DateFormatter` 或系统区域设置）。
    private static func formatDate(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func compareInstallations(_ lhs: AppLastUseInstallation, _ rhs: AppLastUseInstallation) -> Bool {
        compareIdentity(lhs.installation, lhs.path, lhs.displayName, rhs.installation, rhs.path, rhs.displayName)
    }

    private static func compareRows(_ lhs: AppLastUseRow, _ rhs: AppLastUseRow) -> Bool {
        compareIdentity(lhs.installation, lhs.path, lhs.displayName, rhs.installation, rhs.path, rhs.displayName)
    }

    private static func compareIdentity(
        _ lhsKey: AppInstallationKey,
        _ lhsPath: String,
        _ lhsDisplayName: String,
        _ rhsKey: AppInstallationKey,
        _ rhsPath: String,
        _ rhsDisplayName: String
    ) -> Bool {
        if !lhsKey.bundleID.utf8.elementsEqual(rhsKey.bundleID.utf8) {
            return lhsKey.bundleID.utf8.lexicographicallyPrecedes(rhsKey.bundleID.utf8)
        }
        if lhsKey.volumeID != rhsKey.volumeID {
            return lhsKey.volumeID < rhsKey.volumeID
        }
        if lhsKey.fileID != rhsKey.fileID {
            return lhsKey.fileID < rhsKey.fileID
        }
        if !lhsPath.utf8.elementsEqual(rhsPath.utf8) {
            return lhsPath.utf8.lexicographicallyPrecedes(rhsPath.utf8)
        }
        return lhsDisplayName.utf8.lexicographicallyPrecedes(rhsDisplayName.utf8)
    }
}
