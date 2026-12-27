import Foundation
import SpaceGuardCore
import SpaceGuardScanner

extension ReclaimIndex {
    static let pageSize = 100
    struct CategoryTotal: Sendable {
        var count = 0
        var bytes: Int64 = 0
    }

    struct Page: Sendable {
        let totals: [ReclaimCategory: CategoryTotal]
        let result: SpaceReclaimScanResult
        let counts: [Int]
        let bytes: [Int64]
        let matches: Int
        let offset: Int
    }

    private static let dense = "scope='' AND n>=2 AND eligible=1 AND direct>=? AND (direct>=total*0.4 OR direct>=3*?)"
    private static let large = "scope='' AND size>=?"
    private static let category = "bytes>=1048576"

    func page(tab: Int, offset: Int = 0, search: String = "", oldest: Bool = false,
              catalog: LocalizedCatalog? = nil, locale: String = "zh-Hans") throws -> Page {
        try access { db in
            try db.exec("PRAGMA busy_timeout=3000; PRAGMA temp_store=FILE; PRAGMA cache_size=-4096")
            guard let job = try job(db) else { throw db.failure }
            let threshold = String(job.threshold)
            let sources = [("cats",Self.category,"bytes",[String]()),("files",Self.large,"size",[threshold]),
                           ("dirs",Self.dense,"direct",[threshold,threshold])]
            var counts: [Int] = [], bytes: [Int64] = []
            for (table, predicate, size, args) in sources {
                guard let row = try db.rows("SELECT count(*),sum(\(size)) FROM \(table) WHERE \(predicate)",args).first else { throw db.failure }
                counts.append(Int(row[0]) ?? 0)
                if table == "files", try db.number("SELECT EXISTS(SELECT 1 FROM linkedFolders)") != 0 {
                    bytes.append(Int64(try db.number("SELECT sum(b) FROM (SELECT max(size) b FROM files WHERE " + predicate + " GROUP BY device,inode)",args)))
                } else { bytes.append(Int64(row[1]) ?? 0) }
            }
            let (table, predicate, size, params) = sources[tab]
            var totals = [ReclaimCategory: CategoryTotal]()
            var filter = ""
            var args = params
            if tab == 0 {
                let query = search.lowercased()
                let strings = !query.isEmpty ? (catalog ?? LocalizedCatalog.load()) : nil
                if strings != nil {
                    try db.exec("CREATE TEMP TABLE matched(path TEXT PRIMARY KEY)")
                    filter = " AND path IN (SELECT path FROM matched)"
                }
                try eachCategory(db) { item, _, amount in
                    totals[item.category, default: CategoryTotal()].count += 1
                    totals[item.category, default: CategoryTotal()].bytes += amount
                    guard let strings else { return }
                    let fields = [item.path, item.displayName, item.reason,
                                  strings.string(forKey: item.category.titleKey, localeIdentifier: locale),
                                  strings.resolve(item.displayNameMessage, localeIdentifier: locale),
                                  strings.resolve(item.reasonMessage, localeIdentifier: locale)]
                    if fields.contains(where: { $0.lowercased().contains(query) }) {
                        try db.run("INSERT INTO matched VALUES(?)", [item.path])
                    }
                }
            } else if !search.isEmpty {
                filter = " AND instr(lower(path),lower(?))>0"
                args.append(search)
            }
            let from = " FROM \(table) WHERE \(predicate)\(filter)"
            let matches = search.isEmpty ? counts[tab] : try db.number("SELECT count(*)" + from,args)
            let order = tab == 1 && oldest ? "seconds ASC," : ""
            let start = min(max(0,offset),max(0,matches - 1) / Self.pageSize * Self.pageSize)
            let fields = ["payload,bytes,incomplete","path,device,inode,size,logical,seconds,nanos","path,device,inode,direct,n,children,total"]
            let rows = try db.rows("SELECT " + fields[tab] + from + " ORDER BY \(order)\(size) DESC,path LIMIT ? OFFSET ?",
                                   args + [String(Self.pageSize),String(start)])
            var items: [ReclaimCandidateItem] = [], files: [LargeFileItem] = [], dirs: [FileHeavyDirectoryItem] = []
            for row in rows {
                if tab == 0 {
                    guard let data = Data(base64Encoded: row[0]) else { throw db.failure }
                    let x = try JSONDecoder().decode(ReclaimCandidateItem.self, from: data)
                    let complete = row[2] == "0"
                    items.append(ReclaimCandidateItem(
                        id: x.id, category: x.category, safety: complete ? x.safety : .reviewRequired,
                        displayName: x.displayName, displayNameMessage: x.displayNameMessage,
                        path: x.path, reason: x.reason, reasonMessage: x.reasonMessage, identity: x.identity,
                        isDirectory: x.isDirectory, allocatedBytes: Int64(row[1]) ?? 0,
                        logicalBytes: x.logicalBytes, modifiedAt: x.modifiedAt, modifiedStamp: x.modifiedStamp,
                        isMeasurementComplete: complete, measurementStopReason: complete ? nil : .unreadableSubdirectory
                    ))
                    continue
                }
                let path = row[0], name = (path as NSString).lastPathComponent
                guard let dev = UInt64(row[1]), let ino = UInt64(row[2]), let amount = Int64(row[3]) else { throw db.failure }
                let id = FileIdentity(volumeID: dev, fileID: ino)
                if tab == 1 {
                    let seconds = Int(row[5]) ?? 0
                    files.append(LargeFileItem(id: path, name: name, path: path, parentDirectory: (path as NSString).deletingLastPathComponent,
                                               fileExtension: (path as NSString).pathExtension, identity: id, allocatedBytes: amount,
                                               logicalBytes: Int64(row[4]), modifiedAt: seconds == 0 ? nil : Date(timeIntervalSince1970: Double(seconds)),
                                               modifiedStamp: FileModificationStamp(seconds: seconds, nanoseconds: Int(row[6]) ?? 0)))
                } else {
                    let total = Int64(row[6]) ?? amount
                    dirs.append(FileHeavyDirectoryItem(id: path, name: name, path: path, identity: id,
                        directFileBytes: amount, directFileCount: Int(row[4]) ?? 0, subdirectoryCount: Int(row[5]) ?? 0,
                        totalSubtreeBytes: total, directFileRatio: Double(amount) / Double(max(1,total)), modifiedAt: nil))
                }
            }
            let result = SpaceReclaimScanResult(
                reclaimItems: items, largeFiles: files, heavyDirectories: dirs, scannedRootPath: job.root,
                thresholdBytes: job.threshold, visitedEntries: try db.number("SELECT sum(seen) FROM dirs"),
                wasTruncated: job.phase == "scan", skippedDirectoryCount: try db.number("SELECT sum(skipped) FROM dirs"),
                scannedAt: job.stamp)
            return Page(totals: totals, result: result, counts: counts, bytes: bytes, matches: matches, offset: start)
        }
    }

    struct Selection: Sendable {
        var categories: Set<String> = []
        var large: Set<String> = []
        var directories: Set<String> = []
        var count: Int { categories.count + large.count + directories.count }
    }
    struct Plan: Sendable {
        let count: Int
        let bytes: Int64
        let paths: [String]
        let processed: Int
    }

    private func pendingPaths(_ db: ReclaimSQL, offset: Int) throws -> [String] {
        try db.rows("SELECT path FROM plan WHERE status=0 ORDER BY path LIMIT ? OFFSET ?",
                    [String(Self.pageSize), String(offset)]).map { $0[0] }
    }

    func pendingPaths(offset: Int) throws -> [String] {
        try access { try pendingPaths($0, offset: offset) }
    }

    /// 分类选择、统计和本地化搜索使用同一候选集合，按路径游标分块解码。
    private func eachCategory(_ db: ReclaimSQL, visit: (ReclaimCandidateItem, Bool, Int64) throws -> Void) throws {
        var cursor = ""
        while true {
            let rows = try db.rows("""
                SELECT path,payload,incomplete,bytes FROM cats WHERE \(Self.category) AND path>? ORDER BY path LIMIT ?
                """, [cursor, String(Self.pageSize)])
            for row in rows {
                guard let data = Data(base64Encoded: row[1]), let amount = Int64(row[3]) else { throw db.failure }
                let item = try JSONDecoder().decode(ReclaimCandidateItem.self, from: data)
                try visit(item, row[2] == "0", amount)
                cursor = row[0]
            }
            if rows.count < Self.pageSize { return }
        }
    }

    func categoryIDs(_ category: ReclaimCategory?) throws -> [ReclaimCategory: Set<String>] {
        try access { db in
            var ids = [ReclaimCategory: Set<String>]()
            try eachCategory(db) { item, complete, _ in
                if let category {
                    guard item.category == category else { return }
                } else if !complete || item.safety != .safeRecommended { return }
                ids[item.category, default: []].insert(item.id)
            }
            return ids
        }
    }

    private func summary(_ db: ReclaimSQL) throws -> Plan {
        let remaining = try db.number("SELECT count(*) FROM plan WHERE status=0")
        let paths = try pendingPaths(db, offset: 0)
        let amount = try db.number("SELECT sum(b) FROM (SELECT max(size) AS b FROM plan WHERE status=0 GROUP BY device,inode)")
        return Plan(count: remaining, bytes: Int64(amount), paths: paths,
                    processed: try db.number("SELECT count(*) FROM plan WHERE status<>0"))
    }

    /// 清理前冻结跨页选择，路径去重与物理字节去重分别完成。事务提交后才允许弹窗确认。
    func freeze(_ selection: Selection) throws -> Plan {
        try access { db in
            try db.setup()
            guard let active = try job(db), active.phase == "ready" else { throw db.failure }
            try verify(active)
            return try db.transaction {
                try db.exec("DELETE FROM plan")
                let head = "INSERT OR IGNORE INTO plan SELECT f.path,?,f.device,f.inode,f.size,f.logical,f.seconds,f.nanos,"
                for path in selection.categories {
                    try db.run(head + """
                        d.device,d.inode,0 FROM files f LEFT JOIN dirs d ON d.scope=f.scope AND d.depth=0
                        WHERE f.scope=? AND EXISTS(SELECT 1 FROM cats WHERE path=? AND bytes>=1048576)
                        """,[path,path,path])
                }
                for path in selection.directories where !scanner.excludesLargeScan(path) {
                    try db.run(head + """
                        d.device,d.inode,0 FROM files f JOIN dirs d ON d.scope='' AND d.path=f.parent
                        WHERE f.scope='' AND f.parent=? AND d.eligible=1
                        """,[path,path])
                }
                for path in selection.large where !scanner.excludesLargeScan(path) {
                    try db.run(head + "NULL,NULL,0 FROM files f WHERE f.scope='' AND path=? AND size>=?",
                               [path,path,String(active.threshold)])
                }
                let plan = try summary(db)
                if plan.count > 0 { try db.exec("UPDATE job SET phase='confirm'") }
                return plan
            }
        }
    }

    func pending() throws -> Plan {
        try access { db in try summary(db) }
    }

    func discardPlan() throws -> Bool {
        try access { db in
            try db.transaction {
                guard let active = try job(db), ["confirm", "clean"].contains(active.phase) else { throw db.failure }
                try db.exec("DELETE FROM plan; UPDATE job SET phase=CASE WHEN phase='confirm' THEN 'ready' ELSE 'spent' END")
                return active.phase == "clean"
            }
        }
    }

    /// 每次只读一批已冻结记录。进程崩溃后即使个别结果未提交，复核也会拦下已移走或换身的目标。
    func clean(using cleaner: SpaceReclaimCleaner, batchSize: Int = 4096,
               progress: (Int) -> Void) throws -> SpaceReclaimRemovalReport {
        try DatalessPolicyGuard.withMaterializationDisabled {
            try access { db in
                try db.setup()
                guard let active = try job(db), ["clean","confirm"].contains(active.phase) else { throw db.failure }
                try verify(active)
                try db.exec("UPDATE job SET phase='clean'")
                var completed = 0
                while !Task.isCancelled {
                    cleaner.checkpoint()
                    try verify(active)
                    let batch = try db.rows("""
                        SELECT path,owner,device,inode,logical,seconds,nanos,dirDevice,dirInode
                        FROM plan WHERE status=0 ORDER BY path LIMIT ?
                        """, [String(max(1,min(batchSize,4096)))])
                    if batch.isEmpty { break }
                    try db.transaction {
                        for row in batch {
                            cleaner.checkpoint()
                            guard !Task.isCancelled else { break }
                            let moved = autoreleasepool { move(row, cleaner: cleaner) }
                            try db.run("UPDATE plan SET status=? WHERE path=?", [moved ? "1" : "2",row[0]])
                            completed += 1
                            if completed.isMultiple(of: 64) { progress(completed) }
                        }
                    }
                    progress(completed)
                }
                let remaining = try db.number("SELECT count(*) FROM plan WHERE status=0")
                let successful = try db.number("SELECT count(*) FROM plan WHERE status=1")
                let failed = try db.number("SELECT count(*) FROM plan WHERE status=2")
                let amount = try db.number("SELECT sum(b) FROM (SELECT max(size) b FROM plan WHERE status=1 GROUP BY device,inode)")
                if remaining == 0 { try db.exec("UPDATE job SET phase='spent'") }
                let status: SpaceReclaimOutcomeStatus = remaining > 0 && successful == 0 ? .cancelled :
                    remaining > 0 ? .partialSuccess(movedCount: successful, skippedOrFailedCount: failed + remaining) :
                    (failed == 0 ? .succeeded : successful == 0 ? .failed : .partialSuccess(movedCount: successful, skippedOrFailedCount: failed))
                let message = LocalizedMessage(key: "reclaim.index.report", arguments: [String(successful),String(failed),String(remaining)])
                return SpaceReclaimRemovalReport(results: [
                    SpaceReclaimRemovalOutcome(id: active.root, path: active.root, displayNameMessage: .literal(active.root),
                                               bytes: Int64(amount), status: status, message: message)
                ], finishedAt: Date())
            }
        }
    }

    private func move(_ r: [String], cleaner: SpaceReclaimCleaner) -> Bool {
        let path = r[0], owner = r[1]
        guard let device = UInt64(r[2]), let inode = UInt64(r[3]), let length = Int64(r[4]), length >= 0,
              let sec = Int(r[5]), sec > 0, let nano = Int(r[6]), !path.contains("\0"),
              path == cleaner.denylist.normalizePath(path) else { return false }
        if !r[7].isEmpty {
            guard let dev = UInt64(r[7]), let ino = UInt64(r[8]), path.hasPrefix(owner + "/"),
                  case .verified = SafeTrashPathVerifier.verify(path: owner, expectedIdentity: FileIdentity(volumeID: dev, fileID: ino),
                    expectDirectory: true, denylist: cleaner.denylist) else { return false }
        } else if owner != path { return false }
        guard case .verified(let target) = SafeTrashPathVerifier.verify(
            path: path, expectedIdentity: FileIdentity(volumeID: device, fileID: inode), expectDirectory: false,
            denylist: cleaner.denylist, expectedLogicalSize: length,
            expectedModifiedStamp: FileModificationStamp(seconds: sec, nanoseconds: nano),
            requireRegularFileContentEvidence: true
        ), !Task.isCancelled else { return false }
        do {
            _ = try cleaner.trashMover.moveToTrash(at: URL(fileURLWithPath: target.realPath))
            return true
        } catch { return false }
    }
}
