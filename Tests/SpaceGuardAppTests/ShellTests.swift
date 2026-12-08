import XCTest
@testable import SpaceGuardApp
import SpaceGuardCore

/// 主窗口骨架、多语言体系、FDA 权限引导与只读菜单栏哨兵单元测试。
final class ShellTests: XCTestCase {
    func testAppDestinationCompletenessAndOrder() {
        let expectedOrder: [AppDestination] = [
            .overview,
            .radar,
            .growth,
            .clean,
            .uninstall,
            .leftovers,
            .operations
        ]

        XCTAssertEqual(AppDestination.allCases, expectedOrder)
        XCTAssertEqual(AppDestination.allCases.count, 7)

        let catalog = LocalizedCatalog.load()
        for destination in AppDestination.allCases {
            XCTAssertFalse(catalog.string(forKey: destination.titleKey, localeIdentifier: "zh-Hans").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.titleKey, localeIdentifier: "en").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.subtitleKey, localeIdentifier: "zh-Hans").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.subtitleKey, localeIdentifier: "en").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.placeholderKey, localeIdentifier: "zh-Hans").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.placeholderKey, localeIdentifier: "en").isEmpty)
        }
    }

    @MainActor
    func testLanguagePreferenceSwitchingUpdatesLocaleAndLocalizedTextImmediately() {
        let store = InMemoryLanguagePreferenceStore(initial: .system)
        let controller = LocalizationController(
            store: store,
            catalog: LocalizedCatalog.load(),
            systemLanguagesProvider: { ["en-US"] }
        )

        // 跟随英文系统时解析为 "en"
        XCTAssertEqual(controller.preference, .system)
        XCTAssertEqual(controller.effectiveLocaleIdentifier, "en")
        XCTAssertEqual(controller.text("nav.overview.title"), "Overview")

        // 切换为简体中文后立即生效
        controller.setPreference(.zhHans)
        XCTAssertEqual(controller.effectiveLocaleIdentifier, "zh-Hans")
        XCTAssertEqual(controller.locale.identifier, "zh-Hans")
        XCTAssertEqual(controller.text("nav.overview.title"), "总览仪表盘")
        XCTAssertEqual(store.loadPreference(), .zhHans)

        // 切换为英文后立即生效
        controller.setPreference(.en)
        XCTAssertEqual(controller.effectiveLocaleIdentifier, "en")
        XCTAssertEqual(controller.text("nav.overview.title"), "Overview")
        XCTAssertEqual(store.loadPreference(), .en)

        // 跟随中文系统时解析为 "zh-Hans"
        let zhSystemController = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .system),
            catalog: LocalizedCatalog.load(),
            systemLanguagesProvider: { ["zh-Hans-CN", "en-US"] }
        )
        XCTAssertEqual(zhSystemController.effectiveLocaleIdentifier, "zh-Hans")
        XCTAssertEqual(zhSystemController.text("fda.action.recheck"), "重新检测")
    }

    @MainActor
    func testFDACheckerInjectedStatesAndCoverageGaps() {
        final class URLRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                defer { lock.unlock() }
                urls.append(url)
            }
        }

        let recorder = URLRecorder()
        let deniedChecker = FDAChecker(
            probe: StaticFDAProbe(status: .denied),
            openURLHandler: { recorder.append($0) }
        )
        XCTAssertEqual(deniedChecker.status, .denied)
        XCTAssertTrue(deniedChecker.hasCoverageGap)
        XCTAssertEqual(deniedChecker.coverageGaps.count, 3)
        XCTAssertEqual(deniedChecker.statusTitleKey, "fda.status.denied")

        deniedChecker.openSystemSettings()
        XCTAssertEqual(recorder.urls.first, FDAChecker.systemSettingsPrivacyURL)

        let notDeterminedChecker = FDAChecker(probe: StaticFDAProbe(status: .notDetermined))
        XCTAssertEqual(notDeterminedChecker.status, .notDetermined)
        XCTAssertTrue(notDeterminedChecker.hasCoverageGap)
        XCTAssertFalse(notDeterminedChecker.coverageGaps.isEmpty)
        XCTAssertEqual(notDeterminedChecker.statusTitleKey, "fda.status.not_determined")

        let grantedChecker = FDAChecker(probe: StaticFDAProbe(status: .granted))
        XCTAssertEqual(grantedChecker.status, .granted)
        XCTAssertFalse(grantedChecker.hasCoverageGap)
        XCTAssertTrue(grantedChecker.coverageGaps.isEmpty)
        XCTAssertEqual(grantedChecker.statusTitleKey, "fda.status.granted")
    }

    @MainActor
    func testMenuBarSentinelEmptyAndLowSpaceWarningStates() {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let shellState = AppShellState(
            sentinelState: MenuBarSentinelState(),
            localization: localization,
            fdaChecker: FDAChecker(probe: StaticFDAProbe(status: .denied))
        )

        // 空态验证
        XCTAssertFalse(shellState.sentinelState.isLowSpaceWarning)
        XCTAssertEqual(shellState.sentinelState.menuBarLabelText(using: localization), "--")
        XCTAssertFalse(shellState.sentinelState.isRadarPaused)

        shellState.toggleRadarPaused()
        XCTAssertTrue(shellState.sentinelState.isRadarPaused)

        // 注入正常容量（可用 50 GB，阈值 20 GB）
        shellState.updateCapacitySummary(
            DiskCapacitySummary(
                totalBytes: 500_000_000_000,
                availableBytes: 50_000_000_000,
                usedBytes: 450_000_000_000,
                warningThresholdBytes: 20_000_000_000
            )
        )
        XCTAssertFalse(shellState.sentinelState.isLowSpaceWarning)
        XCTAssertNotEqual(shellState.sentinelState.menuBarLabelText(using: localization), "--")

        // 注入低空间预警（可用 8 GB，阈值 20 GB）
        shellState.updateCapacitySummary(
            DiskCapacitySummary(
                totalBytes: 500_000_000_000,
                availableBytes: 8_000_000_000,
                usedBytes: 492_000_000_000,
                warningThresholdBytes: 20_000_000_000
            )
        )
        XCTAssertTrue(shellState.sentinelState.isLowSpaceWarning)
    }

    func testLocalizableXcstringsCompletenessAndValidity() {
        let catalog = LocalizedCatalog.load()
        XCTAssertEqual(catalog.sourceLanguage, "zh-Hans")
        XCTAssertFalse(catalog.allKeys.isEmpty)

        XCTAssertEqual(catalog.missingKeys(for: "zh-Hans"), [])
        XCTAssertEqual(catalog.missingKeys(for: "en"), [])
    }
}
