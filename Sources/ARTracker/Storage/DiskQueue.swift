import Foundation
import SQLite3

public struct QueueRecord: Sendable {
    public let id: Int64
    public let item: Item
    public let attempts: Int
}

public final class DiskQueue: @unchecked Sendable {
    public static let defaultHeldWindowMs: Int64 = 60_000
    public static let defaultMaxHeldPerSession: Int = 20

    private let lock = UnfairLock()
    private var db: OpaquePointer?
    private let maxRows: Int = 2000
    private let maxBytes: Int64 = 5 * 1024 * 1024 // 5 MB
    private let heldWindowMs: Int64
    private let maxHeldPerSession: Int
    private let dateProvider: @Sendable () -> Date
    private let openedAtMs: Int64
    public private(set) var droppedOfflineCount: Int = 0

    public init(
        databaseURL: URL? = nil,
        heldWindowMs: Int64 = DiskQueue.defaultHeldWindowMs,
        maxHeldPerSession: Int = DiskQueue.defaultMaxHeldPerSession,
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.heldWindowMs = heldWindowMs
        self.maxHeldPerSession = maxHeldPerSession
        self.dateProvider = dateProvider
        self.openedAtMs = Int64(dateProvider().timeIntervalSince1970 * 1000.0)

        let url: URL
        if let custom = databaseURL {
            url = custom
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = support.appendingPathComponent("id.art.tracker", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent("queue.sqlite")
        }

        openDatabase(at: url.path)
        setupSchema()
    }

    deinit {
        lock.withLock {
            if let db = db {
                sqlite3_close(db)
                self.db = nil
            }
        }
    }

    private func openDatabase(at path: String) {
        var dbPtr: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &dbPtr, flags, nil) == SQLITE_OK {
            self.db = dbPtr
            sqlite3_exec(dbPtr, "PRAGMA journal_mode=WAL;", nil, nil, nil)
            sqlite3_exec(dbPtr, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        } else {
            Log.error("Failed to open SQLite database at \(path)")
        }
    }

    private func setupSchema() {
        let createSQL = """
        CREATE TABLE IF NOT EXISTS pending(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          payload BLOB NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          next_at INTEGER NOT NULL,
          created_at INTEGER NOT NULL,
          held INTEGER NOT NULL DEFAULT 0,
          session_id TEXT,
          created_at_ms INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_pending_next_at ON pending(next_at);
        """
        sqlite3_exec(db, createSQL, nil, nil, nil)

        // Non-destructive migrations for existing databases created before held buffer columns.
        sqlite3_exec(db, "ALTER TABLE pending ADD COLUMN held INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE pending ADD COLUMN session_id TEXT;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE pending ADD COLUMN created_at_ms INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_pending_held_session ON pending(held, session_id);", nil, nil, nil)
    }

    public func enqueue(_ item: Item, held: Bool = false) -> Bool {
        enqueue([item], held: held) > 0
    }

    public func enqueue(_ items: [Item], held: Bool = false) -> Int {
        guard !items.isEmpty else { return 0 }
        return lock.withLock {
            guard let db = db else { return 0 }
            enforceStorageLimitsLocked()

            let sql = "INSERT INTO pending (payload, attempts, next_at, created_at, held, session_id, created_at_ms) VALUES (?, 0, ?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }

            sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
            var inserted = 0
            let nowDate = dateProvider()
            let nowSec = Int64(nowDate.timeIntervalSince1970)
            let nowMs = Int64(nowDate.timeIntervalSince1970 * 1000.0)
            var heldSessionsToTrim: Set<String> = []

            for item in items {
                guard let data = try? JSONEncoder().encode(item) else { continue }
                sqlite3_reset(stmt)
                _ = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
                }
                sqlite3_bind_int64(stmt, 2, nowSec)
                sqlite3_bind_int64(stmt, 3, nowSec)
                sqlite3_bind_int(stmt, 4, held ? 1 : 0)
                if let sid = item.sessionId {
                    sqlite3_bind_text(stmt, 5, sid, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 5)
                }
                sqlite3_bind_int64(stmt, 6, nowMs)

                if sqlite3_step(stmt) == SQLITE_DONE {
                    inserted += 1
                    if held, let sid = item.sessionId {
                        heldSessionsToTrim.insert(sid)
                    }
                }
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)

            for sid in heldSessionsToTrim {
                trimHeldLocked(sessionId: sid)
            }
            return inserted
        }
    }

    public func dequeue(limit: Int) -> [QueueRecord] {
        lock.withLock {
            guard let db = db, limit > 0 else { return [] }
            let now = Int64(dateProvider().timeIntervalSince1970)
            let sql = "SELECT id, payload, attempts FROM pending WHERE held = 0 AND next_at <= ? ORDER BY id ASC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int64(stmt, 1, now)
            sqlite3_bind_int(stmt, 2, Int32(limit))

            var records: [QueueRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                if let blobPtr = sqlite3_column_blob(stmt, 1) {
                    let blobBytes = sqlite3_column_bytes(stmt, 1)
                    let data = Data(bytes: blobPtr, count: Int(blobBytes))
                    let attempts = Int(sqlite3_column_int(stmt, 2))
                    if let item = try? JSONDecoder().decode(Item.self, from: data) {
                        records.append(QueueRecord(id: id, item: item, attempts: attempts))
                    }
                }
            }
            return records
        }
    }

    public func delete(ids: [Int64]) {
        guard !ids.isEmpty else { return }
        lock.withLock {
            guard let db = db else { return }
            let idList = ids.map { String($0) }.joined(separator: ",")
            let sql = "DELETE FROM pending WHERE id IN (\(idList));"
            sqlite3_exec(db, sql, nil, nil, nil)
        }
    }

    public func markFailed(ids: [Int64], backoffSeconds: TimeInterval) {
        guard !ids.isEmpty else { return }
        lock.withLock {
            guard let db = db else { return }
            let nextAt = Int64(dateProvider().timeIntervalSince1970 + backoffSeconds)
            let idList = ids.map { String($0) }.joined(separator: ",")
            let sql = "UPDATE pending SET attempts = attempts + 1, next_at = \(nextAt) WHERE id IN (\(idList));"
            sqlite3_exec(db, sql, nil, nil, nil)
        }
    }

    public func count() -> Int {
        lock.withLock {
            guard let db = db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM pending WHERE held = 0;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int(stmt, 0))
            }
            return 0
        }
    }

    public func purge() {
        lock.withLock {
            guard let db = db else { return }
            sqlite3_exec(db, "DELETE FROM pending; VACUUM;", nil, nil, nil)
        }
    }

    @discardableResult
    public func promoteHeld(sessionId: String) -> Int {
        lock.withLock {
            guard let db = db else { return 0 }
            let sql = "UPDATE pending SET held = 0 WHERE held = 1 AND session_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, sessionId, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    @discardableResult
    public func promoteHeldBefore(_ cutoff: Date) -> Int {
        lock.withLock {
            guard let db = db else { return 0 }
            let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000.0)
            let sql = "UPDATE pending SET held = 0 WHERE held = 1 AND created_at_ms < ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, cutoffMs)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    @discardableResult
    public func dropHeld(sessionId: String) -> Int {
        lock.withLock {
            guard let db = db else { return 0 }
            let sql = "DELETE FROM pending WHERE held = 1 AND session_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, sessionId, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    @discardableResult
    public func dropHeldBefore(_ cutoff: Date) -> Int {
        lock.withLock {
            guard let db = db else { return 0 }
            let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000.0)
            let sql = "DELETE FROM pending WHERE held = 1 AND created_at_ms < ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, cutoffMs)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    private func trimHeldLocked(sessionId: String) {
        guard let db = db else { return }

        // 1. Find newest held timestamp for this session in the current process.
        var maxStmt: OpaquePointer?
        let maxSQL = "SELECT MAX(created_at_ms) FROM pending WHERE held = 1 AND session_id = ? AND created_at_ms >= ?;"
        var newestTs: Int64?
        if sqlite3_prepare_v2(db, maxSQL, -1, &maxStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(maxStmt, 1, sessionId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(maxStmt, 2, openedAtMs)
            if sqlite3_step(maxStmt) == SQLITE_ROW, sqlite3_column_type(maxStmt, 0) != SQLITE_NULL {
                newestTs = sqlite3_column_int64(maxStmt, 0)
            }
            sqlite3_finalize(maxStmt)
        }
        guard let newest = newestTs else { return }

        // 2. Time-based trimming: drop items older than newest - heldWindowMs.
        let cutoffTs = newest - heldWindowMs
        var delTimeStmt: OpaquePointer?
        let delTimeSQL = "DELETE FROM pending WHERE held = 1 AND session_id = ? AND created_at_ms >= ? AND created_at_ms < ?;"
        if sqlite3_prepare_v2(db, delTimeSQL, -1, &delTimeStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delTimeStmt, 1, sessionId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(delTimeStmt, 2, openedAtMs)
            sqlite3_bind_int64(delTimeStmt, 3, cutoffTs)
            _ = sqlite3_step(delTimeStmt)
            sqlite3_finalize(delTimeStmt)
        }

        // 3. Count-based trimming: keep at most maxHeldPerSession newest rows.
        var cntStmt: OpaquePointer?
        let cntSQL = "SELECT COUNT(*) FROM pending WHERE held = 1 AND session_id = ? AND created_at_ms >= ?;"
        var remaining = 0
        if sqlite3_prepare_v2(db, cntSQL, -1, &cntStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(cntStmt, 1, sessionId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(cntStmt, 2, openedAtMs)
            if sqlite3_step(cntStmt) == SQLITE_ROW {
                remaining = Int(sqlite3_column_int(cntStmt, 0))
            }
            sqlite3_finalize(cntStmt)
        }
        if remaining > maxHeldPerSession {
            let excess = remaining - maxHeldPerSession
            var delCntStmt: OpaquePointer?
            let delCntSQL = """
            DELETE FROM pending WHERE id IN (
              SELECT id FROM pending WHERE held = 1 AND session_id = ? AND created_at_ms >= ?
              ORDER BY created_at_ms ASC, id ASC LIMIT ?
            );
            """
            if sqlite3_prepare_v2(db, delCntSQL, -1, &delCntStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(delCntStmt, 1, sessionId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(delCntStmt, 2, openedAtMs)
                sqlite3_bind_int(delCntStmt, 3, Int32(excess))
                _ = sqlite3_step(delCntStmt)
                sqlite3_finalize(delCntStmt)
            }
        }
    }

    private func enforceStorageLimitsLocked() {
        guard let db = db else { return }
        // Check row count limit; evict held (speculative) rows before ready rows.
        var countStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM pending;", -1, &countStmt, nil) == SQLITE_OK {
            if sqlite3_step(countStmt) == SQLITE_ROW {
                let currentCount = Int(sqlite3_column_int(countStmt, 0))
                if currentCount >= maxRows {
                    let toDelete = currentCount - maxRows + 100
                    sqlite3_exec(db, "DELETE FROM pending WHERE id IN (SELECT id FROM pending ORDER BY held DESC, id ASC LIMIT \(toDelete));", nil, nil, nil)
                    droppedOfflineCount += toDelete
                }
            }
            sqlite3_finalize(countStmt)
        }
    }
}
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
