import SpaceGuardUninstaller
import SwiftUI

/// 设置页：提供外观模式（跟随系统 / 浅色 / 深色）、暴增雷达参数、Git Worktree 定期守护与只读 Token 管理及三态语言切换。
struct SettingsView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.dismiss) private var dismiss

    @State private var isShowingWorktreeRoots = false
    @State private var tokenPlatform: GitHostingKind = .gitlab
    @State private var tokenHostInput = ""
    @State private var tokenSecretInput = ""
    @State private var tokenSaveMessage: String?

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

                worktreeSettingsSection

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
        .frame(minWidth: 580, minHeight: 560)
        .sheet(isPresented: $isShowingWorktreeRoots) {
            WorktreeAuthorizedRootsSheet(
                preferences: shellState.worktreePreferences,
                localization: localization,
                onApplyRescan: {
                    shellState.worktreeMonitor.scan(forceRefreshRemote: false)
                }
            )
            .environment(\.locale, localization.locale)
        }
    }

    private var worktreeSettingsSection: some View {
        let prefs = shellState.worktreePreferences
        return Section(localization.text("settings.section.worktree")) {
            Picker(
                localization.text("settings.worktree.patrol_label"),
                selection: Binding(
                    get: { prefs.patrolInterval },
                    set: { newValue in
                        prefs.patrolInterval = newValue
                        shellState.worktreeMonitor.restartPatrolSchedule()
                    }
                )
            ) {
                ForEach(WorktreePatrolInterval.allCases) { interval in
                    Text(localization.text(interval.titleKey)).tag(interval)
                }
            }
            .pickerStyle(.segmented)

            Stepper(
                value: Binding(
                    get: { prefs.idleThresholdDays },
                    set: { prefs.idleThresholdDays = $0 }
                ),
                in: WorktreePreferences.allowedIdleDaysRange
            ) {
                HStack {
                    Text(localization.text("settings.worktree.idle_days_label"))
                    Spacer()
                    Text(localization.text("settings.worktree.idle_days_value", "\(prefs.idleThresholdDays)"))
                        .font(.body.monospacedDigit().weight(.medium))
                }
            }

            HStack(spacing: 6) {
                Text(localization.text("settings.radar.presets_label"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(WorktreePreferences.presetIdleDays, id: \.self) { days in
                    Button(localization.text("settings.worktree.idle_days_value", "\(days)")) {
                        prefs.idleThresholdDays = days
                    }
                    .buttonStyle(.fresh(
                        prefs.idleThresholdDays == days ? .tinted(SpaceGuardTheme.brandTeal) : .secondary,
                        size: .mini
                    ))
                }
            }

            Toggle(
                localization.text("settings.worktree.remote_verify_toggle"),
                isOn: Binding(
                    get: { prefs.enableRemoteVerification },
                    set: { prefs.enableRemoteVerification = $0 }
                )
            )

            HStack {
                Text(localization.text("settings.worktree.roots_count", "\(prefs.roots.filter(\.isEnabled).count)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(localization.text("worktree.action.manage_roots")) {
                    isShowingWorktreeRoots = true
                }
                .buttonStyle(.fresh(.secondary, size: .mini))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(localization.text("settings.worktree.token_section_title"))
                    .font(.caption.weight(.semibold))
                Text(localization.text("settings.worktree.token_section_hint"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Picker("", selection: $tokenPlatform) {
                        Text("GitLab").tag(GitHostingKind.gitlab)
                        Text("GitHub").tag(GitHostingKind.github)
                    }
                    .labelsHidden()
                    .frame(width: 96)

                    TextField(
                        tokenPlatform == .gitlab ? "gitlab.com / git.company.com" : "github.com",
                        text: $tokenHostInput
                    )
                    .textFieldStyle(.roundedBorder)

                    SecureField(localization.text("settings.worktree.token_placeholder"), text: $tokenSecretInput)
                        .textFieldStyle(.roundedBorder)

                    Button(localization.text("settings.worktree.token_save")) {
                        let effectiveHost = tokenHostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? (tokenPlatform == .gitlab ? "gitlab.com" : "github.com")
                            : tokenHostInput
                        if prefs.saveHostToken(host: effectiveHost, token: tokenSecretInput, platform: tokenPlatform) {
                            tokenSecretInput = ""
                            tokenSaveMessage = localization.text("settings.worktree.token_saved", effectiveHost)
                        }
                    }
                    .buttonStyle(.fresh(.primary, size: .mini))
                    .disabled(tokenSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let tokenSaveMessage {
                    Text(tokenSaveMessage)
                        .font(.caption2)
                        .foregroundStyle(SpaceGuardTheme.healthyGreen)
                }

                if !prefs.configuredTokenHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(prefs.configuredTokenHosts, id: \.self) { host in
                            HStack {
                                Image(systemName: "key.fill")
                                    .font(.caption2)
                                    .foregroundStyle(SpaceGuardTheme.brandTeal)
                                Text(verbatim: host)
                                    .font(.caption.monospaced())
                                Spacer()
                                Button(role: .destructive) {
                                    prefs.deleteHostToken(host: host)
                                } label: {
                                    Text(localization.text("settings.worktree.token_remove"))
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(SpaceGuardTheme.alertCoral)
                            }
                        }
                    }
                }
            }
        }
    }
}
