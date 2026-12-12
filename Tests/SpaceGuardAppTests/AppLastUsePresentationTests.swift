import Foundation
import SpaceGuardUninstaller
import XCTest
@testable import SpaceGuardApp

/// `#333` 最近记录打开时间、运行中与未知展示模型及稳定排序单元测试（纯注入数据）。
final class AppLastUsePresentationTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }

    private func shanghaiCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .gmt
        return calendar
    }

    private func key(_ volume: UInt64, _ file: UInt64, _ bundleID: String) -> AppInstallationKey {
        AppInstallationKey(volumeID: volume, fileID: file, bundleID: bundleID)
    }

    func testSameBundleIDCopiesStaySeparateWithoutCrossTalk() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
        let copyA = AppLastUseInstallation(
            installation: key(1, 100, "com.example.tool"),
            displayName: "Tool A",
            path: "/Applications/ToolA.app"
        )
        let copyB = AppLastUseInstallation(
            installation: key(1, 200, "com.example.tool"),
            displayName: "Tool B",
            path: "/Users/demo/Applications/ToolB.app"
        )

        let directory = AppLastUsePresenter.build(
            installations: [copyB, copyA],
            evidences: [
                AppLastUseEvidence(installation: copyA.installation, kind: .lastOpened(tenDaysAgo)),
            ],
            now: now,
            calendar: utcCalendar()
        )

        XCTAssertEqual(directory.recordedOldestFirst.map(\.id), [copyA.installation])
        XCTAssertEqual(directory.recordedOldestFirst.first?.elapsedDays, 10)
        XCTAssertEqual(directory.unknown.map(\.id), [copyB.installation])
        XCTAssertEqual(directory.unknown.first?.state, .unknown(.unmatchedInstallation))
        XCTAssertTrue(directory.running.isEmpty)
    }

    func testUnknownReasonsAndLabelsNeverClaimNeverUsed() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let invalid = AppLastUseInstallation(
            installation: key(0, 10, "com.example.invalid"),
            displayName: "Invalid",
            path: "/Applications/Invalid.app"
        )
        let noRecord = AppLastUseInstallation(
            installation: key(1, 11, "com.example.norecord"),
            displayName: "NoRecord",
            path: "/Applications/NoRecord.app"
        )
        let unavailable = AppLastUseInstallation(
            installation: key(1, 12, "com.example.unavailable"),
            displayName: "Unavailable",
            path: "/Applications/Unavailable.app"
        )
        let unmatched = AppLastUseInstallation(
            installation: key(1, 13, "com.example.unmatched"),
            displayName: "Unmatched",
            path: "/Applications/Unmatched.app"
        )
        let future = AppLastUseInstallation(
            installation: key(1, 14, "com.example.future"),
            displayName: "Future",
            path: "/Applications/Future.app"
        )
        let conflictDates = AppLastUseInstallation(
            installation: key(1, 15, "com.example.conflictdates"),
            displayName: "ConflictDates",
            path: "/Applications/ConflictDates.app"
        )
        let futureWithPast = AppLastUseInstallation(
            installation: key(1, 16, "com.example.futurewithpast"),
            displayName: "FutureWithPast",
            path: "/Applications/FutureWithPast.app"
        )

        let directory = AppLastUsePresenter.build(
            installations: [invalid, noRecord, unavailable, unmatched, future, conflictDates, futureWithPast],
            evidences: [
                AppLastUseEvidence(installation: unavailable.installation, kind: .unavailable),
                AppLastUseEvidence(installation: key(2, 999, "com.example.unmatched"), kind: .lastOpened(now.addingTimeInterval(-3600))),
                AppLastUseEvidence(installation: future.installation, kind: .lastOpened(now.addingTimeInterval(0.001))),
                AppLastUseEvidence(installation: conflictDates.installation, kind: .lastOpened(now.addingTimeInterval(-3600))),
                AppLastUseEvidence(installation: conflictDates.installation, kind: .lastOpened(now.addingTimeInterval(-7200))),
                AppLastUseEvidence(installation: futureWithPast.installation, kind: .lastOpened(now.addingTimeInterval(-3600))),
                AppLastUseEvidence(installation: futureWithPast.installation, kind: .lastOpened(now.addingTimeInterval(60))),
            ],
            now: now,
            calendar: utcCalendar()
        )

        XCTAssertTrue(directory.recordedOldestFirst.isEmpty)
        XCTAssertTrue(directory.running.isEmpty)
        XCTAssertEqual(directory.unknown.count, 7)

        let byID = Dictionary(uniqueKeysWithValues: directory.unknown.map { ($0.id, $0) })
        XCTAssertEqual(byID[invalid.installation]?.state, .unknown(.invalidInstallation))
        XCTAssertEqual(byID[noRecord.installation]?.state, .unknown(.noRecord))
        XCTAssertEqual(byID[unavailable.installation]?.state, .unknown(.noRecord))
        XCTAssertEqual(byID[unmatched.installation]?.state, .unknown(.unmatchedInstallation))
        XCTAssertEqual(byID[future.installation]?.state, .unknown(.futureTimestamp))
        XCTAssertEqual(byID[conflictDates.installation]?.state, .unknown(.conflictingRecords))
        XCTAssertEqual(byID[futureWithPast.installation]?.state, .unknown(.conflictingRecords))

        for row in directory.unknown {
            let zh = row.label(isEnglish: false)
            let en = row.label(isEnglish: true)
            XCTAssertEqual(zh, "系统上次记录打开 · 未知")
            XCTAssertEqual(en, "System last recorded open · Unknown")
            XCTAssertFalse(zh.contains("从未使用"))
            XCTAssertFalse(en.lowercased().contains("never used"))
        }
    }

    func testRunningAppsAreSeparatedFromIdleSorting() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let runningOnly = AppLastUseInstallation(
            installation: key(1, 30, "com.example.running.only"),
            displayName: "RunningOnly",
            path: "/Applications/RunningOnly.app"
        )
        let runningWithHistory = AppLastUseInstallation(
            installation: key(1, 31, "com.example.running.history"),
            displayName: "RunningWithHistory",
            path: "/Applications/RunningWithHistory.app"
        )
        let runningWithFuture = AppLastUseInstallation(
            installation: key(1, 33, "com.example.running.future"),
            displayName: "RunningWithFuture",
            path: "/Applications/RunningWithFuture.app"
        )
        let runningWithConflict = AppLastUseInstallation(
            installation: key(1, 34, "com.example.running.conflict"),
            displayName: "RunningWithConflict",
            path: "/Applications/RunningWithConflict.app"
        )
        let idle = AppLastUseInstallation(
            installation: key(1, 32, "com.example.idle"),
            displayName: "Idle",
            path: "/Applications/Idle.app"
        )

        let directory = AppLastUsePresenter.build(
            installations: [idle, runningWithConflict, runningWithFuture, runningWithHistory, runningOnly],
            evidences: [
                AppLastUseEvidence(installation: runningOnly.installation, kind: .running),
                AppLastUseEvidence(installation: runningWithHistory.installation, kind: .running),
                AppLastUseEvidence(installation: runningWithHistory.installation, kind: .lastOpened(now.addingTimeInterval(-30 * 86_400))),
                AppLastUseEvidence(installation: runningWithFuture.installation, kind: .running),
                AppLastUseEvidence(installation: runningWithFuture.installation, kind: .lastOpened(now.addingTimeInterval(600))),
                AppLastUseEvidence(installation: runningWithConflict.installation, kind: .running),
                AppLastUseEvidence(installation: runningWithConflict.installation, kind: .lastOpened(now.addingTimeInterval(-3600))),
                AppLastUseEvidence(installation: runningWithConflict.installation, kind: .lastOpened(now.addingTimeInterval(-7200))),
                AppLastUseEvidence(installation: idle.installation, kind: .lastOpened(now.addingTimeInterval(-5 * 86_400))),
            ],
            now: now,
            calendar: utcCalendar()
        )

        XCTAssertEqual(directory.recordedOldestFirst.map(\.id), [idle.installation])
        XCTAssertEqual(
            directory.running.map(\.id),
            [runningWithConflict.installation, runningWithFuture.installation, runningWithHistory.installation, runningOnly.installation]
        )
        for row in directory.running {
            XCTAssertEqual(row.state, .running)
            XCTAssertNil(row.elapsedDays)
            XCTAssertNil(row.formattedDate)
            XCTAssertEqual(row.label(isEnglish: false), "运行中")
            XCTAssertEqual(row.label(isEnglish: true), "Running")
        }
        XCTAssertTrue(directory.unknown.isEmpty)
    }

    func testBoundaryTodayAndTimeZoneMidnightFormatting() {
        // UTC 2025-10-09 23:00:00 -> Shanghai 2025-10-10 07:00:00
        let now = Date(timeIntervalSince1970: 1_760_050_800)
        // UTC 2025-10-09 18:00:00 -> Shanghai 2025-10-10 02:00:00（同一自然日）
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        // UTC 2025-10-09 15:00:00 -> Shanghai 2025-10-09 23:00:00（跨午夜：上海 1 天前，UTC 今天）
        let eightHoursAgo = now.addingTimeInterval(-8 * 3600)

        let todayApp = AppLastUseInstallation(
            installation: key(1, 40, "com.example.today"),
            displayName: "Today",
            path: "/Applications/Today.app"
        )
        let crossMidnightApp = AppLastUseInstallation(
            installation: key(1, 41, "com.example.midnight"),
            displayName: "Midnight",
            path: "/Applications/Midnight.app"
        )
        let exactNowApp = AppLastUseInstallation(
            installation: key(1, 42, "com.example.exact"),
            displayName: "Exact",
            path: "/Applications/Exact.app"
        )

        let utcDirectory = AppLastUsePresenter.build(
            installations: [todayApp, crossMidnightApp, exactNowApp],
            evidences: [
                AppLastUseEvidence(installation: todayApp.installation, kind: .lastOpened(fiveHoursAgo)),
                AppLastUseEvidence(installation: crossMidnightApp.installation, kind: .lastOpened(eightHoursAgo)),
                AppLastUseEvidence(installation: exactNowApp.installation, kind: .lastOpened(now)),
            ],
            now: now,
            calendar: utcCalendar()
        )
        let shanghaiDirectory = AppLastUsePresenter.build(
            installations: [todayApp, crossMidnightApp, exactNowApp],
            evidences: [
                AppLastUseEvidence(installation: todayApp.installation, kind: .lastOpened(fiveHoursAgo)),
                AppLastUseEvidence(installation: crossMidnightApp.installation, kind: .lastOpened(eightHoursAgo)),
                AppLastUseEvidence(installation: exactNowApp.installation, kind: .lastOpened(now)),
            ],
            now: now,
            calendar: shanghaiCalendar()
        )

        let utcByID = Dictionary(uniqueKeysWithValues: utcDirectory.recordedOldestFirst.map { ($0.id, $0) })
        let shByID = Dictionary(uniqueKeysWithValues: shanghaiDirectory.recordedOldestFirst.map { ($0.id, $0) })

        XCTAssertEqual(utcByID[exactNowApp.installation]?.elapsedDays, 0)
        XCTAssertEqual(utcByID[exactNowApp.installation]?.label(isEnglish: false), "系统上次记录打开 · 今天（2025-10-09）")
        XCTAssertEqual(utcByID[exactNowApp.installation]?.label(isEnglish: true), "System last recorded open · Today (2025-10-09)")

        XCTAssertEqual(utcByID[crossMidnightApp.installation]?.elapsedDays, 0)
        XCTAssertEqual(shByID[crossMidnightApp.installation]?.elapsedDays, 1)
        XCTAssertEqual(shByID[crossMidnightApp.installation]?.label(isEnglish: false), "系统上次记录打开 · 1 天前（2025-10-09）")
        XCTAssertEqual(shByID[crossMidnightApp.installation]?.label(isEnglish: true), "System last recorded open · 1d ago (2025-10-09)")
        XCTAssertEqual(shByID[todayApp.installation]?.elapsedDays, 0)
        XCTAssertEqual(shByID[todayApp.installation]?.formattedDate, "2025-10-10")
    }

    func testDeterministicOldestFirstSortingAndDeduplication() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let oldest = AppLastUseInstallation(installation: key(1, 50, "com.example.z"), displayName: "Z", path: "/Applications/Z.app")
        let tieA = AppLastUseInstallation(installation: key(1, 51, "com.example.a"), displayName: "A", path: "/Applications/A.app")
        let tieB = AppLastUseInstallation(installation: key(1, 52, "com.example.b"), displayName: "B", path: "/Applications/B.app")
        let recent = AppLastUseInstallation(installation: key(1, 53, "com.example.r"), displayName: "R", path: "/Applications/R.app")

        let evidences = [
            AppLastUseEvidence(installation: oldest.installation, kind: .lastOpened(now.addingTimeInterval(-90 * 86_400))),
            AppLastUseEvidence(installation: tieA.installation, kind: .lastOpened(now.addingTimeInterval(-20 * 86_400))),
            AppLastUseEvidence(installation: tieB.installation, kind: .lastOpened(now.addingTimeInterval(-20 * 86_400))),
            AppLastUseEvidence(installation: recent.installation, kind: .lastOpened(now.addingTimeInterval(-2 * 86_400))),
        ]

        let tieADuplicateRenamed = AppLastUseInstallation(
            installation: tieA.installation, displayName: "A (Alias)", path: tieA.path
        )
        let forward = AppLastUsePresenter.build(
            installations: [oldest, tieADuplicateRenamed, tieA, tieB, recent],
            evidences: evidences,
            now: now,
            calendar: utcCalendar()
        )
        let reversed = AppLastUsePresenter.build(
            installations: [recent, tieB, tieA, tieADuplicateRenamed, oldest],
            evidences: evidences.reversed(),
            now: now,
            calendar: utcCalendar()
        )

        XCTAssertEqual(forward, reversed)
        XCTAssertEqual(
            forward.recordedOldestFirst.map(\.id),
            [oldest.installation, tieA.installation, tieB.installation, recent.installation]
        )
        XCTAssertEqual(forward.recordedOldestFirst[1].displayName, "A")
        XCTAssertEqual(reversed.recordedOldestFirst[1].displayName, "A")
    }
}
