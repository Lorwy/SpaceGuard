import AppKit
import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 从用户显式选择的本机真实文件或目录读取只读元数据，构造 `AITargetSafetyContext`（绝不读取文件内容）。
enum LocalAITargetInspector {
    /// 只读采集指定本地路径的元数据与浅层结构统计；路径不可读或不存在时返回 `nil`。
    static func inspect(url: URL) -> AITargetSafetyContext? {
        guard url.isFileURL else { return nil }
        let path = url.path
        var isDirectoryObjC: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectoryObjC) else {
            return nil
        }

        let isDirectory = isDirectoryObjC.boolValue
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileAllocatedSizeKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ]
        let values = try? url.resourceValues(forKeys: resourceKeys)

        let nodeType: FileEntryType
        if values?.isSymbolicLink == true {
            nodeType = .symbolicLink
        } else if isDirectory {
            nodeType = .directory
        } else {
            nodeType = .regularFile
        }

        let logicalBytes = UInt64(max(0, values?.fileSize ?? 0))
        let allocatedBytes = UInt64(max(0, Int64(values?.fileAllocatedSize ?? Int(logicalBytes))))

        var fileCount = isDirectory ? 0 : 1
        var extensionHistogram: [String: Int] = [:]
        var sampleEntries: [String] = []
        var directoryReadable = true

        if isDirectory {
            if let children = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) {
                fileCount = children.count
                for child in children.prefix(20) {
                    sampleEntries.append(child.lastPathComponent)
                    let ext = child.pathExtension.lowercased()
                    let key = ext.isEmpty ? "none" : ext
                    extensionHistogram[key, default: 0] += 1
                }
            } else {
                directoryReadable = false
            }
        } else {
            sampleEntries = [url.lastPathComponent]
            let ext = url.pathExtension.lowercased()
            extensionHistogram[ext.isEmpty ? "none" : ext] = 1
        }

        let timestamps = TimestampSet(
            createdAt: values?.creationDate,
            modifiedAt: values?.contentModificationDate,
            firstSeenAt: Date()
        )
        let metadataReadable = (values != nil) && directoryReadable

        // 普通路径与浅层元数据采集不代表已完成 lstat/FileIdentity 目标绑定校验或可信扫描证据；
        // 未验证状态必须保守保持 false/未知，交由 AIRiskPolicyGate 与 LocalRuleDistiller 执行风控。
        return AITargetSafetyContext(
            rawPath: path,
            isDirectory: isDirectory,
            nodeType: nodeType,
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes,
            fileCount: fileCount,
            extensionHistogram: extensionHistogram,
            sampleEntries: sampleEntries,
            timestamps: timestamps,
            gitStatusSummary: nil,
            baselineClientRisk: .r2,
            hasVerifiedTargetBinding: false,
            hasTrustedEvidence: false,
            hasUnknownPermission: !metadataReadable,
            hasUnknownOwnershipOrResidency: true,
            hasUntrustedEvidence: !metadataReadable
        )
    }
}

/// AI 设置宿主页子页签：Protocol v1 解释器与自然语言只读筛选。
enum AISettingsSubSection: String, CaseIterable, Identifiable, Sendable {
    case protocolV1Interpreter
    case nlQueryReadOnlyFilter

    var id: String { rawValue }
}

/// 设置页端内 AI 解释器宿主页（默认 `.off`、逐次一次性授权受控传输、无删除能力）。
struct AIInterpreterSettingsHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: AIInterpreterViewModel
    @State private var selectedSubSection: AISettingsSubSection
    @State private var nlQueryViewModel: NLQueryReadOnlyHostViewModel
    @State private var selectedTargetContext: AITargetSafetyContext?
    @State private var targetInspectionError: String?
    @State private var targetPicker: NSOpenPanel?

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
        nlQueryViewModel: NLQueryReadOnlyHostViewModel = NLQueryReadOnlyHostViewModel(),
        initialTargetContext: AITargetSafetyContext? = nil
    ) {
        self.localization = localization
        self.viewModel = viewModel
        self._selectedSubSection = State(initialValue: initialSubSection)
        self._nlQueryViewModel = State(initialValue: nlQueryViewModel)
        self._selectedTargetContext = State(initialValue: initialTargetContext)
    }

    /// 将应用语言控制器解析为 Protocol v1 语言标识。
    static func resolvedAILocale(for localization: LocalizationController) -> AILocale {
        localization.effectiveLocaleIdentifier.hasPrefix("en") ? .en : .zhHans
    }

    /// 构造默认关闭、绑定真实用户家目录与受控传输客户端的 `AIInterpreterViewModel`。
    @MainActor
    static func makeAuthorizedViewModel(
        locale: AILocale = .zhHans,
        transport: any AIHTTPTransporting = URLSessionAIHTTPTransport(),
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> AIInterpreterViewModel {
        let denylist = HardcodedDenylist(homeDirectory: homeDirectory)
        let authority = AIConsentAndConfigurationAuthority(configuration: .disabled)
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: keychain,
            transport: transport,
            denylist: denylist,
            homeDirectory: homeDirectory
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
                safetyBoundaryBanner
                localTargetPickerSection
                if let targetContext = selectedTargetContext {
                    AIInterpreterView(
                        viewModel: viewModel,
                        targetContext: targetContext
                    )
                } else {
                    Text(
                        isEnglish
                            ? "Choose a local file or folder above to build a redacted Protocol v1 envelope and explain it with one-shot consent."
                            : "请在上方选择一个本机文件或目录，系统将仅读取其元数据并生成脱敏 Protocol v1 信封。"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
                }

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
            if let currentContext = selectedTargetContext {
                Task {
                    await viewModel.prepareEnvelopePreview(for: currentContext)
                }
            }
        }
        .onDisappear {
            let panel = targetPicker
            targetPicker = nil
            panel?.cancel(nil)
        }
    }

    private var safetyBoundaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "cpu.fill")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Default Off · Every request requires inspecting the redacted envelope and granting one-shot consent. Never reads file contents or deletes files."
                    : "默认关闭 · 每次请求前必须核对脱敏信封并授予单次发送许可；绝不读取文件内容，绝无删除权限。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var localTargetPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(isEnglish ? "Choose Local File or Folder" : "选择本机文件或目录") {
                    chooseTarget()
                }
                .buttonStyle(.borderedProminent)
                .disabled(targetPicker != nil)

                if selectedTargetContext != nil {
                    Button(isEnglish ? "Clear Target" : "清除目标") {
                        selectedTargetContext = nil
                        targetInspectionError = nil
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()
            }

            if let targetContext = selectedTargetContext {
                Text(targetContext.rawPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if let targetInspectionError {
                Text(targetInspectionError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
    }

    private func chooseTarget() {
        guard targetPicker == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = isEnglish ? "Select Target" : "选择目标"
        targetPicker = panel
        panel.begin { response in
            guard targetPicker === panel else { return }
            targetPicker = nil
            guard response == .OK, let url = panel.url else { return }
            if let context = LocalAITargetInspector.inspect(url: url) {
                selectedTargetContext = context
                targetInspectionError = nil
            } else {
                targetInspectionError = isEnglish
                    ? "Could not inspect the selected local path."
                    : "无法读取所选本机路径的元数据。"
            }
        }
    }
}
