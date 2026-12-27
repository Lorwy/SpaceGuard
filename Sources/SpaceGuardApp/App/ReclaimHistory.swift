import Darwin
import Foundation
import SQLite3
import SpaceGuardCore
import SpaceGuardScanner

/// 仅保存只读历史。分块编码清单，事务失败保留上一份完整结果。
struct ReclaimHistory {
    let url: URL
    private enum Page: Codable {
        case header(PersistedSpaceReclaimState)
        case candidate(ReclaimCandidateItem)
        case directory(FileHeavyDirectoryItem)
        case files([DirectFileSnapshot])
        case large([LargeFileItem])
        case end
    }

    private func failure(_ operation: String) -> SpaceGuardError {
        .systemCallFailed(operation: operation, path: url.path, errnoCode: EIO)
    }

    private func access<T>(write: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        let dir = url.deletingLastPathComponent()
        if write && !AtomicCompressedFileStore<PersistedSpaceReclaimState>.ensureSecureDirectory(dir) {
            throw failure("history.directory")
        }
        let fd = Darwin.open(url.path, (write ? O_RDWR | O_CREAT : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure("history.open") }
        var st = stat()
        let valid = fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFREG &&
            st.st_uid == geteuid() && st.st_nlink == 1 && st.st_mode & 0o077 == 0
        _ = Darwin.close(fd)
        guard valid else { throw failure("history.permissions") }
        var connection: OpaquePointer?
        let flags = (write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        guard let resolved = Darwin.realpath(dir.path, nil) else { throw failure("history.path") }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/" + url.lastPathComponent
        let status = sqlite3_open_v2(path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard status == SQLITE_OK, let connection else { throw failure("sqlite.open") }
        return try body(connection)
    }

    func save(_ state: PersistedSpaceReclaimState) throws {
        try access(write: true) { db in
            let sql = "BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS pages (value BLOB NOT NULL); DELETE FROM pages;"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure("sqlite.begin") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT INTO pages VALUES (?)", -1, &stmt, nil) == SQLITE_OK else {
                throw failure("sqlite.prepare")
            }
            defer { sqlite3_finalize(stmt) }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            func append(_ page: Page) throws {
                let bytes = try encoder.encode(page)
                try bytes.withUnsafeBytes { raw in
                    defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
                    guard let count = Int32(exactly: raw.count),
                          sqlite3_bind_blob(stmt, 1, raw.baseAddress, count, nil) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_DONE else { throw failure("sqlite.insert") }
                }
            }
            let scan = state.scanResult
            try append(.header(state.replacingResults([], [], [])))
            func chunks<T>(_ items: [T], _ page: ([T]) -> Page) throws {
                for start in stride(from: 0, to: items.count, by: 1024) {
                    try append(page(Array(items[start..<min(items.count, start + 1024)])))
                }
            }
            for var item in scan.reclaimItems {
                let entries = item.frozenEntries
                if entries != nil { item.frozenEntries = [] }
                try append(.candidate(item))
                if let entries { try chunks(entries, Page.files) }
            }
            for var dir in scan.heavyDirectories {
                let entries = dir.directFiles
                dir.directFiles = []
                try append(.directory(dir))
                try chunks(entries, Page.files)
            }
            try chunks(scan.largeFiles, Page.large)
            try append(.end)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw failure("sqlite.commit") }
        }
    }

    func load() throws -> PersistedSpaceReclaimState? {
        try access(write: false) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT value FROM pages ORDER BY rowid", -1, &stmt, nil) == SQLITE_OK else {
                throw failure("sqlite.prepare")
            }
            defer { sqlite3_finalize(stmt) }
            var header: PersistedSpaceReclaimState?
            var items: [ReclaimCandidateItem] = []
            var dirs: [FileHeavyDirectoryItem] = []
            var large: [LargeFileItem] = []
            let decoder = PropertyListDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let buffer = sqlite3_column_blob(stmt, 0) else { return nil }
                let data = Data(bytes: buffer, count: Int(sqlite3_column_bytes(stmt, 0)))
                switch try decoder.decode(Page.self, from: data) {
                case .header(let value): header = value
                case .candidate(let item): items.append(item)
                case .directory(let dir): dirs.append(dir)
                case .files(let entries):
                    if !dirs.isEmpty { dirs[dirs.count - 1].directFiles.append(contentsOf: entries) }
                    else if !items.isEmpty { items[items.count - 1].frozenEntries?.append(contentsOf: entries) }
                    else { return nil }
                case .large(let files): large.append(contentsOf: files)
                case .end: return header?.replacingResults(items, large, dirs)
                }
            }
            return nil
        }
    }
}

private extension PersistedSpaceReclaimState {
    func replacingResults(_ items: [ReclaimCandidateItem], _ files: [LargeFileItem], _ dirs: [FileHeavyDirectoryItem]) -> Self {
        let scan = scanResult
        return Self(schemaVersion: schemaVersion, savedAt: savedAt, thresholdBytes: thresholdBytes,
                    customLargeScanRootPath: customLargeScanRootPath, collapsedCategories: collapsedCategories,
                    scanResult: SpaceReclaimScanResult(
                        reclaimItems: items, largeFiles: files, heavyDirectories: dirs,
                        scannedRootPath: scan.scannedRootPath, thresholdBytes: scan.thresholdBytes,
                        visitedEntries: scan.visitedEntries, wasTruncated: scan.wasTruncated,
                        skippedDirectoryCount: scan.skippedDirectoryCount, scannedAt: scan.scannedAt
                    ))
    }
}
