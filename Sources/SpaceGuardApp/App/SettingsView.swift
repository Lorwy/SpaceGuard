import SwiftUI

/// 设置页：提供外观模式（跟随系统 / 浅色 / 深色）、暴增雷达参数（层级与阈值）及三态语言切换。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss

    private var localization: LocalizationController {
        shellState.localization
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                FreshIconBadge(
                    systemName: "slider.horizontal.3",
                    color: SpaceGuardTheme.brandTeal,
                    size: 34,
                    iconSize: 16
                )
                Text(localization.text("settings.title"))
                    .font(.system(.title2, design: .rounded, weight: .bold))
                Spacer()
                Button(localization.text("settings.action.close")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(SpaceGuardTheme.brandTeal)
                .keyboardShortcut(.defaultAction)
            }

            Form {
                Section(isEnglish ? "Appearance" : "外观模式") {
                    Picker(
                        isEnglish ? "Theme" : "显示模式",
                        selection: Binding(
                            get: { shellState.appearancePreference },
                            set: { shellState.setAppearancePreference($0) }
                        )
                    ) {
                        ForEach(AppAppearancePreference.allCases) { mode in
                            Label(mode.displayTitle(isEnglish: isEnglish), systemImage: mode.symbolName)
                                .tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section(isEnglish ? "Burst Radar Monitoring" : "暴增雷达监控") {
                    Stepper(
                        value: Binding(
                            get: { shellState.radarPreferences.maxDepth },
                            set: { shellState.radarPreferences.maxDepth = $0 }
                        ),
                        in: RadarPreferences.allowedDepthRange
                    ) {
                        HStack {
                            Text(isEnglish ? "Max scan depth from root" : "根目录最大下沉层级")
                            Spacer()
                            Text(isEnglish
                                 ? "\(shellState.radarPreferences.maxDepth) levels"
                                 : "最多 \(shellState.radarPreferences.maxDepth) 层")
                                .font(.body.monospacedDigit().weight(.medium))
                        }
                    }

                    Text(isEnglish
                         ? "Default is 5 levels. Deeper growth automatically rolls up into the deepest tracked folder."
                         : "默认 5 层；超过该深度的增量会自动归并到最末层目录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Stepper(
                        value: Binding(
                            get: { shellState.radarPreferences.burstThresholdMB },
                            set: { newValue in
                                shellState.radarPreferences.burstThresholdMB = newValue
                                shellState.burstRadar.refreshThresholdClassification()
                            }
                        ),
                        in: RadarPreferences.allowedBurstThresholdMBRange,
                        step: 50
                    ) {
                        HStack {
                            Text(isEnglish ? "Burst alert threshold" : "暴增告警阈值")
                            Spacer()
                            Text("\(shellState.radarPreferences.burstThresholdMB) MB")
                                .font(.body.monospacedDigit().weight(.medium))
                        }
                    }

                    HStack(spacing: 6) {
                        Text(isEnglish ? "Quick presets:" : "常用阈值：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(RadarPreferences.presetThresholdMBs, id: \.self) { mb in
                            Button(mb >= 1024 ? "1 GB" : "\(mb) MB") {
                                shellState.radarPreferences.burstThresholdMB = mb
                                shellState.burstRadar.refreshThresholdClassification()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(shellState.radarPreferences.burstThresholdMB == mb ? SpaceGuardTheme.brandTeal : nil)
                        }
                    }
                }

                Section(isEnglish ? "Language" : "界面语言") {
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
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 430)
    }
}
