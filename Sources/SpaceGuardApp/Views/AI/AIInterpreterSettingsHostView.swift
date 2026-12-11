import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 设置页端内 AI 离线模拟的确定性合成目标上下文（严禁读取真实宿主家目录或扫描磁盘）。
package enum AISyntheticPreviewTarget: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// 合成应用缓存目录（基准风险 R1）
    case appCache
    /// 合成脏 Git Worktree（客户端风险只升不降将强升至 R3）
    case dirtyGitWorktree
    /// 合成受保护 SSH 私钥（硬编码 Denylist 将强升至 R4）
    case protectedSSHKey

    package var id: String { rawValue }

    /// 固定合成家目录，绝不访问真实 `FileManager.default.homeDirectoryForCurrentUser`。
    package static let syntheticHomeDirectory = "/Synthetic/Users/preview"

    /// 用于标签展示的中英双语标题。
    package func title(isEnglish: Bool) -> String {
        switch self {
        case .appCache:
            return isEnglish ? "Synthetic App Cache (R1)" : "合成应用缓存 (R1)"
        case .dirtyGitWorktree:
            return isEnglish ? "Dirty Git Worktree (Elevates to R3)" : "脏 Git Worktree（强升 R3）"
        case .protectedSSHKey:
            return isEnglish ? "Protected SSH Key (Elevates to R4)" : "受保护 SSH 密钥（强升 R4）"
        }
    }

    /// 中英双语合成示例场景说明。
    package func summary(isEnglish: Bool) -> String {
        switch self {
        case .appCache:
            return isEnglish
                ? "Synthetic cache directory with verified binding; demonstrates baseline Protocol v1 redaction."
                : "带已核验绑定的合成缓存目录；用于演示基础 Protocol v1 路径脱敏与离线解释。"
        case .dirtyGitWorktree:
            return isEnglish
                ? "Synthetic Git worktree with dirty/unpushed status; client gate elevates suggested risk to at least R3."
                : "含未提交与未推送状态的合成 Git Worktree；客户端风险门禁将只升不降强升至 R3。"
        case .protectedSSHKey:
            return isEnglish
                ? "Synthetic ~/.ssh private key target; HardcodedDenylist forces risk elevation to R4."
                : "合成 ~/.ssh 私钥路径；硬编码 Denylist 护栏将强制把风险锁定为 R4。"
        }
    }

    /// 生成对应的确定性安全上下文快照。
    package var safetyContext: AITargetSafetyContext {
        let fixedObserved = Date(timeIntervalSince1970: 1_765_000_000)
        switch self {
        case .appCache:
            return AITargetSafetyContext(
                rawPath: "\(Self.syntheticHomeDirectory)/Library/Caches/com.example.preview",
                isDirectory: true,
                nodeType: .directory,
                allocatedBytes: 12_582_912,
                logicalBytes: 12_500_000,
                fileCount: 42,
                extensionHistogram: ["cache": 30, "db": 12],
                sampleEntries: ["data.cache", "index.db"],
                timestamps: TimestampSet(modifiedAt: fixedObserved, firstSeenAt: fixedObserved),
                gitStatusSummary: nil,
                baselineClientRisk: .r1,
                hasVerifiedTargetBinding: true,
                hasTrustedEvidence: true
            )
        case .dirtyGitWorktree:
            return AITargetSafetyContext(
                rawPath: "\(Self.syntheticHomeDirectory)/Projects/demo-app/.build",
                isDirectory: true,
                nodeType: .directory,
                allocatedBytes: 67_108_864,
                logicalBytes: 64_000_000,
                fileCount: 128,
                extensionHistogram: ["o": 96, "swiftmodule": 32],
                sampleEntries: ["debug.o", "App.swiftmodule"],
                timestamps: TimestampSet(modifiedAt: fixedObserved, firstSeenAt: fixedObserved),
                gitStatusSummary: AIGitStatusSummary(
                    isGitRepository: true,
                    isDirty: true,
                    hasUnpushedCommits: true
                ),
                baselineClientRisk: .r1,
                hasVerifiedTargetBinding: true,
                hasTrustedEvidence: true
            )
        case .protectedSSHKey:
            return AITargetSafetyContext(
                rawPath: "\(Self.syntheticHomeDirectory)/.ssh/id_ed25519",
                isDirectory: false,
                nodeType: .regularFile,
                allocatedBytes: 4096,
                logicalBytes: 2048,
                fileCount: 1,
                extensionHistogram: ["key": 1],
                sampleEntries: ["id_ed25519"],
                timestamps: TimestampSet(modifiedAt: fixedObserved, firstSeenAt: fixedObserved),
                gitStatusSummary: nil,
                baselineClientRisk: .r1,
                hasVerifiedTargetBinding: true,
                hasTrustedEvidence: true
            )
        }
    }
}

/// 设置页端内 AI 解释器纯离线模拟宿主页（默认 `.off`、无受控传输、无删除能力）。
struct AIInterpreterSettingsHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: AIInterpreterViewModel
    @State private var selectedTarget: AISyntheticPreviewTarget = .appCache

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    private var resolvedAILocale: AILocale {
        Self.resolvedAILocale(for: localization)
    }

    init(
        localization: LocalizationController,
        viewModel: AIInterpreterViewModel
    ) {
        self.localization = localization
        self.viewModel = viewModel
    }

    /// 将应用语言控制器解析为 Protocol v1 语言标识。
    static func resolvedAILocale(for localization: LocalizationController) -> AILocale {
        localization.effectiveLocaleIdentifier.hasPrefix("en") ? .en : .zhHans
    }

    /// 构造默认关闭、绑定合成家目录且不启用网络传输的纯离线 `AIInterpreterViewModel`。
    @MainActor
    static func makeOfflineViewModel(
        locale: AILocale = .zhHans,
        simulator: any AIOfflineSimulationProviding = DisabledAIOfflineSimulator()
    ) -> AIInterpreterViewModel {
        let syntheticDenylist = HardcodedDenylist(homeDirectory: AISyntheticPreviewTarget.syntheticHomeDirectory)
        let vm = AIInterpreterViewModel(
            interpreter: AIInterpreterActor(
                offlineSimulator: simulator,
                denylist: syntheticDenylist
            ),
            denylist: syntheticDenylist,
            homeDirectory: AISyntheticPreviewTarget.syntheticHomeDirectory
        )
        vm.locale = locale
        return vm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            offlineBoundaryBanner
            syntheticTargetSelector
            AIInterpreterView(
                viewModel: viewModel,
                targetContext: selectedTarget.safetyContext
            )
        }
        .onAppear {
            if viewModel.locale != resolvedAILocale {
                viewModel.locale = resolvedAILocale
            }
        }
        .onChange(of: resolvedAILocale) { _, newLocale in
            viewModel.locale = newLocale
            let currentContext = selectedTarget.safetyContext
            Task {
                await viewModel.prepareEnvelopePreview(for: currentContext)
            }
        }
    }

    private var offlineBoundaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "cpu.fill")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Default Off · Pure Local Offline Simulation & Synthetic Targets: never sends network requests, never reads Keychain, never reads real files, and holds zero delete capability."
                    : "默认关闭 · 纯本地离线模拟与合成示例目标：绝不发起网络请求、绝不访问系统 Keychain、绝不读取真实文件内容、绝无任何删除权限。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var syntheticTargetSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(
                isEnglish ? "Synthetic Preview Target" : "合成示例目标上下文",
                selection: $selectedTarget
            ) {
                ForEach(AISyntheticPreviewTarget.allCases) { target in
                    Text(target.title(isEnglish: isEnglish)).tag(target)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 6) {
                Text(selectedTarget.summary(isEnglish: isEnglish))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(selectedTarget.safetyContext.rawPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
    }
}
