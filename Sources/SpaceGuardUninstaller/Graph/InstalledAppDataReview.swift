import Foundation
import SpaceGuardCore

/// 当前安装副本的只读数据清单。仅描述本次观察，不产生选择、授权、清理计划或可释放空间。
package struct InstalledAppDataReview: Sendable {
    package enum Ownership: Equatable, Sendable {
        case exclusive, shared, protected, unverified
    }

    /// 用途与归属分开；不能从目录名推断数据可以重建。
    package enum Purpose: Equatable, Sendable {
        case rebuildableCache, settingsAndHistory, otherOrUnknown
    }

    /// 由调用方传入本次选择和归属图快照共同的观察上下文，不从旧账本推断。
    package struct Selection: Equatable, Sendable {
        package let installation: AppInstallationKey
        package let generation: UUID
        package let observedAt: Date

        package init(installation: AppInstallationKey, generation: UUID, observedAt: Date) {
            self.installation = installation
            self.generation = generation
            self.observedAt = observedAt
        }
    }

    /// 原始路径不经 Unicode 等价折叠；即使设备号与节点号复用也不能跨卷实例关联。
    package struct Object: Equatable, Sendable {
        package let path: String
        package let identity: FileIdentity
        package let volumeUUID: UUID
        package let isDirectory: Bool

        package init(path: String, identity: FileIdentity, volumeUUID: UUID, isDirectory: Bool) {
            self.path = path
            self.identity = identity
            self.volumeUUID = volumeUUID
            self.isDirectory = isDirectory
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity == rhs.identity && lhs.volumeUUID == rhs.volumeUUID
                && lhs.isDirectory == rhs.isDirectory && lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }
    }

    /// 仅注入验证契约。独占证明必须来自同轮、完整且无冲突的对象关联核验；
    /// 现有同名观察、图上的路径边、历史归属均不具备此能力。
    package enum Association: Sendable {
        case nameOnly
        case unknown
        case historical
        case verifiedExclusive(selection: Selection, object: Object)
    }

    package struct Input: Sendable {
        package let target: CandidateTargetInput
        package let observation: Object?
        package let association: Association
        package let purpose: Purpose
        /// 本次目标观察的实际占用；空值或无效值不折算成零。
        package let allocatedBytes: Int64?

        package init(
            target: CandidateTargetInput, observation: Object?, association: Association,
            purpose: Purpose, allocatedBytes: Int64?
        ) {
            self.target = target
            self.observation = observation
            self.association = association
            self.purpose = purpose
            self.allocatedBytes = allocatedBytes
        }
    }

    package struct Row: Sendable, Equatable {
        package let path: String
        package let ownership: Ownership
        package let purpose: Purpose
        package let reason: String
        package let allocatedBytes: Int64?
    }

    package let selection: Selection
    package let rows: [Row]

    /// 按原顺序保留不确定项与保护原因。重复路径或同一对象的多个入口均不可提升为独占。
    package init(selection: Selection, graph: OwnershipGraph, inputs: [Input]) {
        self.selection = selection
        let paths = Dictionary(grouping: inputs, by: { $0.target.path })
        let identities = Dictionary(grouping: inputs.compactMap(\.observation), by: \.identity)
        let caseConflict = Self.hasCaseConflict(for: selection.installation.bundleID, in: graph)
        let initial = inputs.map { input in
            let object = input.observation
            let unique = paths[input.target.path]?.count == 1
                && object.map { identities[$0.identity]?.count == 1 } == true
            return Self.row(for: input, selection: selection, graph: graph,
                            unique: unique, caseConflict: caseConflict)
        }
        // 同批候选未必已写入图。先独立判定，再让每个否定证据一次覆盖所有祖先，不依赖输入顺序。
        let blocked = Self.conflictingDirectories(in: initial)
        self.rows = zip(inputs, initial).map { input, row in
            guard row.ownership == .exclusive, input.target.isDirectory,
                  blocked.contains(Data(row.path.utf8)) else { return row }
            return Row(path: row.path, ownership: .unverified, purpose: row.purpose,
                       reason: "同批目录范围内存在非独占或未核实的项目，无法确认整个目录的归属。",
                       allocatedBytes: row.allocatedBytes)
        }
    }

    /// 规范化只用于否决；按斜杠字节截取目录边界，不按字符串前缀匹配同级目录。
    private static func conflictingDirectories(in rows: [Row]) -> Set<Data> {
        let candidates = Set(rows.lazy.filter { $0.ownership == .exclusive }.map { Data($0.path.utf8) })
        var blocked: Set<Data> = []
        guard !candidates.isEmpty else { return blocked }
        for row in rows where row.ownership != .exclusive {
            guard let path = InstalledAppRecord.normalizeLexicalAbsolutePath(row.path) else { continue }
            let bytes = Data(path.utf8)
            // 只保留批次中实际出现的候选，不为深路径的每一级都保存前缀。
            for index in bytes.indices where bytes[index] == 47 && index != bytes.startIndex {
                let ancestor = bytes[..<index]
                if candidates.contains(ancestor) { blocked.insert(ancestor) }
            }
            // 另一种非规范拼写也可能指向同一目录，不能用它推导独占。
            if candidates.contains(bytes) { blocked.insert(bytes) }
        }
        return blocked
    }

    /// 仅标记当前图中的矛盾；相同物理对象也可能报告两个拼写，不改写安装键或共享索引。
    private static func hasCaseConflict(for bundleID: String, in graph: OwnershipGraph) -> Bool {
        guard let selected = foldedIdentifier(bundleID) else { return false }
        return graph.appsByKey.keys.contains { key in
            key.isValid && key.bundleID != bundleID && foldedIdentifier(key.bundleID) == selected
        }
    }

    /// 与手选比较页一致：只接受 1…255 字节、无空段的 ASCII 标识，不做 Unicode 折叠。
    private static func foldedIdentifier(_ identifier: String) -> [UInt8]? {
        let bytes = identifier.utf8
        guard (1...255).contains(bytes.count) else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case 65...90: result.append(byte + 32)
            case 97...122, 48...57, 45: result.append(byte)
            case 46 where !result.isEmpty && result.last != 46: result.append(byte)
            default: return nil
            }
        }
        return result.last == 46 ? nil : result
    }

    private static func row(
        for input: Input, selection: Selection, graph: OwnershipGraph, unique: Bool, caseConflict: Bool
    ) -> Row {
        let target = input.target
        let key = selection.installation
        let observed = input.observation.flatMap { object -> Object? in
            guard unique, object.path.utf8.elementsEqual(target.path.utf8),
                  object.isDirectory == target.isDirectory,
                  object.identity.volumeID != 0, object.identity.fileID != 0,
                  object.identity != FileIdentity(volumeID: key.volumeID, fileID: key.fileID),
                  let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(target.path),
                  normalized.utf8.elementsEqual(target.path.utf8) else { return nil }
            return object
        }
        let bytes = observed == nil ? nil : input.allocatedBytes.flatMap { $0 >= 0 ? $0 : nil }
        func result(_ ownership: Ownership, _ reason: String) -> Row {
            Row(path: target.path, ownership: ownership, purpose: input.purpose,
                reason: reason, allocatedBytes: bytes)
        }

        // 反向索引只作否决。不允许从“未阻断”或一条强路径边推导独占。
        let assessment = graph.assess(target: target, at: selection.observedAt)
        if !target.baseRisk.isDeletable || assessment.ownershipClassification == .protected {
            return result(.protected, assessment.denylistMatch?.reason ?? "受风险红线或路径保护，仅供查看。")
        }
        if assessment.ownershipClassification == .shared {
            return result(.shared, assessment.reasons.first ?? "多个应用关联此项目。")
        }
        if (graph.bundleIndex[key.bundleID]?.count ?? 0) > 1 {
            return result(.shared, "存在相同标识的多个安装副本，无法区分独占归属。")
        }
        if target.kind == .groupContainer || target.associatedAppGroupID != nil
            || assessment.edges.contains(where: { $0.evidence == .sharedBy }) {
            return result(.shared, "存在应用组或共享组件关联，不视为本副本独占。")
        }
        guard !assessment.isBlockedFromSelection, !assessment.hasEvidenceGap,
              !graph.hasCoverageGap, key.isValid, selection.observedAt.timeIntervalSinceReferenceDate.isFinite,
              let app = graph.appsByKey[key], app.installationKey == key,
              app.observedAt == selection.observedAt, app.codeSignature.signatureState == .signed,
              graph.bundleIndex[key.bundleID]?.map(\.installationKey) == [key] else {
            return result(.unverified, "当前副本、签名或应用发现覆盖未核实。")
        }
        guard let observed, observed.path != app.bundlePath,
              !(observed.isDirectory && app.bundlePath.hasPrefix(observed.path + "/")),
              !observed.path.hasPrefix(app.bundlePath + "/"),
              app.codeSignature.signingIdentifier.map({ $0 == key.bundleID }) ?? true,
              target.associatedBundleID.map({ $0 == key.bundleID }) ?? true,
              target.associatedTeamID.map({ $0 == app.codeSignature.trustedTeamID }) ?? true,
              assessment.referencingApps.allSatisfy({ $0 == key }) else {
            return result(.unverified, "目标对象身份缺失、重复，或其他关联与当前副本不一致。")
        }
        // 图按精确路径评估；目录与其他副本的父子路径相交时也不能称为独占。
        if graph.edges.contains(where: { edge in
            let overlaps = (observed.isDirectory && edge.targetPath.hasPrefix(observed.path + "/"))
                || observed.path.hasPrefix(edge.targetPath + "/")
            return overlaps && (edge.appInstallationKey != key || edge.evidence == .sharedBy)
        }) {
            return result(.unverified, "父目录或子项还有其他应用关联，无法确认整个目标的归属。")
        }
        switch input.association {
        case .nameOnly:
            return result(.unverified, "仅名称匹配，不能证明归属。")
        case .historical:
            return result(.unverified, "历史记录不代表当前安装副本的归属。")
        case .unknown:
            return result(.unverified, "没有当前对象与该安装副本的独占关联证据。")
        case let .verifiedExclusive(boundSelection, boundObject):
            guard target.weakNameMatchHint == nil else {
                return result(.unverified, "名称提示不能替代当前对象关联核验。")
            }
            guard boundSelection == selection, boundObject == observed else {
                return result(.unverified, "安装副本、观察批次、卷或对象已变化，不能沿用原有证据。")
            }
            if caseConflict {
                return result(.unverified, "当前记录中存在仅大小写不同的应用标识，无法确认独占归属。")
            }
            return result(.exclusive, "本次核验的对象仅关联此安装副本，未发现共享冲突。")
        }
    }
}
