import Foundation
import SpaceGuardCore

/// 残留排序不是删除授权；L1 也必须经过预览，L2–L4 不计入推荐量。
package enum LeftoverConfidence: String, Sendable, CaseIterable, Hashable {
    case l1, l2, l3, l4
}

package enum LeftoverReason: Sendable, Equatable, Hashable {
    case verifiedHistoricalOwner
    case nameOrPathOnly
    case insufficientEvidence
    case ambiguousOwnership
    case incompleteCoverage
    case outsideAppDataScope
    case cliToolchain
    case protectedTarget
    case installedApp
    case activeReference
    case sharingConflict
}

package struct LeftoverDecision: Sendable, Equatable {
    package let confidence: LeftoverConfidence
    package let reason: LeftoverReason

    package init(confidence: LeftoverConfidence, reason: LeftoverReason) {
        self.confidence = confidence
        self.reason = reason
    }

    package var suggestsPreview: Bool { confidence == .l1 }
    package var defaultSelected: Bool { false }
}

/// 仅代表已注入的对象证据。调用方必须事先验证卷世代和真实对象，不能拿同名路径补认。
package struct LeftoverObjectSnapshot: Sendable, Equatable {
    package let identity: FileIdentity
    package let volumeGeneration: UUID
    package let createdAt: Date
    package let entryType: FileEntryType
    package let isDataless: Bool

    package init(
        identity: FileIdentity,
        volumeGeneration: UUID,
        createdAt: Date,
        entryType: FileEntryType,
        isDataless: Bool
    ) {
        self.identity = identity
        self.volumeGeneration = volumeGeneration
        self.createdAt = createdAt
        self.entryType = entryType
        self.isDataless = isDataless
    }

    package var isSupported: Bool {
        identity.volumeID != 0 && identity.fileID != 0
            && createdAt.timeIntervalSinceReferenceDate.isFinite
            && !isDataless && (entryType == .directory || entryType == .regularFile)
    }
}

/// 来自经验证的历史归属，引用精确捕获事件和目标原始路径，不承认单独的路径线索。
package struct LeftoverHistoricalBinding: Sendable {
    package let trashEventID: LeftoverTrashEvent.ID
    package let owner: AppInstallationKey
    package let exactPath: String
    package let object: LeftoverObjectSnapshot

    package init(
        trashEventID: LeftoverTrashEvent.ID,
        owner: AppInstallationKey,
        exactPath: String,
        object: LeftoverObjectSnapshot
    ) {
        self.trashEventID = trashEventID
        self.owner = owner
        self.exactPath = exactPath
        self.object = object
    }
}

package enum LeftoverOwnershipClue: Sendable {
    case none
    case nameOrPath
    case verified(LeftoverHistoricalBinding)
}

/// “已排除”必须来自同轮有覆盖证明的观察；缺失不能从空列表推断。
package enum LeftoverReferenceState: Sendable {
    case absent, present, unknown
}

package struct LeftoverNegativeEvidence: Sendable {
    package var runningProcess: LeftoverReferenceState = .unknown
    package var startupItem: LeftoverReferenceState = .unknown
    package var otherProductReference: LeftoverReferenceState = .unknown

    package init(
        runningProcess: LeftoverReferenceState = .unknown,
        startupItem: LeftoverReferenceState = .unknown,
        otherProductReference: LeftoverReferenceState = .unknown
    ) {
        self.runningProcess = runningProcess
        self.startupItem = startupItem
        self.otherProductReference = otherProductReference
    }

    package var hasKnownReference: Bool {
        runningProcess == .present || startupItem == .present || otherProductReference == .present
    }

    package var isComplete: Bool {
        runningProcess == .absent && startupItem == .absent && otherProductReference == .absent
    }
}

package struct LeftoverCandidate: Sendable {
    package let target: CandidateTargetInput
    package var current: LeftoverObjectSnapshot?
    /// 当前对象和反证来自同一轮已验证观测。调用方仍须辨别目录、挂载和路径组件，禁止以词法路径代替真实验证。
    package var observedAt: Date?
    package var ownership: LeftoverOwnershipClue = .none
    package var executableName: String?
    package var references = LeftoverNegativeEvidence()

    package init(
        target: CandidateTargetInput,
        current: LeftoverObjectSnapshot? = nil,
        observedAt: Date? = nil,
        ownership: LeftoverOwnershipClue = .none,
        executableName: String? = nil,
        references: LeftoverNegativeEvidence = LeftoverNegativeEvidence()
    ) {
        self.target = target
        self.current = current
        self.observedAt = observedAt
        self.ownership = ownership
        self.executableName = executableName
        self.references = references
    }
}

/// 注入源明确观察到 App 被移入废纸篓；不从路径或名称推断、也不访问系统废纸篓。
package struct LeftoverTrashEvent: Sendable, Equatable {
    package struct ID: Sendable, Hashable {
        package let sourceGeneration: UUID
        package let sequence: UInt64

        package init(sourceGeneration: UUID, sequence: UInt64) {
            self.sourceGeneration = sourceGeneration
            self.sequence = sequence
        }
    }

    package let id: ID
    package let installation: InstalledAppRecord
    package let observedAt: Date

    package init(id: ID, installation: InstalledAppRecord, observedAt: Date) {
        self.id = id
        self.installation = installation
        self.observedAt = observedAt
    }
}

/// 同一输入批次内的有限去重账本。不同流世代的序号不互相覆盖。
package struct LeftoverTrashHistory: Sendable {
    package enum IngestResult: Sendable, Equatable {
        case recorded, duplicate, conflict, invalid, capacityExceeded
    }

    package enum SourceCoverage: Sendable, Equatable {
        case unknown, verified, interrupted
    }

    private enum Admission: Sendable {
        case event(LeftoverTrashEvent)
        case conflict
    }

    private let limit: Int
    private var admissions: [LeftoverTrashEvent.ID: Admission] = [:]
    private var sourceCoverage: [UUID: SourceCoverage] = [:]
    package private(set) var hasOverflow = false

    package init(limit: Int = 1_024) {
        self.limit = max(0, limit)
    }

    /// 只接收注入来源的覆盖结论；事件自身或重复上报不能使已失效的同世代恢复可信。
    package mutating func reportCoverage(_ report: SourceCoverage, for generation: UUID) {
        switch sourceCoverage[generation] {
        case .interrupted:
            return
        case .unknown:
            if report == .interrupted { sourceCoverage[generation] = .interrupted }
        case .verified:
            sourceCoverage[generation] = report
        case nil:
            guard sourceCoverage.count < min(limit, 1_024) else {
                hasOverflow = true
                return
            }
            sourceCoverage[generation] = report
        }
    }

    package func hasVerifiedCoverage(for id: LeftoverTrashEvent.ID) -> Bool {
        !hasOverflow && sourceCoverage[id.sourceGeneration] == .verified
    }

    package mutating func ingest(_ event: LeftoverTrashEvent) -> IngestResult {
        if let existing = admissions[event.id] {
            if case let .event(original) = existing, original == event {
                return .duplicate
            }
            // 两份事实争用一个身份时，撤回先到证据，且不允许以后重放恢复这份证据。
            admissions[event.id] = .conflict
            return .conflict
        }

        guard event.id.sequence > 0,
              event.observedAt.timeIntervalSinceReferenceDate.isFinite,
              event.installation.observedAt.timeIntervalSinceReferenceDate.isFinite,
              event.observedAt >= event.installation.observedAt,
              event.installation.bundlePath.lowercased().hasSuffix(".app"),
              (event.installation.bundlePath.split(separator: "/").last?.count ?? 0) > 4 else {
            return .invalid
        }
        guard admissions.count < limit else {
            hasOverflow = true
            return .capacityExceeded
        }
        admissions[event.id] = .event(event)
        return .recorded
    }

    package func event(for id: LeftoverTrashEvent.ID) -> LeftoverTrashEvent? {
        guard case let .event(event) = admissions[id] else { return nil }
        return event
    }
}

/// 注入态判定是只读函数，不扫描、访问文件、询问进程或执行清理。
package struct LeftoverClassifier: Sendable {
    package let graph: OwnershipGraph

    package init(graph: OwnershipGraph) {
        self.graph = graph
    }

    package func classify(_ candidate: LeftoverCandidate, against history: LeftoverTrashHistory) -> LeftoverDecision {
        let target = candidate.target
        let assessment = graph.assess(target: target)
        let path = assessment.targetPath
        let historical = historicalBinding(for: candidate.ownership)
        let historicalEvent = historical.flatMap { history.event(for: $0.trashEventID) }

        // 明确反证优先于未知覆盖、历史强证据与路径名字。
        let couldBeDirectory = target.isDirectory || candidate.current?.entryType != .regularFile
        if assessment.conflictState == .denylistProtected || target.baseRisk == .r4
            || graph.denylist.isBlocked(path: target.path, isDirectory: couldBeDirectory) {
            return .init(confidence: .l4, reason: .protectedTarget)
        }
        let executableNames = [
            candidate.executableName,
            historicalEvent?.installation.bundleInfo.executableName,
            couldBeDirectory ? nil : path.split(separator: "/").last.map(String.init)
        ].compactMap { $0 }
        if LeftoverPathPolicy.isProtectedToolchain(
            path: path, directory: couldBeDirectory, home: graph.denylist.homeDirectory,
            names: executableNames
        ) {
            return .init(confidence: .l4, reason: .cliToolchain)
        }
        if assessment.conflictState == .sharedAppGroup || assessment.conflictState == .sharedComponent
            || target.associatedAppGroupID != nil {
            return .init(confidence: .l4, reason: .sharingConflict)
        }
        if assessment.conflictState == .duplicateBundleCopy
            || hasInstalledCopy(of: target.associatedBundleID)
            || hasInstalledCopy(of: historicalEvent?.installation.identity.bundleID) {
            return .init(confidence: .l4, reason: .installedApp)
        }
        let graphReference = knownGraphReference(to: assessment, couldBeDirectory: couldBeDirectory)
        if candidate.references.hasKnownReference || graphReference == .strong {
            return .init(confidence: .l4, reason: .activeReference)
        }
        if target.kind == .groupContainer || target.kind == .launchAgent || target.kind == .privilegedHelper {
            return .init(confidence: .l4, reason: .protectedTarget)
        }
        guard !assessment.hasEvidenceGap, candidate.references.isComplete, !history.hasOverflow else {
            return .init(confidence: .l3, reason: .incompleteCoverage)
        }
        guard LeftoverPathPolicy.isScopedAppData(path: path, home: graph.denylist.homeDirectory),
              target.baseRisk == .r1 || target.baseRisk == .r2 else {
            return .init(confidence: .l3, reason: .outsideAppDataScope)
        }
        guard assessment.edges.isEmpty, assessment.referencingApps.isEmpty,
              graphReference == nil else {
            return .init(confidence: .l3, reason: .ambiguousOwnership)
        }
        if let current = candidate.current,
           !current.isSupported || current.entryType != (target.isDirectory ? .directory : .regularFile) {
            return .init(confidence: .l3, reason: .insufficientEvidence)
        }
        switch candidate.ownership {
        case .none:
            return .init(confidence: .l3, reason: .insufficientEvidence)
        case .nameOrPath:
            return .init(confidence: .l2, reason: .nameOrPathOnly)
        case let .verified(binding):
            guard history.hasVerifiedCoverage(for: binding.trashEventID) else {
                return .init(confidence: .l3, reason: .incompleteCoverage)
            }
            guard let current = candidate.current,
                  let observedAt = candidate.observedAt,
                  observedAt.timeIntervalSinceReferenceDate.isFinite,
                  let event = historicalEvent,
                  event.observedAt <= observedAt,
                  current.createdAt <= event.observedAt,
                  current == binding.object,
                  current.entryType == (target.isDirectory ? .directory : .regularFile),
                  event.installation.installationKey == binding.owner,
                  event.installation.codeSignature.trustedTeamID != nil,
                  target.associatedBundleID.map({ $0 == binding.owner.bundleID }) ?? true,
                  target.associatedTeamID.map({ $0 == event.installation.codeSignature.trustedTeamID }) ?? true,
                  LeftoverPathPolicy.isLiteralAbsolute(target.path),
                  binding.exactPath.utf8.elementsEqual(target.path.utf8) else {
                return .init(confidence: .l3, reason: .ambiguousOwnership)
            }
            return .init(confidence: .l1, reason: .verifiedHistoricalOwner)
        }
    }

    private func historicalBinding(for evidence: LeftoverOwnershipClue) -> LeftoverHistoricalBinding? {
        guard case let .verified(binding) = evidence else { return nil }
        return binding
    }

    private func hasInstalledCopy(of bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        let folded = bundleID.lowercased()
        return graph.bundleIndex.keys.contains { $0.lowercased() == folded }
    }

    private func knownGraphReference(
        to assessment: TargetOwnershipAssessment,
        couldBeDirectory: Bool
    ) -> OwnershipEvidenceStrength? {
        // 仅负向证据保守比较大小写；路径相似从来不能证明历史对象的身份。
        let path = assessment.targetPath.lowercased()
        let prefix = path + "/"
        var foundWeak = false
        for edge in graph.edges where graph.appsByKey[edge.appInstallationKey] != nil {
            let currentPath = edge.targetPath.lowercased()
            guard currentPath == path || path.hasPrefix(currentPath + "/")
                || (couldBeDirectory && currentPath.hasPrefix(prefix)) else { continue }
            if edge.strength == .strong { return .strong }
            foundWeak = true
        }
        if assessment.edges.contains(where: {
            $0.strength == .strong && graph.appsByKey[$0.appInstallationKey] != nil
        }) { return .strong }
        return foundWeak ? .weak : nil
    }
}

private enum LeftoverPathPolicy {
    // 英文工具名仅匹配注入的可执行名，不对任意数据目录做名字模糊搜索。
    private static let executableNames: Set<String> = [
        "git", "brew", "xcode-select", "xcodebuild", "swift", "clang",
        "python", "python2", "python3", "pip", "pip2", "pip3", "pyenv",
        "node", "npm", "npx", "pnpm", "yarn", "corepack", "deno", "bun",
        "cargo", "rustc", "rustup", "mise", "volta", "uv"
    ]
    private static let systemToolRoots = [
        "/opt/homebrew", "/usr/local/homebrew", "/usr/local/cellar", "/usr/local/caskroom",
        "/library/developer/commandlinetools", "/library/frameworks/python.framework"
    ]
    private static let userToolRoots = [
        ".cargo", ".rustup", ".pyenv", ".nvm", ".npm", ".node-gyp", ".volta", ".asdf", ".deno", ".bun",
        ".local/share/mise", ".local/share/pipx", ".local/pipx", ".config/git", ".gitconfig",
        "library/caches/homebrew", "library/caches/pip",
        "library/application support/volta", "library/python"
    ]
    private static let appDataRoots = [
        "/library/application support/", "/library/caches/", "/library/preferences/", "/library/containers/",
        "/library/logs/", "/library/saved application state/"
    ]

    static func isProtectedToolchain(path: String, directory: Bool, home: String?, names: [String]) -> Bool {
        if names.contains(where: { name in
            let lower = name.lowercased()
            return executableNames.contains(lower) || isVersionedPython(lower)
        }) { return true }
        let path = path.lowercased()
        if systemToolRoots.contains(where: { overlaps(path, $0, directory: directory) }) { return true }
        guard let home else { return false }
        let prefix = home.lowercased() + "/"
        return userToolRoots.contains { overlaps(path, prefix + $0, directory: directory) }
    }

    static func isScopedAppData(path: String, home: String?) -> Bool {
        let lower = path.lowercased()
        return appDataRoots.contains { root in
            lower.hasPrefix(root) || home.map { lower.hasPrefix($0.lowercased() + root) } == true
        }
    }

    static func isLiteralAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0")
            && path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private static func overlaps(_ path: String, _ root: String, directory: Bool) -> Bool {
        path == root || path.hasPrefix(root + "/") || (directory && root.hasPrefix(path + "/"))
    }

    private static func isVersionedPython(_ name: String) -> Bool {
        let components = name.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2,
              let major = components.first, ["python2", "python3", "pip2", "pip3"].contains(major),
              let minor = components.last, !minor.isEmpty else { return false }
        return minor.utf8.allSatisfy { (48...57).contains($0) }
    }
}
