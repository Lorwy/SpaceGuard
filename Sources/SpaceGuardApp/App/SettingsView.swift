import SwiftUI

/// 设置页选项卡：通用语言设置、端内 AI 离线模拟与 OTA 规则纯内存演练。
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case aiInterpreter
    case otaRules

    var id: String { rawValue }
}

/// 设置页：提供三态语言切换（跟随系统 / 简体中文 / English）、默认关闭的端内 AI 离线模拟与 OTA 规则演练入口。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab
    @State private var aiViewModel: AIInterpreterViewModel
    @State private var otaDrillViewModel: OTARulesOfflineDrillViewModel

    init(
        shellState: AppShellState,
        initialTab: SettingsTab = .general,
        aiViewModel: AIInterpreterViewModel? = nil,
        otaDrillViewModel: OTARulesOfflineDrillViewModel? = nil
    ) {
        self.shellState = shellState
        self._selectedTab = State(initialValue: initialTab)
        let resolvedLocale = AIInterpreterSettingsHostView.resolvedAILocale(for: shellState.localization)
        self._aiViewModel = State(
            initialValue: aiViewModel ?? AIInterpreterSettingsHostView.makeOfflineViewModel(locale: resolvedLocale)
        )
        self._otaDrillViewModel = State(
            initialValue: otaDrillViewModel ?? OTARulesOfflineDrillViewModel()
        )
    }

    private var localization: LocalizationController {
        shellState.localization
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(localization.text("settings.title"))
                    .font(.title2.bold())
                Spacer()
                Button(localization.text("settings.action.close")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }

            Picker(isEnglish ? "Section" : "设置分类", selection: $selectedTab) {
                Text(isEnglish ? "General & Language" : "通用与语言").tag(SettingsTab.general)
                Text(isEnglish ? "In-App AI (Offline Sim)" : "端内 AI 解释器（离线模拟）").tag(SettingsTab.aiInterpreter)
                Text(isEnglish ? "OTA Rules (Offline Drill)" : "策略热更（离线演练）").tag(SettingsTab.otaRules)
            }
            .pickerStyle(.segmented)

            switch selectedTab {
            case .general:
                Form {
                    Section {
                        Picker(
                            localization.text("settings.language.label"),
                            selection: Binding(
                                get: { localization.preference },
                                set: { localization.setPreference($0) }
                            )
                        ) {
                            ForEach(AppLanguagePreference.allCases) { option in
                                Text(localization.text(option.displayKey))
                                    .tag(option)
                            }
                        }
                        .pickerStyle(.segmented)

                        LabeledContent(localization.text("settings.language.locale_preview")) {
                            Text(localization.effectiveLocaleIdentifier)
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)

            case .aiInterpreter:
                AIInterpreterSettingsHostView(
                    localization: localization,
                    viewModel: aiViewModel
                )

            case .otaRules:
                OTARulesSettingsHostView(
                    localization: localization,
                    viewModel: otaDrillViewModel
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                Text(localization.text("app.readonly.notice"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 460)
    }
}
