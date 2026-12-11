import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage
import SwiftUI
import UniformTypeIdentifiers

/// 严格零写入的持久化事务账本只读服务（用于主窗口 `.operations` 核验与历史展示）。
///
/// 遵循主窗口只读边界：
/// - 通过 `open(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` 与 `openat(..., O_RDONLY | O_NOFOLLOW)` 锚定文件，
///   使用 `FeatureLedger(readOnlyLedgerFrom:)` 进行内存 `SQLITE_DESERIALIZE_READONLY` 读取；
/// - 绝不新建空库、绝不创建 `.lock`/`-wal`/`-shm` 文件，发现非空 `-wal` 或对账日志损坏均 fail-closed 拒绝；
/// - 所有写、预检、授权、执行与撤销操作均强制 fail-closed 拒绝（`ENOTSUP`），绝不触碰 `~/.Trash` 或个人文件。
public final class ReadOnlyPersistedOpsService: CleanTransactionServicing, @unchecked Sendable {
    private static let maxReconciliationJournalBytes = 16 * 1024 * 1024
    public let databaseURL: URL?
    private let denylist: HardcodedDenylist

    public init(
        databaseURL: URL? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) {
        self.databaseURL = databaseURL
        self.denylist = denylist
    }

    public func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
        throw SpaceGuardError.systemCallFailed(
            operation: "staticPreflight(readonly-host)",
            path: manifest.items.first?.canonicalPath ?? "",
            errnoCode: ENOTSUP
        )
    }

    public func issueAuthorization(
        manifest: OperationManifest,
        confirmation: RiskConfirmation
    ) async throws -> DeletionAuthorization {
        _ = confirmation
        throw SpaceGuardError.systemCallFailed(
            operation: "issueAuthorization(readonly-host)",
            path: manifest.items.first?.canonicalPath ?? "",
            errnoCode: ENOTSUP
        )
    }

    public func revokeAuthorization(authorizationID: UUID, reason: String) async {
        _ = authorizationID
        _ = reason
    }

    public func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> DeletionExecutionResult {
        _ = authorization
        _ = cancellationCheck
        throw SpaceGuardError.systemCallFailed(
            operation: "execute(readonly-host)",
            path: manifest.items.first?.canonicalPath ?? "",
            errnoCode: ENOTSUP
        )
    }

    public func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
        _ = operationID
        throw SpaceGuardError.systemCallFailed(
            operation: "restore(readonly-host)",
            path: itemID.uuidString,
            errnoCode: ENOTSUP
        )
    }

    public func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
        guard let dbURL = databaseURL else {
            throw SpaceGuardError.storageError(reason: "尚未选择本地事务账本（.sqlite），当前仅处于未读取只读态")
        }
        guard dbURL.isFileURL,
              !dbURL.hasDirectoryPath,
              !dbURL.path.isEmpty,
              !dbURL.path.utf8.contains(0),
              dbURL.pathExtension.lowercased() == "sqlite" else {
            throw SpaceGuardError.storageError(reason: "仅支持选择扩展名为 .sqlite 的离线事务账本文件：\(dbURL.path)")
        }

        let parentURL = dbURL.deletingLastPathComponent()
        let dbName = dbURL.lastPathComponent
        guard !dbName.isEmpty, dbName != ".", dbName != ".." else {
            throw SpaceGuardError.storageError(reason: "事务账本文件名不合法：\(dbURL.path)")
        }

        try denylist.validateDeletable(path: dbURL.path, isDirectory: false)
        try denylist.validateDeletable(path: parentURL.path, isDirectory: true)

        guard let resolvedParent = Self.realPathSync(parentURL.path) else {
            throw SpaceGuardError.systemCallFailed(
                operation: "realpath(ledgerParent)",
                path: parentURL.path,
                errnoCode: errno == 0 ? ENOENT : errno
            )
        }
        try denylist.validateDeletable(
            path: parentURL.path,
            resolvedPath: resolvedParent,
            isDirectory: true
        )

        errno = 0
        let parentFD = Darwin.open(resolvedParent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else {
            throw Self.mapPosixError(errno, operation: "open(ledgerParent)", path: resolvedParent)
        }
        defer { Darwin.close(parentFD) }

        var mountInfo = statfs()
        guard Darwin.fstatfs(parentFD, &mountInfo) == 0,
              (mountInfo.f_flags & UInt32(MNT_LOCAL)) != 0 else {
            throw SpaceGuardError.storageError(reason: "只读模式仅支持本地挂载卷上的事务账本：\(resolvedParent)")
        }

        // 1. 检查 SQLite sidecar（-wal / -journal / -shm）：存在非空或非常规文件时拒绝读取不完整账本
        try Self.ensureNoPendingSQLiteSidecars(in: parentFD, databaseName: dbName, basePath: dbURL.path)

        // 2. 在打开任何文件描述符前先通过 fstatat 校验常规单链接文件并向同进程 inode 门禁申请只读租约，
        //    确保绝不会因 open/close 释放同进程已有 FeatureLedger 连接的 POSIX fcntl 锁
        var preOpenStat = stat()
        errno = 0
        guard Darwin.fstatat(parentFD, dbName, &preOpenStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            let err = errno
            if err == ENOENT {
                throw SpaceGuardError.storageError(reason: "选定的事务账本文件不存在：\(dbURL.path)")
            }
            throw Self.mapPosixError(err, operation: "fstatat(ledgerPreOpen)", path: dbURL.path)
        }
        guard (preOpenStat.st_mode & S_IFMT) == S_IFREG else {
            throw SpaceGuardError.storageError(reason: "选定的事务账本路径不是常规文件（含符号链接或目录）：\(dbURL.path)")
        }
        guard preOpenStat.st_uid == Darwin.geteuid() else {
            throw SpaceGuardError.permissionDenied(path: dbURL.path, errnoCode: EACCES)
        }
        guard preOpenStat.st_nlink == 1 else {
            throw SpaceGuardError.storageError(reason: "只读模式拒绝读取存在多硬链接的事务账本（st_nlink=\(preOpenStat.st_nlink)）")
        }
        let ledgerIdentity = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: preOpenStat.st_dev)),
            fileID: UInt64(preOpenStat.st_ino)
        )
        guard let readOnlyLease = FeatureLedger.acquireReadOnlyLeaseIfIdle(for: ledgerIdentity) else {
            throw SpaceGuardError.storageError(
                reason: "当前进程内仍有活跃的 FeatureLedger 连接占用该账本，已拒绝打开文件描述符以保护 POSIX 锁安全"
            )
        }
        defer { withExtendedLifetime(readOnlyLease) {} }

        // 3. 纯只读读取 .reconciliation.json（绝不创建 .lock 文件），并保留读取前快照（absent / present+stat）
        let journalName = dbName + ".reconciliation.json"
        let journalPath = dbURL.appendingPathExtension("reconciliation.json").path
        let beforeJournal = try Self.readReconciliationSnapshotReadOnly(
            in: parentFD,
            fileName: journalName,
            fullPath: journalPath
        )

        errno = 0
        let dbFD = Darwin.openat(parentFD, dbName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard dbFD >= 0 else {
            let err = errno
            if err == ENOENT {
                throw SpaceGuardError.storageError(reason: "选定的事务账本文件不存在：\(dbURL.path)")
            }
            if err == ELOOP {
                throw SpaceGuardError.toctouMismatch(
                    path: dbURL.path,
                    reason: "拒绝跟随符号链接打开事务账本"
                )
            }
            throw Self.mapPosixError(err, operation: "openat(ledger)", path: dbURL.path)
        }
        defer { Darwin.close(dbFD) }

        var beforeStat = stat()
        errno = 0
        guard Darwin.fstat(dbFD, &beforeStat) == 0 else {
            throw Self.mapPosixError(errno, operation: "fstat(ledger)", path: dbURL.path)
        }
        guard (beforeStat.st_mode & S_IFMT) == S_IFREG,
              Self.sameFileObservation(preOpenStat, beforeStat) else {
            throw SpaceGuardError.toctouMismatch(
                path: dbURL.path,
                reason: "事务账本在申请租约与打开句柄之间发生变更"
            )
        }

        let ledger = try FeatureLedger(readOnlyLedgerFrom: dbFD)
        do {
            let operations = try await ledger.recentOperations(limit: limit)
            try await ledger.close()

            // 3. 联合快照复核：账本 FD 与目录项身份/大小/mtime/ctime、SQLite sidecars、以及对账日志（含 absent 状态）须全部未漂移
            var afterFDStat = stat()
            errno = 0
            guard Darwin.fstat(dbFD, &afterFDStat) == 0,
                  Self.sameFileObservation(beforeStat, afterFDStat) else {
                throw SpaceGuardError.toctouMismatch(
                    path: dbURL.path,
                    reason: "只读读取期间事务账本文件句柄状态或时间戳发生变更"
                )
            }
            var afterAtStat = stat()
            errno = 0
            guard Darwin.fstatat(parentFD, dbName, &afterAtStat, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.sameFileObservation(beforeStat, afterAtStat) else {
                throw SpaceGuardError.toctouMismatch(
                    path: dbURL.path,
                    reason: "只读读取期间事务账本目录项被替换或修改"
                )
            }
            try Self.ensureNoPendingSQLiteSidecars(in: parentFD, databaseName: dbName, basePath: dbURL.path)
            try Self.verifyReconciliationSnapshotUnchanged(
                beforeJournal,
                in: parentFD,
                fileName: journalName,
                fullPath: journalPath
            )

            return operations.map { op in
                let pending = beforeJournal.records.filter { $0.operationID == op.manifest.id }
                return OperationExecutionSummary(
                    operation: op,
                    observedVolumeDeltaBytes: nil,
                    pendingReconciliationRecords: pending
                )
            }
        } catch {
            try? await ledger.close()
            throw error
        }
    }

    private enum ReconciliationSnapshot {
        case absent
        case present(stat: stat, records: [ReconciliationRecord])

        var records: [ReconciliationRecord] {
            switch self {
            case .absent:
                return []
            case let .present(_, records):
                return records
            }
        }
    }

    private static func ensureNoPendingSQLiteSidecars(
        in parentFD: Int32,
        databaseName: String,
        basePath: String
    ) throws {
        for suffix in ["-wal", "-journal", "-shm"] {
            let sidecarName = databaseName + suffix
            let sidecarPath = basePath + suffix
            var sidecarStat = stat()
            errno = 0
            guard Darwin.fstatat(parentFD, sidecarName, &sidecarStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                let err = errno
                if err == ENOENT {
                    continue
                }
                throw mapPosixError(err, operation: "fstatat(\(suffix))", path: sidecarPath)
            }
            guard (sidecarStat.st_mode & S_IFMT) == S_IFREG else {
                throw SpaceGuardError.storageError(reason: "事务账本附属日志文件类型异常（\(sidecarPath)）")
            }
            guard sidecarStat.st_size == 0 else {
                throw SpaceGuardError.storageError(
                    reason: "检测到未合并或待恢复的 SQLite 日志 \(suffix)（\(sidecarStat.st_size) 字节），只读模式拒绝核验可能不一致的账本"
                )
            }
        }
    }

    private static func readReconciliationSnapshotReadOnly(
        in parentFD: Int32,
        fileName: String,
        fullPath: String
    ) throws -> ReconciliationSnapshot {
        errno = 0
        let fd = Darwin.openat(parentFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                return .absent
            }
            if err == ELOOP {
                throw SpaceGuardError.toctouMismatch(
                    path: fullPath,
                    reason: "对账日志为符号链接，已拒绝只读加载"
                )
            }
            throw mapPosixError(err, operation: "openat(reconciliation)", path: fullPath)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        errno = 0
        guard Darwin.fstat(fd, &st) == 0 else {
            throw mapPosixError(errno, operation: "fstat(reconciliation)", path: fullPath)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SpaceGuardError.storageError(reason: "对账日志不是常规文件：\(fullPath)")
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxReconciliationJournalBytes) else {
            throw SpaceGuardError.storageError(reason: "对账日志体积超出只读安全上限：\(fullPath)")
        }

        let expectedBytes = Int(st.st_size)
        var data = Data(capacity: expectedBytes)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
                if data.count > maxReconciliationJournalBytes {
                    throw SpaceGuardError.storageError(reason: "对账日志读取超出安全上限：\(fullPath)")
                }
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw mapPosixError(errno, operation: "read(reconciliation)", path: fullPath)
            }
        }

        var postReadStat = stat()
        errno = 0
        guard Darwin.fstat(fd, &postReadStat) == 0,
              sameFileObservation(st, postReadStat) else {
            throw SpaceGuardError.toctouMismatch(
                path: fullPath,
                reason: "对账日志在读取过程中发生并发变更"
            )
        }

        do {
            let records = try JSONDecoder().decode([ReconciliationRecord].self, from: data)
            return .present(stat: st, records: records)
        } catch {
            throw SpaceGuardError.storageError(
                reason: "对账日志读取或解码失败（\(fullPath)），已锁定停止：\(error.localizedDescription)"
            )
        }
    }

    private static func verifyReconciliationSnapshotUnchanged(
        _ snapshot: ReconciliationSnapshot,
        in parentFD: Int32,
        fileName: String,
        fullPath: String
    ) throws {
        var currentStat = stat()
        errno = 0
        let rc = Darwin.fstatat(parentFD, fileName, &currentStat, AT_SYMLINK_NOFOLLOW)
        switch snapshot {
        case .absent:
            if rc == 0 {
                throw SpaceGuardError.toctouMismatch(
                    path: fullPath,
                    reason: "只读核验窗口内新出现了对账日志，快照不一致，已停止展示"
                )
            }
            guard errno == ENOENT else {
                throw mapPosixError(errno, operation: "fstatat(reconciliation)", path: fullPath)
            }
        case let .present(beforeStat, _):
            guard rc == 0 else {
                let err = errno
                if err == ENOENT {
                    throw SpaceGuardError.toctouMismatch(
                        path: fullPath,
                        reason: "只读核验窗口内对账日志被移除，快照不一致，已停止展示"
                    )
                }
                throw mapPosixError(err, operation: "fstatat(reconciliation)", path: fullPath)
            }
            guard (currentStat.st_mode & S_IFMT) == S_IFREG,
                  sameFileObservation(beforeStat, currentStat) else {
                throw SpaceGuardError.toctouMismatch(
                    path: fullPath,
                    reason: "只读核验窗口内对账日志发生修改或替换，快照不一致，已停止展示"
                )
            }
        }
    }

    private static func sameFileObservation(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_size == rhs.st_size
            && lhs.st_mode == rhs.st_mode
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func realPathSync(_ path: String) -> String? {
        guard let cPtr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cPtr) }
        return String(cString: cPtr)
    }

    private static func mapPosixError(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }
}

/// 主窗口 `.operations` 只读账本核验状态。
public enum OpsReadOnlyHostState: Sendable, Equatable {
    case unselected
    case loading
    case verified([OperationExecutionSummary])
    case failed(String)
}

/// 主窗口 `.operations` 专用只读 ViewModel（绝不暴露或触发任何撤销/删除写操作）。
@MainActor
@Observable
public final class OpsReadOnlyHostViewModel {
    public private(set) var selectedDatabaseURL: URL?
    public private(set) var state: OpsReadOnlyHostState = .unselected

    @ObservationIgnored private var loadEpoch: UInt64 = 0
    @ObservationIgnored private var activeLoadID: UUID?

    public init(initialDatabaseURL: URL? = nil) {
        self.selectedDatabaseURL = initialDatabaseURL
    }

    public func selectLedger(url: URL?) async {
        selectedDatabaseURL = url
        guard let url else {
            invalidateInFlightLoads()
            state = .unselected
            return
        }
        await loadLedger(at: url)
    }

    public func reloadCurrentLedger() async {
        guard let url = selectedDatabaseURL else {
            invalidateInFlightLoads()
            state = .unselected
            return
        }
        await loadLedger(at: url)
    }

    public func clearSelection() {
        selectedDatabaseURL = nil
        invalidateInFlightLoads()
        state = .unselected
    }

    private func loadLedger(at url: URL) async {
        loadEpoch &+= 1
        let capturedEpoch = loadEpoch
        let loadID = UUID()
        activeLoadID = loadID
        state = .loading

        do {
            let service = ReadOnlyPersistedOpsService(databaseURL: url)
            let loaded = try await service.loadRecentHistory(limit: 50)
            guard activeLoadID == loadID, capturedEpoch == loadEpoch, selectedDatabaseURL == url else {
                return
            }
            activeLoadID = nil
            state = .verified(loaded)
        } catch {
            guard activeLoadID == loadID, capturedEpoch == loadEpoch, selectedDatabaseURL == url else {
                return
            }
            activeLoadID = nil
            state = .failed("只读核验事务账本失败，已暂停展示：\(error.localizedDescription)")
        }
    }

    private func invalidateInFlightLoads() {
        loadEpoch &+= 1
        activeLoadID = nil
    }
}

/// 主窗口 `.operations` 目的地的纯只读事务账本核验宿主页（绝不渲染撤销/删除按钮）。
struct OpsReadOnlyHostPage: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    @State private var viewModel: OpsReadOnlyHostViewModel

    init(
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        initialDatabaseURL: URL? = nil
    ) {
        self.fdaChecker = fdaChecker
        self.localization = localization
        self._viewModel = State(
            initialValue: OpsReadOnlyHostViewModel(initialDatabaseURL: initialDatabaseURL)
        )
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                if MainWindowView.shouldShowFDAGuide(for: .operations, fdaChecker: fdaChecker) {
                    FDAGuideCard(fdaChecker: fdaChecker, localization: localization)
                }

                contentSection
            }
            .padding(20)
        }
        .task {
            if viewModel.selectedDatabaseURL != nil, case .unselected = viewModel.state {
                await viewModel.reloadCurrentLedger()
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text(AppDestination.operations.titleKey))
                        .font(.title2.bold())
                    Text(
                        isEnglish
                        ? "Zero-write read-only ledger audit & reconciliation viewer (execution and undo are disabled)."
                        : "零写入只读事务账本核验与对账状态查看器（主窗口完全停用删除与撤销操作）。"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if viewModel.selectedDatabaseURL != nil {
                    Button(isEnglish ? "Reload" : "刷新核验") {
                        Task { await viewModel.reloadCurrentLedger() }
                    }
                    .buttonStyle(.bordered)

                    Button(isEnglish ? "Clear" : "清除账本") {
                        viewModel.clearSelection()
                    }
                    .buttonStyle(.bordered)
                }
                Button(isEnglish ? "Select Ledger (.sqlite)..." : "选择本地账本 (.sqlite)...") {
                    chooseDatabaseFile()
                }
                .buttonStyle(.borderedProminent)
            }

            if let dbURL = viewModel.selectedDatabaseURL {
                Text((isEnglish ? "Selected ledger: " : "当前核验账本：") + dbURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var contentSection: some View {
        switch viewModel.state {
        case .unselected:
            Text(
                isEnglish
                ? "No local ledger selected. Choose an existing .sqlite operation ledger to inspect persisted records and reconciliation status without writing to disk."
                : "尚未选择本地事务账本。请选择已有 .sqlite 事务账本，以零写入内存只读方式核验历史事务与对账状态。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))

        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(isEnglish ? "Verifying ledger and reconciliation journal..." : "正在只读核验事务账本与对账日志...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(16)

        case let .failed(reason):
            Text(reason)
                .font(.subheadline)
                .foregroundStyle(.red)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))

        case let .verified(summaries):
            if summaries.isEmpty {
                Text(isEnglish ? "Verified: no persisted operations in this ledger." : "已核验：该账本内暂无已记录的事务。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ForEach(summaries) { summary in
                    readOnlyOperationCard(summary)
                }
            }
        }
    }

    private func readOnlyOperationCard(_ summary: OperationExecutionSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("事务 \(summary.id.uuidString)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(summary.status.rawValue)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.16), in: Capsule())
            }

            HStack(spacing: 16) {
                Text("估算可回收：\(SpaceMetricFormatter.formatBytes(summary.estimatedReclaimableBytes))")
                Text("实测卷容量变化：\(SpaceMetricFormatter.formatSignedDelta(summary.observedVolumeDeltaBytes))")
                Text("账本记录释放：\(SpaceMetricFormatter.formatBytes(summary.actualFreedBytes))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            if !summary.pendingReconciliationRecords.isEmpty {
                Text("存在 \(summary.pendingReconciliationRecords.count) 条未决对账记录（只读展示，禁止撤销或重试）")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(summary.manifest.items) { item in
                let outcome = summary.outcomes.first(where: { $0.itemID == item.id })
                HStack(spacing: 8) {
                    Text(item.canonicalPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(outcome?.status.rawValue ?? "unknown")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private func chooseDatabaseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let sqliteType = UTType(filenameExtension: "sqlite") {
            panel.allowedContentTypes = [sqliteType]
        }
        panel.prompt = isEnglish ? "Inspect" : "只读核验"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            await viewModel.selectLedger(url: url)
        }
    }
}
