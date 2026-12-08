import SwiftUI

/// 设置页：提供三态语言切换（跟随系统 / 简体中文 / English）与当前有效 Locale 预览。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(localization.text("settings.title"))
                    .font(.title2.bold())
                Spacer()
                Button(localization.text("settings.action.close")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }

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

            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                Text(localization.text("app.readonly.notice"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(minWidth: 460, minHeight: 240)
    }
}
