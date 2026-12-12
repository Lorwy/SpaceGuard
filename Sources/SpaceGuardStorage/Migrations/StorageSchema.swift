import SpaceGuardCore

enum StorageSchema {
    // 迁移按序追加，数组下标与 user_version 固定对应；同一事务推进所有待执行步骤。
    private static let migrations: [(sql: String, tables: [String])] = [
        (createVersion1, ["Scan", "FileNode", "DirectorySnapshot"]),
        (createVersion2, version2Tables),
        (createVersion3, version3Tables),
        (createVersion4, []),
        (createVersion5, ["ScanSnapshotBatch"]),
        (createVersion6, [])
    ]
    static let currentVersion = Int64(migrations.count)

    static func prepare(_ database: SQLiteDatabase) throws {
        try database.enableConnectionOptions()
        try database.retryStartupLocks { try prepareSchema(database) }
    }

    private static func prepareSchema(_ database: SQLiteDatabase) throws {
        let initial = try version(in: database)
        try requireSupported(initial)
        try database.enableWAL()
        if initial < currentVersion {
            try database.transaction {
                // 另一个连接可能先完成迁移；在取得写锁后以实际版本为准。
                let locked = try version(in: database)
                try requireSupported(locked)
                try requireTables(for: locked, in: database)
                for (index, migration) in migrations.enumerated() where Int64(index + 1) > locked {
                    try database.execute(migration.sql)
                    try database.execute("PRAGMA user_version = \(index + 1)")
                }
                try requireTables(for: currentVersion, in: database)
            }
        } else {
            try requireTables(for: initial, in: database)
        }
    }

    private static func requireTables(for version: Int64, in database: SQLiteDatabase) throws {
        guard version > 0 else { return }
        let expected = migrations.prefix(Int(version)).flatMap(\.tables)
        let tables = try database.query(
            "SELECT name FROM sqlite_master WHERE type = 'table'", decode: { try $0.text(0) }
        )
        guard Set(expected).isSubset(of: tables) else { throw invalid("incomplete storage schema") }
    }

    private static func version(in database: SQLiteDatabase) throws -> Int64 {
        guard let value = try database.query("PRAGMA user_version", decode: { try $0.integer(0) }).first else {
            throw invalid("SQLite user_version is unavailable")
        }
        return value
    }

    private static func requireSupported(_ version: Int64) throws {
        guard (0...currentVersion).contains(version) else {
            throw invalid("unsupported SQLite schema version \(version); maximum \(currentVersion)")
        }
    }

    // 保持历史 DDL 原样；测试使用它创建真实的 v1 数据库验证升级。
    static let createVersion1 = """
        CREATE TABLE Scan (
            id INTEGER PRIMARY KEY,
            root_path TEXT NOT NULL CHECK (length(root_path) > 0),
            volume_uuid TEXT,
            started_at REAL NOT NULL,
            finished_at REAL CHECK (finished_at >= started_at),
            inaccessible_count INTEGER NOT NULL DEFAULT 0 CHECK (inaccessible_count >= 0),
            status TEXT NOT NULL CHECK (status IN ('running', 'completed', 'cancelled', 'failed')),
            CHECK ((status = 'running') = (finished_at IS NULL))
        ) STRICT;

        CREATE TABLE FileNode (
            id INTEGER PRIMARY KEY,
            scan_id INTEGER NOT NULL REFERENCES Scan(id),
            volume_id INTEGER NOT NULL,
            file_id INTEGER NOT NULL,
            parent_id INTEGER CHECK (parent_id < id),
            name TEXT NOT NULL,
            path TEXT NOT NULL CHECK (length(path) > 0),
            file_type TEXT NOT NULL,
            logical_size INTEGER NOT NULL CHECK (logical_size >= 0),
            allocated_size INTEGER NOT NULL CHECK (allocated_size >= 0),
            estimated_reclaimable_size INTEGER CHECK (estimated_reclaimable_size >= 0),
            created_at REAL,
            modified_at REAL,
            accessed_at REAL,
            first_seen_at REAL NOT NULL,
            last_seen_at REAL NOT NULL CHECK (last_seen_at >= first_seen_at),
            flags INTEGER NOT NULL,
            permission_state TEXT NOT NULL,
            UNIQUE (scan_id, path),
            UNIQUE (scan_id, id),
            FOREIGN KEY (scan_id, parent_id) REFERENCES FileNode(scan_id, id)
        ) STRICT;
        CREATE INDEX FileNode_scan_parent_id ON FileNode(scan_id, parent_id, id);
        CREATE INDEX FileNode_scan_identity ON FileNode(scan_id, volume_id, file_id);

        CREATE TABLE DirectorySnapshot (
            id INTEGER PRIMARY KEY,
            captured_at REAL NOT NULL,
            volume_id INTEGER NOT NULL,
            file_id INTEGER NOT NULL,
            path TEXT NOT NULL CHECK (length(path) > 0),
            allocated_size INTEGER NOT NULL CHECK (allocated_size >= 0),
            file_count INTEGER NOT NULL CHECK (file_count >= 0)
        ) STRICT;
        CREATE INDEX DirectorySnapshot_identity_time
            ON DirectorySnapshot(volume_id, file_id, captured_at DESC, id DESC);
        """

    // v5 起从同一扫描读取覆盖证据；旧快照保留 NULL，绝不推测历史归属。
    static let createVersion5 = """
        CREATE TABLE ScanSnapshotBatch (
            scan_id INTEGER PRIMARY KEY REFERENCES Scan(id),
            root_volume_id INTEGER NOT NULL,
            root_file_id INTEGER NOT NULL,
            root_allocated_bytes INTEGER NOT NULL CHECK (root_allocated_bytes >= 0),
            minimum_allocated_bytes INTEGER NOT NULL CHECK (minimum_allocated_bytes >= 0),
            directory_count INTEGER NOT NULL CHECK (directory_count > 0),
            snapshot_count INTEGER NOT NULL CHECK (snapshot_count BETWEEN 0 AND directory_count)
        ) STRICT;

        ALTER TABLE DirectorySnapshot ADD COLUMN scan_id INTEGER REFERENCES ScanSnapshotBatch(scan_id);
        CREATE UNIQUE INDEX DirectorySnapshot_scan_path ON DirectorySnapshot(scan_id, path);
        CREATE INDEX Scan_root_attempt ON Scan(root_path, id DESC);
        CREATE INDEX FileNode_scan_directories ON FileNode(scan_id, path) WHERE file_type = 'directory';
        """
}
