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

/// 确定性内存离线样例模拟器：供设置页默认构造路径在用户显式启用后运行离线样例解释（零网络、零 Keychain、零磁盘）。
struct SyntheticOfflineExampleSimulator: AIOfflineSimulationProviding {
    private static let samplePrefix = "[离线样例·非真实模型] "

    func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        let maskedCategory = Self.extractMaskedPath(from: requestData)
        let purpose: String
        let consequence: String
        switch maskedCategory {
        case AIPathCategory.userDevBuildArtifact.rawValue:
            purpose = "\(Self.samplePrefix)合成开发构建产物目录（示例响应刻意返回 R0，以验证客户端只升不降门禁）"
            consequence = "\(Self.samplePrefix)若工作区存在未提交更改，清理可能丢失构建上下文"
        case AIPathCategory.systemOrRootLocation.rawValue, AIPathCategory.userSubdirectory.rawValue:
            purpose = "\(Self.samplePrefix)合成敏感用户目录/密钥样例（示例响应刻意返回 R0，以验证 Denylist 强制升 R4）"
            consequence = "\(Self.samplePrefix)受保护密钥或用户核心配置不可被 AI 放行清理"
        default:
            purpose = "\(Self.samplePrefix)合成应用缓存目录样例说明（仅用于演示 Protocol v1 与只读草稿预览）"
            consequence = "\(Self.samplePrefix)无真实文件被访问或选中，仅展示脱敏后的数据流结构"
        }

        let payload: [String: Any] = [
            "schemaVersion": "1.0",
            "ownerApp": "SyntheticPreviewApp (\(configuration.modelName))",
            "category": "cache",
            "purpose": purpose,
            "deleteConsequence": consequence,
            "suggestedRisk": "R0",
            "confidence": 0.9,
            "recommendedAction": "inspect_manually",
            "evidenceBasis": ["synthetic_offline_sample"]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
        // `AIInterpreterActor` 已完成 mode != .off、端点 URL、模型名与 Keychain 账户引用校验，此处仅作离线样例确认。
        _ = configuration
    }

    private static func extractMaskedPath(from requestData: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any],
              let masked = json["maskedPath"] as? String else {
            return ""
        }
        return masked
    }
}

/// AI 设置宿主页子页签：Protocol v1 离线解释器与自然语言只读筛选演练。
enum AISettingsSubSection: String, CaseIterable, Identifiable, Sendable {
    case protocolV1Interpreter
    case nlQueryReadOnlyFilter

    var id: String { rawValue }
}

/// 设置页端内 AI 解释器纯离线模拟宿主页（默认 `.off`、无受控传输、无删除能力）。
struct AIInterpreterSettingsHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: AIInterpreterViewModel
    @State private var selectedSubSection: AISettingsSubSection
    @State private var nlQueryViewModel: NLQueryReadOnlyHostViewModel
    @State private var selectedTarget: AISyntheticPreviewTarget = .appCache

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    private var resolvedAILocale: AILocale {
        Self.resolvedAILocale(for: localization)
    }

    init(
        localization: LocalizationController,
        viewModel: AIInterpreterViewModel,
        initialSubSection: AISettingsSubSection = .protocolV1Interpreter,
        nlQueryViewModel: NLQueryReadOnlyHostViewModel = NLQueryReadOnlyHostViewModel()
    ) {
        self.localization = localization
        self.viewModel = viewModel
        self._selectedSubSection = State(initialValue: initialSubSection)
        self._nlQueryViewModel = State(initialValue: nlQueryViewModel)
    }

    /// 将应用语言控制器解析为 Protocol v1 语言标识。
    static func resolvedAILocale(for localization: LocalizationController) -> AILocale {
        localization.effectiveLocaleIdentifier.hasPrefix("en") ? .en : .zhHans
    }

    /// 构造默认关闭、绑定合成家目录且不启用网络传输的纯离线 `AIInterpreterViewModel`。
    /// 用户显式启用后仅运行已标注的确定性内存离线样例（`SyntheticOfflineExampleSimulator`），绝不触发真实网络或 Keychain。
    @MainActor
    static func makeOfflineViewModel(
        locale: AILocale = .zhHans,
        simulator: any AIOfflineSimulationProviding = SyntheticOfflineExampleSimulator()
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
            Picker(isEnglish ? "AI Feature" : "AI 子能力", selection: $selectedSubSection) {
                Text(isEnglish ? "Protocol v1 Explainer" : "Protocol v1 解释器")
                    .tag(AISettingsSubSection.protocolV1Interpreter)
                Text(isEnglish ? "NLQuery Read-Only Filter" : "自然语言只读筛选")
                    .tag(AISettingsSubSection.nlQueryReadOnlyFilter)
            }
            .pickerStyle(.segmented)

            switch selectedSubSection {
            case .protocolV1Interpreter:
                offlineBoundaryBanner
                syntheticTargetSelector
                AIInterpreterView(
                    viewModel: viewModel,
                    targetContext: selectedTarget.safetyContext
                )

            case .nlQueryReadOnlyFilter:
                NLQueryReadOnlyHostView(
                    localization: localization,
                    viewModel: nlQueryViewModel
                )
            }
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
                    ? "Default Off · Enabling runs deterministic in-memory synthetic samples only (not real inference): zero network, zero Keychain, zero real file reads, zero delete capability."
                    : "默认关闭 · 显式启用后仅运行已标注的确定性内存离线样例（非真实模型推理）：绝不发起网络请求、绝不访问 Keychain、绝不读取真实文件、绝无删除权限。"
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
                if viewModel.mode != .off {
                    Button(isEnglish ? "Fill Sample Endpoint" : "填入离线样例参数") {
                        viewModel.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
                        viewModel.modelName = "offline-sample-v1"
                        if viewModel.mode == .remote && viewModel.keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            viewModel.keychainAccount = "synthetic.keychain.ref"
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(selectedTarget.safetyContext.rawPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
    }
}
