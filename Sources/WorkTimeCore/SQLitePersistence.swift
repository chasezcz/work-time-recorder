import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteStoreError: Error, LocalizedError {
    case openFailed(String)
    case sqlFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let detail): return "无法打开 SQLite 数据库：\(detail)"
        case .sqlFailed(let detail): return "数据库操作失败：\(detail)"
        }
    }
}

/// 支持增量保存的持久化协议：`AppStore` 传入本次改动涉及的日期键集合，数据库只写这些天的行。
public protocol IncrementalStatePersisting: StatePersisting {
    func saveIncremental(_ state: AppState, changedDays: Set<String>, deletedDays: Set<String>, metadataChanged: Bool) throws
    func backupDatabase(label: String) -> URL?
    func flushSnapshot(_ state: AppState)
}

/// 基于原生 SQLite（WAL 模式）的关系型持久化存储。
///
/// - `sessions` 表：一行一段打卡，时间戳存原生 REAL 列（毫秒级扫描，无需逐条 JSON 解码）；
/// - `day_meta` 表：每天的独立目标、是否已提醒；
/// - `meta_kv` 表：设置、节假日缓存、创建时间；
/// - 增量事务写入：只重写调用方传入的变化日期（通常每次打卡只动 1 天 1~2 行，<1ms）；
/// - 自动迁移：首次发现旧版 `state.json` 且无数据库数据时自动迁移，并将旧文件归档备份保留；
/// - 损坏恢复：数据库文件损坏时先改名备份损坏文件，再从在线备份或 JSON 备份恢复。
public final class StateDatabaseStore: IncrementalStatePersisting {
    public let directoryURL: URL
    public let databaseURL: URL
    public let legacyJSONURL: URL
    public private(set) var lastMigrationBackupURL: URL?
    public private(set) var lastRecoveryMessage: String?

    private var db: OpaquePointer?
    private var lastMetaValues: [String: String] = [:]
    private let dateEncoder: ISO8601DateFormatter

    public init(directoryURL: URL? = nil, databaseFileName: String = "worktime.sqlite") {
        let directory = directoryURL ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("WorkTimeRecorder", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("WorkTimeRecorder", isDirectory: true)
        self.directoryURL = directory
        self.databaseURL = directory.appendingPathComponent(databaseFileName)
        self.legacyJSONURL = directory.appendingPathComponent("state.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let enc = ISO8601DateFormatter()
        enc.timeZone = AppTimeZone.beijing
        enc.formatOptions = [.withInternetDateTime]
        self.dateEncoder = enc


        try? openAndPrepare()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - 打开与 Schema

    private func openAndPrepare(allowAutoMigration: Bool = true) throws {
        if db != nil { return }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw SQLiteStoreError.openFailed(msg)
        }
        db = opened
        try exec("PRAGMA journal_mode = WAL;")
        try exec("PRAGMA synchronous = NORMAL;")
        try exec("PRAGMA busy_timeout = 5000;")
        try createSchema()

        let hasSessions = try scalarInt("SELECT COUNT(*) FROM sessions;") > 0
        let hasDayMeta = try scalarInt("SELECT COUNT(*) FROM day_meta;") > 0
        let hasMeta = try scalarInt("SELECT COUNT(*) FROM meta_kv;") > 0
        if allowAutoMigration && !hasSessions && !hasDayMeta && !hasMeta {
            if FileManager.default.fileExists(atPath: legacyJSONURL.path) {
                let legacy = StateFileStore(directoryURL: directoryURL).load()
                let stamp = AppCalendar.formatter("yyyyMMdd-HHmmss").string(from: Date())
                let backupURL = directoryURL.appendingPathComponent("state-legacy-backup-\(stamp).json")
                try? FileManager.default.copyItem(at: legacyJSONURL, to: backupURL)
                lastMigrationBackupURL = backupURL
                try save(legacy)
                let archived = directoryURL.appendingPathComponent("state-legacy-archived-\(stamp).json")
                try? FileManager.default.moveItem(at: legacyJSONURL, to: archived)
                lastMetaValues.removeAll()
            }
        }
    }

    private func createSchema() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            day_key TEXT NOT NULL,
            start REAL NOT NULL,
            end REAL,
            start_source TEXT NOT NULL,
            end_source TEXT,
            updated_at REAL NOT NULL
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_sessions_day ON sessions(day_key);")
        try exec("CREATE INDEX IF NOT EXISTS idx_sessions_start ON sessions(start);")

        try exec("""
        CREATE TABLE IF NOT EXISTS day_meta (
            day_key TEXT PRIMARY KEY,
            target_override REAL,
            target_notified INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL
        );
        """)

        try exec("""
        CREATE TABLE IF NOT EXISTS meta_kv (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
    }

    // MARK: - Load

    public func load() -> AppState {
        do {
            if db == nil { try openAndPrepare() }
            return try readAll()
        } catch {
            NSLog("[WorkTimeRecorder] SQLite 读取异常：%@", String(describing: error))
            return recoverFromCorruption()
        }
    }

    private func readAll() throws -> AppState {
        var state = AppState()
        // meta_kv
        let metaStmt = try prepare("SELECT key, value FROM meta_kv;")
        while sqlite3_step(metaStmt) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(metaStmt, 0))
            let val = String(cString: sqlite3_column_text(metaStmt, 1))
            lastMetaValues[key] = val
            // 用预配置的 JSONDecoder 解码 meta（仅 3 个 key，极快）
            if let data = val.data(using: .utf8) {
                if key == "settings", var s = try? JSONDecoder.sqliteDecoder.decode(Settings.self, from: data) {
                    s.normalize()
                    state.settings = s
                } else if key == "holidays", let h = try? JSONDecoder.sqliteDecoder.decode([String: [HolidayDay]].self, from: data) {
                    state.holidays = h
                } else if key == "lastHolidayRefresh", let r = try? JSONDecoder.sqliteDecoder.decode([String: Date].self, from: data) {
                    state.lastHolidayRefresh = r
                } else if key == "createdAt", let num = Double(val) {
                    state.createdAt = Date(timeIntervalSince1970: num)
                }
            }
        }
        sqlite3_finalize(metaStmt)

        // sessions（原生 REAL 时间戳直接构造 Date，不走 JSON）
        var days: [String: WorkDay] = [:]
        let sessionStmt = try prepare("SELECT day_key, id, start, end, start_source, end_source FROM sessions ORDER BY start ASC;")
        while sqlite3_step(sessionStmt) == SQLITE_ROW {
            let dayKey = String(cString: sqlite3_column_text(sessionStmt, 0))
            let uuid = UUID(uuidString: String(cString: sqlite3_column_text(sessionStmt, 1))) ?? UUID()
            let start = Date(timeIntervalSince1970: sqlite3_column_double(sessionStmt, 2))
            let end: Date? = sqlite3_column_type(sessionStmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(sessionStmt, 3))
            let startSourceRaw = String(cString: sqlite3_column_text(sessionStmt, 4))
            let endSourceRaw = sqlite3_column_type(sessionStmt, 5) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(sessionStmt, 5))

            let startSource = ClockSource(rawValue: startSourceRaw) ?? .manual
            let endSource = endSourceRaw.flatMap { ClockSource(rawValue: $0) }
            var day = days[dayKey] ?? WorkDay(dateKey: dayKey)
            day.sessions.append(WorkSession(id: uuid, start: start, end: end, startSource: startSource, endSource: endSource))
            days[dayKey] = day
        }
        sqlite3_finalize(sessionStmt)

        // day_meta（覆盖目标 / 提醒标记）
        let dmStmt = try prepare("SELECT day_key, target_override, target_notified FROM day_meta;")
        while sqlite3_step(dmStmt) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(dmStmt, 0))
            let override: TimeInterval? = sqlite3_column_type(dmStmt, 1) == SQLITE_NULL ? nil : sqlite3_column_double(dmStmt, 1)
            let notified = sqlite3_column_int(dmStmt, 2) != 0
            var day = days[key] ?? WorkDay(dateKey: key)
            day.targetSecondsOverride = override
            day.targetNotified = notified
            days[key] = day
        }
        sqlite3_finalize(dmStmt)

        state.ledger = WorkTimeLedger(days: days)
        return state
    }

    // MARK: - Save（增量按天写入）

    public func save(_ state: AppState) throws {
        if db == nil { try openAndPrepare(allowAutoMigration: false) }
        // 全量写入放在同一个事务里完成（清空旧行 + 写入新行原子提交）
        let allKeys = Set(state.ledger.orderedDayKeys)
        let allExisting = try fetchAllDayKeys()
        let removed = allExisting.subtracting(allKeys)
        try saveIncremental(
            state,
            changedDays: allKeys,
            deletedDays: removed,
            metadataChanged: true
        )
    }

    private func fetchAllDayKeys() throws -> Set<String> {
        let stmt = try prepare("SELECT day_key FROM day_meta UNION SELECT day_key FROM sessions;")
        defer { sqlite3_finalize(stmt) }
        var result: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return result
    }

    public func saveIncremental(
        _ state: AppState,
        changedDays: Set<String>,
        deletedDays: Set<String>,
        metadataChanged: Bool
    ) throws {
        if db == nil { try openAndPrepare() }

        var metaUpserts: [(String, String)] = []
        if metadataChanged || lastMetaValues.isEmpty {
            let enc = JSONEncoder.sqliteEncoder
            if let d = try? enc.encode(state.settings), let t = String(data: d, encoding: .utf8), lastMetaValues["settings"] != t {
                metaUpserts.append(("settings", t))
            }
            if let d = try? enc.encode(state.holidays), let t = String(data: d, encoding: .utf8), lastMetaValues["holidays"] != t {
                metaUpserts.append(("holidays", t))
            }
            if let d = try? enc.encode(state.lastHolidayRefresh), let t = String(data: d, encoding: .utf8), lastMetaValues["lastHolidayRefresh"] != t {
                metaUpserts.append(("lastHolidayRefresh", t))
            }
            let created = String(state.createdAt.timeIntervalSince1970)
            if lastMetaValues["createdAt"] != created {
                metaUpserts.append(("createdAt", created))
            }
        }

        let effectiveDeleted = deletedDays.subtracting(changedDays)
        guard metadataChanged || !changedDays.isEmpty || !effectiveDeleted.isEmpty || !metaUpserts.isEmpty else {
            return
        }

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            if !metaUpserts.isEmpty {
                let stmt = try prepare("INSERT OR REPLACE INTO meta_kv (key, value) VALUES (?, ?);")
                for (key, value) in metaUpserts {
                    sqlite3_reset(stmt)
                    sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, value, -1, SQLITE_TRANSIENT)
                    try stepDone(stmt)
                }
                sqlite3_finalize(stmt)
            }

            if !changedDays.isEmpty {
                let delSessions = try prepare("DELETE FROM sessions WHERE day_key = ?;")
                let insSession = try prepare("INSERT OR REPLACE INTO sessions (id, day_key, start, end, start_source, end_source, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?);")
                let delDayMeta = try prepare("DELETE FROM day_meta WHERE day_key = ?;")
                let insDayMeta = try prepare("INSERT OR REPLACE INTO day_meta (day_key, target_override, target_notified, updated_at) VALUES (?, ?, ?, ?);")
                defer {
                    sqlite3_finalize(delSessions)
                    sqlite3_finalize(insSession)
                    sqlite3_finalize(delDayMeta)
                    sqlite3_finalize(insDayMeta)
                }

                let now = Date().timeIntervalSince1970
                for key in changedDays.sorted() {
                    sqlite3_reset(delSessions)
                    sqlite3_bind_text(delSessions, 1, key, -1, SQLITE_TRANSIENT)
                    try stepDone(delSessions)

                    sqlite3_reset(delDayMeta)
                    sqlite3_bind_text(delDayMeta, 1, key, -1, SQLITE_TRANSIENT)
                    try stepDone(delDayMeta)

                    guard let day = state.ledger.days[key] else { continue }
                    for session in day.sessions {
                        sqlite3_reset(insSession)
                        sqlite3_bind_text(insSession, 1, session.id.uuidString, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(insSession, 2, key, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_double(insSession, 3, session.start.timeIntervalSince1970)
                        if let end = session.end {
                            sqlite3_bind_double(insSession, 4, end.timeIntervalSince1970)
                        } else {
                            sqlite3_bind_null(insSession, 4)
                        }
                        sqlite3_bind_text(insSession, 5, session.startSource.rawValue, -1, SQLITE_TRANSIENT)
                        if let es = session.endSource {
                            sqlite3_bind_text(insSession, 6, es.rawValue, -1, SQLITE_TRANSIENT)
                        } else {
                            sqlite3_bind_null(insSession, 6)
                        }
                        sqlite3_bind_double(insSession, 7, now)
                        try stepDone(insSession)
                    }

                    sqlite3_reset(insDayMeta)
                    sqlite3_bind_text(insDayMeta, 1, key, -1, SQLITE_TRANSIENT)
                    if let override = day.targetSecondsOverride {
                        sqlite3_bind_double(insDayMeta, 2, override)
                    } else {
                        sqlite3_bind_null(insDayMeta, 2)
                    }
                    sqlite3_bind_int(insDayMeta, 3, day.targetNotified ? 1 : 0)
                    sqlite3_bind_double(insDayMeta, 4, now)
                    try stepDone(insDayMeta)
                }
            }

            if !effectiveDeleted.isEmpty {
                let delS = try prepare("DELETE FROM sessions WHERE day_key = ?;")
                let delM = try prepare("DELETE FROM day_meta WHERE day_key = ?;")
                defer { sqlite3_finalize(delS); sqlite3_finalize(delM) }
                for key in effectiveDeleted {
                    sqlite3_reset(delS)
                    sqlite3_bind_text(delS, 1, key, -1, SQLITE_TRANSIENT)
                    try stepDone(delS)
                    sqlite3_reset(delM)
                    sqlite3_bind_text(delM, 1, key, -1, SQLITE_TRANSIENT)
                    try stepDone(delM)
                }
            }

            try exec("COMMIT;")
            for (k, v) in metaUpserts { lastMetaValues[k] = v }
        } catch {
            _ = try? exec("ROLLBACK;")
            throw error
        }
    }

    public func flushSnapshot(_ state: AppState) {
        // 写一份紧凑 JSON 供外部查看（在退出或手动导出备份时调用，不在日常心跳写入路径里）
        do {
            let encoder = JSONEncoder()
            let formatter = dateEncoder
            encoder.dateEncodingStrategy = .custom { date, container in
                var single = container.singleValueContainer()
                try single.encode(formatter.string(from: date))
            }
            let data = try encoder.encode(state)
            let url = directoryURL.appendingPathComponent("state.snapshot.json")
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("[WorkTimeRecorder] 快照导出失败（不影响数据库）：%@", String(describing: error))
        }
    }

    // MARK: - 备份与恢复

    public func backupDatabase(label: String) -> URL? {
        _ = try? exec("PRAGMA wal_checkpoint(FULL);")
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return nil }
        let stamp = AppCalendar.formatter("yyyyMMdd-HHmmss").string(from: Date())
        let safeLabel = label.replacingOccurrences(of: " ", with: "-")
        let backupURL = directoryURL.appendingPathComponent("worktime-backup-\(safeLabel)-\(stamp).sqlite")
        var destDB: OpaquePointer?
        guard sqlite3_open(backupURL.path, &destDB) == SQLITE_OK, let dest = destDB, let source = db else {
            if let destDB { sqlite3_close(destDB) }
            return nil
        }
        defer { sqlite3_close(dest) }
        guard let backup = sqlite3_backup_init(dest, "main", source, "main") else { return nil }
        sqlite3_backup_step(backup, -1)
        sqlite3_backup_finish(backup)
        // 把备份文件转为非 WAL 单文件模式，便于独立拷贝保存或直接用只读连接恢复
        sqlite3_exec(dest, "PRAGMA journal_mode = DELETE;", nil, nil, nil)
        return backupURL
    }

    private func recoverFromCorruption() -> AppState {
        if let handle = db {
            sqlite3_close(handle)
            db = nil
        }
        lastMetaValues.removeAll()
        if FileManager.default.fileExists(atPath: databaseURL.path) {
            let stamp = AppCalendar.formatter("yyyyMMdd-HHmmss").string(from: Date())
            let corruptURL = directoryURL.appendingPathComponent("worktime-corrupt-\(stamp).sqlite")
            try? FileManager.default.moveItem(at: databaseURL, to: corruptURL)
            try? FileManager.default.removeItem(atPath: databaseURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: databaseURL.path + "-shm")
            lastRecoveryMessage = "SQLite 数据库异常，原文件已备份为 \(corruptURL.lastPathComponent)"
        }

        let files = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? []
        // 优先从 worktime-backup-*.sqlite 恢复
        for name in files.filter({ $0.hasPrefix("worktime-backup-") && $0.hasSuffix(".sqlite") }).sorted().reversed() {
            let url = directoryURL.appendingPathComponent(name)
            if let recovered = readStandaloneDatabase(at: url) {
                try? openAndPrepare(allowAutoMigration: false)
                try? save(recovered)
                lastRecoveryMessage = "已从数据库备份 \(name) 恢复数据"
                return recovered
            }
        }

        // 其次从 legacy JSON（state-legacy-backup-*.json / state.json）恢复
        if FileManager.default.fileExists(atPath: legacyJSONURL.path) {
            let legacy = StateFileStore(directoryURL: directoryURL).load()
            try? openAndPrepare(allowAutoMigration: false)
            try? save(legacy)
            lastRecoveryMessage = "已从旧版 state.json 恢复数据"
            return legacy
        }

        let legacyBackups = files.filter { $0.hasPrefix("state-legacy-backup-") || $0.hasPrefix("state-backup-") }.sorted().reversed()
        for name in legacyBackups {
            let url = directoryURL.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder.sqliteDecoder.decode(AppState.self, from: data) {
                try? openAndPrepare(allowAutoMigration: false)
                try? save(decoded)
                lastRecoveryMessage = "已从 JSON 备份 \(name) 恢复数据"
                return decoded
            }
        }

        try? openAndPrepare()
        return AppState()
    }

    private func readStandaloneDatabase(at url: URL) -> AppState? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)
        var state = AppState()
        var metaStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT key, value FROM meta_kv;", -1, &metaStmt, nil) == SQLITE_OK else {
            sqlite3_finalize(metaStmt)
            return nil
        }
        while sqlite3_step(metaStmt) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(metaStmt, 0))
            let value = String(cString: sqlite3_column_text(metaStmt, 1))
            if let data = value.data(using: .utf8) {
                if key == "settings", var s = try? JSONDecoder.sqliteDecoder.decode(Settings.self, from: data) {
                    s.normalize()
                    state.settings = s
                } else if key == "holidays", let h = try? JSONDecoder.sqliteDecoder.decode([String: [HolidayDay]].self, from: data) {
                    state.holidays = h
                } else if key == "lastHolidayRefresh", let r = try? JSONDecoder.sqliteDecoder.decode([String: Date].self, from: data) {
                    state.lastHolidayRefresh = r
                } else if key == "createdAt", let num = Double(value) {
                    state.createdAt = Date(timeIntervalSince1970: num)
                }
            }
        }
        sqlite3_finalize(metaStmt)

        var sessionStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT day_key, id, start, end, start_source, end_source FROM sessions;", -1, &sessionStmt, nil) == SQLITE_OK else {
            sqlite3_finalize(sessionStmt)
            return nil
        }
        var days: [String: WorkDay] = [:]
        while sqlite3_step(sessionStmt) == SQLITE_ROW {
            let dayKey = String(cString: sqlite3_column_text(sessionStmt, 0))
            let uuid = UUID(uuidString: String(cString: sqlite3_column_text(sessionStmt, 1))) ?? UUID()
            let start = Date(timeIntervalSince1970: sqlite3_column_double(sessionStmt, 2))
            let end: Date? = sqlite3_column_type(sessionStmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(sessionStmt, 3))
            let sSrc = ClockSource(rawValue: String(cString: sqlite3_column_text(sessionStmt, 4))) ?? .manual
            let eSrc = sqlite3_column_type(sessionStmt, 5) == SQLITE_NULL ? nil : ClockSource(rawValue: String(cString: sqlite3_column_text(sessionStmt, 5)))
            var day = days[dayKey] ?? WorkDay(dateKey: dayKey)
            day.sessions.append(WorkSession(id: uuid, start: start, end: end, startSource: sSrc, endSource: eSrc))
            days[dayKey] = day
        }
        sqlite3_finalize(sessionStmt)

        var dmStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT day_key, target_override, target_notified FROM day_meta;", -1, &dmStmt, nil) == SQLITE_OK {
            while sqlite3_step(dmStmt) == SQLITE_ROW {
                let key = String(cString: sqlite3_column_text(dmStmt, 0))
                let override: TimeInterval? = sqlite3_column_type(dmStmt, 1) == SQLITE_NULL ? nil : sqlite3_column_double(dmStmt, 1)
                let notified = sqlite3_column_int(dmStmt, 2) != 0
                var day = days[key] ?? WorkDay(dateKey: key)
                day.targetSecondsOverride = override
                day.targetNotified = notified
                days[key] = day
            }
        }
        sqlite3_finalize(dmStmt)

        state.ledger = WorkTimeLedger(days: days)
        return state
    }

    // MARK: - SQL helpers

    @discardableResult
    private func exec(_ sql: String) throws -> Bool {
        guard let db else { throw SQLiteStoreError.openFailed("数据库未打开") }
        var err: UnsafeMutablePointer<Int8>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(err)
            throw SQLiteStoreError.sqlFailed(msg)
        }
        return true
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw SQLiteStoreError.openFailed("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.sqlFailed("prepare 失败：\(String(cString: sqlite3_errmsg(db)))")
        }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "step failed"
            throw SQLiteStoreError.sqlFailed(msg)
        }
    }

    private func scalarInt(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    public var databaseFileURL: URL { databaseURL }
}

private extension JSONEncoder {
    static var sqliteEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        encoder.dateEncodingStrategy = .custom { date, container in
            var single = container.singleValueContainer()
            try single.encode(iso.string(from: date))
        }
        return encoder
    }
}

extension JSONDecoder {
    static var sqliteDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let std = ISO8601DateFormatter()
        std.formatOptions = [.withInternetDateTime]
        decoder.dateDecodingStrategy = .custom { container in
            let single = try container.singleValueContainer()
            let text = try single.decode(String.self)
            if let d = frac.date(from: text) ?? std.date(from: text) { return d }
            throw DecodingError.dataCorruptedError(in: single, debugDescription: "无法解析时间戳 \(text)")
        }
        return decoder
    }
}
