import AppKit
import os
import SwiftUI
import XCTest
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller

/// 主窗口骨架、多语言体系、FDA 权限引导与只读菜单栏哨兵单元测试。
final class ShellTests: XCTestCase {
    func testAppDestinationCompletenessAndOrder() {
        let expectedOrder: [AppDestination] = [
            .overview,
            .growth,
            .reclaim,
            .uninstall,
            .leftovers,
            .clean,
            .menuBar
        ]

        XCTAssertEqual(AppDestination.allCases, expectedOrder)
        XCTAssertEqual(AppDestination.allCases.count, 7)

        let catalog = LocalizedCatalog.load()
        for destination in AppDestination.allCases {
            XCTAssertFalse(catalog.string(forKey: destination.titleKey, localeIdentifier: "zh-Hans").isEmpty)
            XCTAssertFalse(catalog.string(forKey: destination.titleKey, localeIdentifier: "en").isEmpty)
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

        // 1. 默认无探针：保守返回未知/有限覆盖，不宣称完整覆盖，且不自动打开系统设置
        let defaultRecorder = URLRecorder()
        let defaultChecker = FDAChecker(openURLHandler: { defaultRecorder.append($0) })
        XCTAssertEqual(defaultChecker.lastProbeOutcome, .unknown)
        XCTAssertEqual(defaultChecker.status, .notDetermined)
        XCTAssertFalse(defaultChecker.isFullCoverageConfirmed)
        XCTAssertTrue(defaultChecker.hasCoverageGap)
        XCTAssertEqual(defaultChecker.coverageGaps.count, 4)
        XCTAssertEqual(defaultChecker.observableScope, .unverified)
        defaultChecker.refresh()
        XCTAssertTrue(defaultRecorder.urls.isEmpty, "启动与重新检测绝不能自动打开系统设置")

        // 2. 注入单点可达：即使某单点可读，也不推断授权已授予或全盘覆盖
        let singlePathChecker = FDAChecker(
            probe: StaticFDAProbe(outcome: .singlePathReadable),
            observableScope: .userReadableDefault
        )
        XCTAssertEqual(singlePathChecker.lastProbeOutcome, .singlePathReadable)
        XCTAssertEqual(singlePathChecker.status, .notDetermined)
        XCTAssertFalse(singlePathChecker.isFullCoverageConfirmed)
        XCTAssertTrue(singlePathChecker.hasCoverageGap)
        XCTAssertEqual(singlePathChecker.coverageGaps.count, 4)
        XCTAssertEqual(singlePathChecker.observableScope, .userReadableDefault)

        // 3. 注入拒绝状态：明确点击才打开系统设置
        let deniedRecorder = URLRecorder()
        let deniedChecker = FDAChecker(
            probe: StaticFDAProbe(outcome: .denied),
            openURLHandler: { deniedRecorder.append($0) }
        )
        XCTAssertEqual(deniedChecker.status, .denied)
        XCTAssertFalse(deniedChecker.isFullCoverageConfirmed)
        XCTAssertTrue(deniedChecker.hasCoverageGap)
        XCTAssertEqual(deniedChecker.coverageGaps.count, 4)
        XCTAssertEqual(deniedChecker.statusTitleKey, "fda.status.denied")

        deniedChecker.refresh()
        XCTAssertTrue(deniedRecorder.urls.isEmpty)
        deniedChecker.openSystemSettings()
        XCTAssertEqual(deniedRecorder.urls, [FDAChecker.systemSettingsPrivacyURL].compactMap { $0 })

        // 4. 注入未知状态
        let notDeterminedChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        XCTAssertEqual(notDeterminedChecker.status, .notDetermined)
        XCTAssertTrue(notDeterminedChecker.hasCoverageGap)
        XCTAssertFalse(notDeterminedChecker.coverageGaps.isEmpty)
        XCTAssertEqual(notDeterminedChecker.statusTitleKey, "fda.status.not_determined")

        // 5. 授权状态与可观测扫描范围分离验证
        notDeterminedChecker.updateObservableScope(.userReadableDefault)
        XCTAssertEqual(notDeterminedChecker.observableScope, .userReadableDefault)
        XCTAssertEqual(notDeterminedChecker.status, .notDetermined)
        XCTAssertTrue(notDeterminedChecker.hasCoverageGap)

        // 6. 仅授权 + 扫描证据 .verifiedComplete 均确认时才呈现完整覆盖
        let grantedAndVerifiedChecker = FDAChecker(
            probe: StaticFDAProbe(outcome: .explicitlyConfirmedGranted),
            observableScope: .verifiedComplete
        )
        XCTAssertEqual(grantedAndVerifiedChecker.status, .granted)
        XCTAssertTrue(grantedAndVerifiedChecker.isFullCoverageConfirmed)
        XCTAssertFalse(grantedAndVerifiedChecker.hasCoverageGap)
        XCTAssertTrue(grantedAndVerifiedChecker.coverageGaps.isEmpty)
        XCTAssertEqual(grantedAndVerifiedChecker.statusTitleKey, "fda.status.granted")
        XCTAssertEqual(grantedAndVerifiedChecker.coverageBannerKey, "fda.coverage.full")
        XCTAssertEqual(grantedAndVerifiedChecker.observableScope, .verifiedComplete)
    }

    @MainActor
    func testGrantedAuthorizationWithUnverifiedScanStillShowsUnknownCoverageAndBanner() {
        let catalog = LocalizedCatalog.load()
        let checker = FDAChecker(
            probe: StaticFDAProbe(outcome: .explicitlyConfirmedGranted),
            observableScope: .unverified
        )

        XCTAssertEqual(checker.status, .granted)
        XCTAssertFalse(checker.isFullCoverageConfirmed)
        XCTAssertTrue(checker.hasCoverageGap)
        XCTAssertEqual(checker.coverageBannerKey, "fda.coverage.unverified_banner")
        XCTAssertEqual(checker.coverageGaps.map(\.id), ["scan_pending"])

        let zhBanner = catalog.string(forKey: checker.coverageBannerKey, localeIdentifier: "zh-Hans")
        let enBanner = catalog.string(forKey: checker.coverageBannerKey, localeIdentifier: "en")
        XCTAssertTrue(zhBanner.contains("未知"))
        XCTAssertTrue(enBanner.lowercased().contains("unknown"))
        XCTAssertNotEqual(checker.coverageBannerKey, "fda.coverage.full")
    }

    @MainActor
    func testGrantedAuthorizationWithPartialScanScopeShowsLimitedCoverageAndBanner() {
        let catalog = LocalizedCatalog.load()
        let checker = FDAChecker(
            probe: StaticFDAProbe(outcome: .explicitlyConfirmedGranted),
            observableScope: .userReadableDefault
        )

        XCTAssertEqual(checker.status, .granted)
        XCTAssertFalse(checker.isFullCoverageConfirmed)
        XCTAssertTrue(checker.hasCoverageGap)
        XCTAssertEqual(checker.coverageBannerKey, "fda.coverage.limited_banner")
        XCTAssertEqual(checker.coverageGaps.map(\.id), ["partial_scope"])

        let zhBanner = catalog.string(forKey: checker.coverageBannerKey, localeIdentifier: "zh-Hans")
        let enBanner = catalog.string(forKey: checker.coverageBannerKey, localeIdentifier: "en")
        XCTAssertTrue(zhBanner.contains("受限"))
        XCTAssertTrue(enBanner.lowercased().contains("limited"))

        // 切换为 expandedPartial 时同样保持非完整覆盖
        checker.updateObservableScope(.expandedPartial)
        XCTAssertEqual(checker.status, .granted)
        XCTAssertFalse(checker.isFullCoverageConfirmed)
        XCTAssertTrue(checker.hasCoverageGap)
        XCTAssertEqual(checker.coverageBannerKey, "fda.coverage.limited_banner")
        XCTAssertEqual(checker.coverageGaps.map(\.id), ["partial_scope"])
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
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .denied))
        )

        // 空态验证
        XCTAssertFalse(shellState.sentinelState.isLowSpaceWarning)
        XCTAssertEqual(shellState.sentinelState.menuBarLabelText(using: localization), "--")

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

        // 校验全仓各底层模块与枚举声明的每一个 i18n Key 均已在 Localizable.xcstrings 中完整定义
        let requiredModuleKeys =
            HardcodedDenylist.allLocalizationKeys
            + SpaceReclaimScanner.allLocalizationKeys
            + AppUninstallArtifactScanner.allLocalizationKeys
            + LocalLeftoverScanner.allLocalizationKeys
            + DevEnvironmentScanner.allLocalizationKeys
            + AppDestination.allCases.map(\.sidebarTitleKey)
            + AppAppearancePreference.allCases.map(\.titleKey)

        let missingRequired = Set(requiredModuleKeys).filter { !catalog.containsKey($0) }.sorted()
        XCTAssertEqual(missingRequired, [], "存在未收录进 Localizable.xcstrings 的模块词条键")

        // 校验除语言自称（简体中文）外，所有英文词条绝不夹杂中文字符
        let allowedCJKInEnglish: Set<String> = ["settings.language.zh_hans"]
        var cjkLeaks: [String] = []
        for key in catalog.allKeys where !allowedCJKInEnglish.contains(key) {
            let enValue = catalog.string(forKey: key, localeIdentifier: "en")
            if enValue.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                cjkLeaks.append("\(key)=\(enValue)")
            }
        }
        XCTAssertEqual(cjkLeaks, [], "英文词典不应泄漏中文字符")
    }

    func testLocalizedCatalogLoadsBothCompiledLprojStringsAndRawXCStringCatalogBundles() throws {
        let sandbox = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG-L10nBundleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // 形态 A：模拟 M4 Xcode `.process("Resources")` 编译产出的 *.lproj/Localizable.strings（无 .xcstrings 文件）
        let compiledBundleURL = sandbox.appendingPathComponent("CompiledLproj.bundle", isDirectory: true)
        let zhDir = compiledBundleURL.appendingPathComponent("zh-Hans.lproj", isDirectory: true)
        let enDir = compiledBundleURL.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: zhDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        let zhPlist: [String: String] = [
            "radar.title": "空间暴增雷达",
            "sidebar.nav.uninstall": "软件卸载",
            "reclaim.footer.selected_summary": "已选 {0} 项 · 预计移入废纸篓约 {1}"
        ]
        let enPlist: [String: String] = [
            "radar.title": "Burst Radar",
            "sidebar.nav.uninstall": "App Uninstaller",
            "reclaim.footer.selected_summary": "{0} selected · ~{1} to Trash"
        ]
        try PropertyListSerialization.data(fromPropertyList: zhPlist, format: .binary, options: 0)
            .write(to: zhDir.appendingPathComponent("Localizable.strings"))
        try PropertyListSerialization.data(fromPropertyList: enPlist, format: .binary, options: 0)
            .write(to: enDir.appendingPathComponent("Localizable.strings"))

        let compiledBundle = try XCTUnwrap(Bundle(url: compiledBundleURL))
        let compiledCatalog = LocalizedCatalog.load(from: compiledBundle)
        XCTAssertEqual(compiledCatalog.string(forKey: "radar.title", localeIdentifier: "zh-Hans"), "空间暴增雷达")
        XCTAssertEqual(compiledCatalog.string(forKey: "radar.title", localeIdentifier: "en"), "Burst Radar")
        XCTAssertEqual(compiledCatalog.string(forKey: "sidebar.nav.uninstall", localeIdentifier: "en"), "App Uninstaller")
        XCTAssertEqual(
            compiledCatalog.format(key: "reclaim.footer.selected_summary", arguments: ["3", "2.1 GB"], localeIdentifier: "en"),
            "3 selected · ~2.1 GB to Trash"
        )
        XCTAssertEqual(compiledCatalog.missingKeys(for: "zh-Hans"), [])
        XCTAssertEqual(compiledCatalog.missingKeys(for: "en"), [])

        // 形态 B：模拟 SwiftPM 命令行原样复制的 Localizable.xcstrings（无 .lproj）
        let rawBundleURL = sandbox.appendingPathComponent("RawXCString.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: rawBundleURL, withIntermediateDirectories: true)
        let rawJSON = """
        {
          "sourceLanguage": "zh-Hans",
          "strings": {
            "radar.title": {
              "localizations": {
                "zh-Hans": { "stringUnit": { "state": "translated", "value": "空间暴增雷达" } },
                "en": { "stringUnit": { "state": "translated", "value": "Burst Radar" } }
              }
            }
          },
          "version": "1.0"
        }
        """
        try Data(rawJSON.utf8).write(to: rawBundleURL.appendingPathComponent("Localizable.xcstrings"))

        let rawBundle = try XCTUnwrap(Bundle(url: rawBundleURL))
        let rawCatalog = LocalizedCatalog.load(from: rawBundle)
        XCTAssertEqual(rawCatalog.string(forKey: "radar.title", localeIdentifier: "zh-Hans"), "空间暴增雷达")
        XCTAssertEqual(rawCatalog.string(forKey: "radar.title", localeIdentifier: "en"), "Burst Radar")
    }

    @MainActor
    func testMainWindowAllSevenRoutesAndSettingsTabsMountReadOnlyInBothLanguages() {
        _ = NSApplication.shared
        let probe = SpyShellFDAProbe(outcome: .unknown)
        let fdaChecker = FDAChecker(
            probe: probe,
            observableScope: .unverified,
            openURLHandler: { url in
                XCTFail("只读启动冒烟不应打开系统设置 URL：\(url)")
            }
        )
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let baselineProbeCalls = probe.callCount
        let shellState = AppShellState(
            selectedDestination: .overview,
            localization: localization,
            fdaChecker: fdaChecker
        )

        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: MainWindowView.defaultWindowWidth,
                height: MainWindowView.defaultWindowHeight
            ),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: MainWindowView(shellState: shellState))
        window.contentView = hosting
        defer {
            shellState.spaceReclaim.cancelTasks()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible, "冒烟窗口不得显示在用户桌面")
        XCTAssertFalse(window.isKeyWindow, "冒烟窗口不得抢占键盘焦点")

        let languages: [AppLanguagePreference] = [.zhHans, .en]
        let sizes: [NSSize] = [
            NSSize(width: MainWindowView.defaultWindowWidth, height: MainWindowView.defaultWindowHeight),
            NSSize(width: 1360, height: 920)
        ]

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(window.contentMinSize.width, MainWindowView.defaultWindowWidth)
        XCTAssertEqual(window.contentMinSize.height, MainWindowView.defaultWindowHeight)
        XCTAssertGreaterThanOrEqual(MainWindowView.sidebarMinWidth, 212, "侧栏最小宽度需确保 SpaceGuard 品牌标题单行不换行")
        XCTAssertGreaterThanOrEqual(MainWindowView.sidebarIdealWidth, MainWindowView.sidebarMinWidth)
        XCTAssertGreaterThanOrEqual(MainWindowView.sidebarMaxWidth, MainWindowView.sidebarIdealWidth)

        for language in languages {
            localization.setPreference(language)
            for size in sizes {
                window.setContentSize(size)
                for destination in AppDestination.allCases {
                    shellState.navigate(to: destination)
                    hosting.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    XCTAssertEqual(shellState.selectedDestination, destination)
                    XCTAssertGreaterThan(hosting.bounds.width, 0)
                    XCTAssertGreaterThan(hosting.bounds.height, 0)
                    XCTAssertEqual(
                        probe.callCount, baselineProbeCalls,
                        "[\(language.rawValue)/\(Int(size.width))x\(Int(size.height))/\(destination.rawValue)] 切换路由不应新增触发 FDA 探针"
                    )
                }
            }

            // 设置页离屏只读挂载
            let settingsHost = NSHostingView(rootView: SettingsView(shellState: shellState))
            settingsHost.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            settingsHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(settingsHost.bounds.width, 0)
            XCTAssertGreaterThan(settingsHost.bounds.height, 0)
            XCTAssertEqual(probe.callCount, baselineProbeCalls)

            // 菜单栏哨兵离屏只读挂载
            let menuHost = NSHostingView(rootView: MenuBarSentinelView(shellState: shellState))
            menuHost.frame = NSRect(x: 0, y: 0, width: 320, height: 320)
            menuHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(menuHost.bounds.width, 0)
            XCTAssertGreaterThan(menuHost.bounds.height, 0)
            XCTAssertEqual(probe.callCount, baselineProbeCalls)
        }
    }

    @MainActor
    func testAppearancePreferencePersistenceAndLightDarkToggle() {
        final class MemoryAppearanceStore: AppearancePreferenceStore, @unchecked Sendable {
            private let lock = NSLock()
            private var value: AppAppearancePreference
            init(initial: AppAppearancePreference = .system) { self.value = initial }
            func loadAppearance() -> AppAppearancePreference {
                lock.lock(); defer { lock.unlock() }; return value
            }
            func saveAppearance(_ preference: AppAppearancePreference) {
                lock.lock(); defer { lock.unlock() }; value = preference
            }
        }

        let store = MemoryAppearanceStore(initial: .system)
        let shell = AppShellState(appearanceStore: store)
        XCTAssertEqual(shell.appearancePreference, .system)
        XCTAssertNil(shell.appearancePreference.colorScheme)

        shell.setAppearancePreference(.dark, applyToApplication: false)
        XCTAssertEqual(shell.appearancePreference, .dark)
        XCTAssertEqual(shell.appearancePreference.colorScheme, .dark)
        XCTAssertEqual(store.loadAppearance(), .dark)

        // 重建实例应恢复上次持久化的黑夜模式
        let reloaded = AppShellState(appearanceStore: store)
        XCTAssertEqual(reloaded.appearancePreference, .dark)

        // 切回浅色模式
        reloaded.setAppearancePreference(.light, applyToApplication: false)
        XCTAssertEqual(reloaded.appearancePreference.colorScheme, .light)
        XCTAssertEqual(store.loadAppearance(), .light)
    }

    private final class SpyShellFDAProbe: FDAProbe {
        private let outcome: FDAProbeOutcome
        private let counter = OSAllocatedUnfairLock(initialState: 0)

        init(outcome: FDAProbeOutcome) {
            self.outcome = outcome
        }

        var callCount: Int {
            counter.withLock { $0 }
        }

        func probeOutcome() -> FDAProbeOutcome {
            counter.withLock { $0 += 1 }
            return outcome
        }
    }
}
