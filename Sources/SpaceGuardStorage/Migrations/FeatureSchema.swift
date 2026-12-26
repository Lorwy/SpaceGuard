import SpaceGuardCore

extension StorageSchema {
    /// 旧记录保留原值；空时间仅表示没有可验证的身份观测时点。
    static let createVersion6 = """
        ALTER TABLE AppIdentity ADD COLUMN identity_observed_at INTEGER;
        ALTER TABLE AppIdentity ADD COLUMN identity_conflicted INTEGER NOT NULL DEFAULT 0
            CHECK (identity_conflicted IN (0, 1) AND (identity_conflicted = 0 OR identity_observed_at IS NOT NULL));
        """

    static let version2Tables = [
        "AppIdentity", "OwnershipEdge", "CleanupRule", "RulePackVersion", "Operation", "OperationItem", "FileEvent"
    ]

    // v2 时间列使用可按时间排序的 Date 位编码；不改变已持久化的 v1 Unix REAL 时间。
    static let createVersion2 = """
        CREATE TABLE AppIdentity (
            id INTEGER PRIMARY KEY,
            bundle_id TEXT NOT NULL CHECK (length(bundle_id) > 0),
            team_id TEXT CHECK (length(team_id) > 0),
            app_name TEXT NOT NULL CHECK (length(app_name) > 0),
            version TEXT CHECK (length(version) > 0),
            signature_state TEXT NOT NULL CHECK (signature_state IN ('signed', 'unsigned', 'invalid', 'unknown')),
            volume_id INTEGER NOT NULL,
            file_id INTEGER NOT NULL,
            UNIQUE (volume_id, file_id, bundle_id)
        ) STRICT;
        CREATE INDEX AppIdentity_bundle_team ON AppIdentity(bundle_id, team_id);

        CREATE TABLE OwnershipEdge (
            file_node_id INTEGER NOT NULL REFERENCES FileNode(id),
            app_identity_id INTEGER NOT NULL REFERENCES AppIdentity(id),
            evidence_type TEXT NOT NULL CHECK (evidence_type IN
                ('installedBy', 'ownedBy', 'references', 'sharedBy', 'observedWith')),
            -- 非负 Double 的 IEEE 位编码；上界为 1.0 的位模式。
            confidence INTEGER NOT NULL CHECK (confidence BETWEEN 0 AND 0x3FF0000000000000),
            first_seen_at INTEGER NOT NULL,
            last_verified_at INTEGER NOT NULL CHECK (last_verified_at >= first_seen_at),
            PRIMARY KEY (file_node_id, app_identity_id, evidence_type)
        ) STRICT;
        CREATE INDEX OwnershipEdge_app_identity ON OwnershipEdge(app_identity_id, file_node_id);

        CREATE TABLE RulePackVersion (
            version TEXT NOT NULL CHECK (length(version) > 0),
            source TEXT NOT NULL CHECK (source IN ('builtin', 'local', 'ota')),
            signature_ed25519 TEXT CHECK (length(signature_ed25519) = 88),
            installed_at INTEGER NOT NULL,
            is_active INTEGER NOT NULL CHECK (is_active IN (0, 1)),
            rollback_eligible INTEGER NOT NULL CHECK (rollback_eligible IN (0, 1)),
            PRIMARY KEY (source, version),
            CHECK (source <> 'ota' OR signature_ed25519 IS NOT NULL)
        ) STRICT;
        CREATE UNIQUE INDEX RulePackVersion_active_source ON RulePackVersion(source) WHERE is_active = 1;

        CREATE TABLE CleanupRule (
            id TEXT NOT NULL CHECK (length(id) > 0),
            pack_version TEXT NOT NULL,
            source TEXT NOT NULL,
            definition_json TEXT NOT NULL CHECK (length(definition_json) > 0),
            enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
            PRIMARY KEY (source, pack_version, id),
            FOREIGN KEY (source, pack_version) REFERENCES RulePackVersion(source, version)
        ) STRICT;

        CREATE TABLE Operation (
            id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
            created_at INTEGER NOT NULL,
            type TEXT NOT NULL CHECK (type IN ('trash', 'uninstall', 'dedupeTrash', 'cleanup')),
            status TEXT NOT NULL CHECK (status IN ('pending', 'completed', 'partiallyCompleted', 'cancelled', 'failed')),
            estimated_freed_bytes INTEGER CHECK (estimated_freed_bytes >= 0),
            actual_freed_bytes INTEGER CHECK (actual_freed_bytes >= 0),
            CHECK (status <> 'pending' OR actual_freed_bytes IS NULL)
        ) STRICT;
        CREATE INDEX Operation_recent ON Operation(created_at DESC, id);

        CREATE TABLE OperationItem (
            id TEXT NOT NULL CHECK (length(id) = 36),
            operation_id TEXT NOT NULL REFERENCES Operation(id),
            position INTEGER NOT NULL CHECK (position >= 0),
            volume_id INTEGER NOT NULL,
            file_id INTEGER NOT NULL,
            original_path TEXT NOT NULL CHECK (substr(original_path, 1, 1) = '/'),
            trash_path TEXT CHECK (substr(trash_path, 1, 1) = '/'),
            file_type TEXT NOT NULL,
            size INTEGER NOT NULL CHECK (size >= 0),
            modified_at INTEGER,
            risk_level TEXT NOT NULL CHECK (risk_level IN ('R1', 'R2', 'R3')),
            rule_id TEXT,
            status TEXT NOT NULL CHECK (status IN
                ('pending', 'completed', 'skipped', 'toctouMismatch', 'failed', 'restored')),
            error TEXT,
            PRIMARY KEY (operation_id, id),
            UNIQUE (operation_id, position),
            CHECK ((status IN ('completed', 'restored')) = (trash_path IS NOT NULL)),
            CHECK (status <> 'pending' OR error IS NULL)
        ) STRICT;

        CREATE TABLE FileEvent (
            id INTEGER PRIMARY KEY,
            kind TEXT NOT NULL CHECK (kind IN ('change', 'burstWrite')),
            event_id INTEGER,
            volume_id INTEGER NOT NULL,
            path TEXT NOT NULL CHECK (substr(path, 1, 1) = '/'),
            observed_at INTEGER NOT NULL,
            resolution_state TEXT CHECK (resolution_state IN ('pending', 'resolved', 'needsRescan')),
            delta_bytes INTEGER CHECK (delta_bytes > 0),
            window_started_at INTEGER,
            process_pid INTEGER CHECK (process_pid BETWEEN 1 AND 2147483647),
            process_name TEXT CHECK (length(process_name) > 0),
            parent_chain TEXT,
            CHECK (
                (kind = 'change' AND event_id IS NOT NULL AND resolution_state IS NOT NULL
                    AND delta_bytes IS NULL AND window_started_at IS NULL AND process_pid IS NULL)
                OR
                (kind = 'burstWrite' AND event_id IS NULL AND resolution_state IS NULL
                    AND delta_bytes IS NOT NULL AND window_started_at IS NOT NULL AND window_started_at < observed_at)
            ),
            CHECK (process_pid IS NOT NULL OR (process_name IS NULL AND parent_chain IS NULL))
        ) STRICT;
        CREATE UNIQUE INDEX FileEvent_change_identity
            ON FileEvent(volume_id, event_id, path) WHERE kind = 'change';
        CREATE INDEX FileEvent_volume_time ON FileEvent(volume_id, observed_at DESC, id DESC);
        CREATE INDEX FileEvent_volume_kind_time ON FileEvent(volume_id, kind, observed_at DESC, id DESC);
        """

    static let version3Tables = ["FileEventReplayReceipt"]

    // 旧变化的日志世代未知，保持旧唯一键，不给存量数据猜测或回填世代。
    static let createVersion3 = """
        CREATE TABLE FileEventReplayReceipt (
            id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
            journal_id TEXT NOT NULL CHECK (length(journal_id) = 36),
            volume_id INTEGER NOT NULL,
            event_count INTEGER NOT NULL CHECK (event_count BETWEEN 1 AND 1024)
        ) STRICT;
        ALTER TABLE FileEvent ADD COLUMN replay_receipt_id TEXT REFERENCES FileEventReplayReceipt(id);
        ALTER TABLE FileEvent ADD COLUMN replay_journal_id TEXT;
        ALTER TABLE FileEvent ADD COLUMN replay_position INTEGER;
        ALTER TABLE FileEvent ADD COLUMN replay_initial_resolution TEXT
            CHECK (
                (replay_receipt_id IS NULL AND replay_journal_id IS NULL AND replay_position IS NULL
                    AND replay_initial_resolution IS NULL)
                OR
                (kind = 'change' AND replay_receipt_id IS NOT NULL
                    AND replay_journal_id IS NOT NULL AND length(replay_journal_id) = 36
                    AND replay_position IS NOT NULL AND replay_position BETWEEN 0 AND 1023
                    AND replay_initial_resolution IS NOT NULL
                    AND replay_initial_resolution IN ('pending', 'resolved', 'needsRescan'))
            );

        DROP INDEX FileEvent_change_identity;
        CREATE UNIQUE INDEX FileEvent_change_identity
            ON FileEvent(volume_id, event_id, path) WHERE kind = 'change' AND replay_journal_id IS NULL;
        CREATE UNIQUE INDEX FileEvent_replay_identity
            ON FileEvent(replay_journal_id, event_id, path COLLATE BINARY) WHERE replay_journal_id IS NOT NULL;
        CREATE UNIQUE INDEX FileEvent_replay_order
            ON FileEvent(replay_receipt_id, replay_position) WHERE replay_receipt_id IS NOT NULL;
        """

    // 没有可靠来源 ID 或卷日志世代的旧突增保留原状；不按时间和路径猜测回填。
    static let createVersion4 = """
        ALTER TABLE FileEvent ADD COLUMN radar_burst_id TEXT;
        ALTER TABLE FileEvent ADD COLUMN radar_burst_journal_id TEXT
            CHECK (
                (radar_burst_id IS NULL AND radar_burst_journal_id IS NULL)
                OR
                (kind = 'burstWrite' AND radar_burst_id IS NOT NULL AND length(radar_burst_id) = 36
                    AND radar_burst_journal_id IS NOT NULL AND length(radar_burst_journal_id) = 36
                    AND volume_id <> 0 AND process_pid IS NULL)
            );
        CREATE UNIQUE INDEX FileEvent_radar_burst_identity
            ON FileEvent(radar_burst_id) WHERE radar_burst_id IS NOT NULL;
        CREATE INDEX FileEvent_radar_burst_history
            ON FileEvent(radar_burst_journal_id, observed_at DESC, id DESC) WHERE radar_burst_journal_id IS NOT NULL;
        """
}
