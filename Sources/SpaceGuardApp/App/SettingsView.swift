import SwiftUI

/// 设置页：提供外观模式（跟随系统 / 浅色 / 深色）、暴增雷达参数（层级与阈值）及三态语言切换。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss

    private var localization: LocalizationController {
        shellState.localization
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
                .buttonStyle(.fresh(.primary, size: .compact))
                .keyboardShortcut(.defaultAction)
            }

            Form {
                Section(localization.text("settings.section.appearance")) {
                    Picker(
                        localization.text("settings.appearance.label"),
                        selection: Binding(
                            get: { shellState.appearancePreference },
                            set: { shellState.setAppearancePreference($0) }
                        )
                    ) {
                        ForEach(AppAppearancePreference.allCases) { mode in
                            Label(localization.text(mode.titleKey), systemImage: mode.symbolName)
                                .tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section(localization.text("settings.section.radar")) {
                    Stepper(
                        value: Binding(
                            get: { shellState.radarPreferences.maxDepth },
                            set: { shellState.radarPreferences.maxDepth = $0 }
                        ),
                        in: RadarPreferences.allowedDepthRange
                    ) {
                        HStack {
                            Text(localization.text("settings.radar.depth_label"))
                            Spacer()
                            Text(localization.text("settings.radar.depth_value", "\(shellState.radarPreferences.maxDepth)"))
                                .font(.body.monospacedDigit().weight(.medium))
                        }
                    }

                    Text(localization.text("settings.radar.depth_hint"))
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
                            Text(localization.text("settings.radar.threshold_label"))
                            Spacer()
                            Text("\(shellState.radarPreferences.burstThresholdMB) MB")
                                .font(.body.monospacedDigit().weight(.medium))
                        }
                    }

                    HStack(spacing: 6) {
                        Text(localization.text("settings.radar.presets_label"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(RadarPreferences.presetThresholdMBs, id: \.self) { mb in
                            Button(mb >= 1024 ? "1 GB" : "\(mb) MB") {
                                shellState.radarPreferences.burstThresholdMB = mb
                                shellState.burstRadar.refreshThresholdClassification()
                            }
                            .buttonStyle(.fresh(
                                shellState.radarPreferences.burstThresholdMB == mb ? .tinted(SpaceGuardTheme.brandTeal) : .secondary,
                                size: .mini
                            ))
                        }
                    }
                }

                Section(localization.text("settings.section.language")) {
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
