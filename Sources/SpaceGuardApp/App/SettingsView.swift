import SwiftUI

/// 设置页选项卡：通用语言设置与默认关闭的端内 AI 离线模拟宿主页。
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case aiInterpreter

    var id: String { rawValue }
}

/// 设置页：提供三态语言切换（跟随系统 / 简体中文 / English）与默认关闭的端内 AI 解释器离线模拟入口。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab
    @State private var aiViewModel: AIInterpreterViewModel

    init(
        shellState: AppShellState,
        initialTab: SettingsTab = .general,
        aiViewModel: AIInterpreterViewModel? = nil
    ) {
        self.shellState = shellState
        self._selectedTab = State(initialValue: initialTab)
        let resolvedLocale = AIInterpreterSettingsHostView.resolvedAILocale(for: shellState.localization)
        self._aiViewModel = State(
            initialValue: aiViewModel ?? AIInterpreterSettingsHostView.makeOfflineViewModel(locale: resolvedLocale)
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
