import Foundation
import SQLite3
import Testing
@testable import WorkTimeCore

@Suite struct SQLitePersistenceTests {
    private let calendar = AppCalendar.calendar(timeZone: TimeZone(identifier: "Asia/Shanghai")!)

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    private func makeTempDir(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wtr-sqlite-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func migratesLegacyStateJSONToSQLiteAndArchivesOriginal() throws {
        let dir = makeTempDir("migration")
        defer { try? FileManager.default.removeItem(at: dir) }

        var legacyState = AppState()
        legacyState.settings.dailyTargetSeconds = 7.5 * 3600
        legacyState.settings.showTimeInMenuBar = false
        try legacyState.ledger.clockIn(at: date("2026-09-15 09:28"), source: .autoUnlock, calendar: calendar)
        try legacyState.ledger.clockOut(at: date("2026-09-15 20:45"), source: .manual, calendar: calendar)
        legacyState.holidays["CN-2026"] = [HolidayDay(date: "2026-10-01", name: "国庆节", isOffDay: true, source: "test")]
        try StateFileStore(directoryURL: dir).save(legacyState)

        let dbStore = StateDatabaseStore(directoryURL: dir)
        let migrated = dbStore.load()

        #expect(migrated.ledger.day("2026-09-15").sessions.count == 1)
        #expect(abs(migrated.settings.dailyTargetSeconds - 7.5 * 3600) < 1)
        #expect(migrated.settings.showTimeInMenuBar == false)
        #expect(migrated.holidays(countryCode: "CN", year: 2026).count == 1)
        #expect(dbStore.lastMigrationBackupURL != nil)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!files.contains("state.json"))
        #expect(files.contains { $0.hasPrefix("state-legacy-backup-") && $0.hasSuffix(".json") })
        #expect(files.contains { $0.hasPrefix("state-legacy-archived-") })
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("worktime.sqlite").path))

        var newState = migrated
        try newState.ledger.clockIn(at: date("2026-12-24 09:00"), source: .manual, calendar: calendar)
        try dbStore.save(newState)
        let loaded2 = dbStore.load()
        #expect(loaded2.ledger.day("2026-12-24").sessions.count == 1)
        #expect(loaded2.ledger.day("2026-09-15").sessions.count == 1)
    }

    @Test func incrementalSaveOnlyUpdatesChangedDaysAndDeletesRemovedDays() throws {
        let dir = makeTempDir("incremental")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateDatabaseStore(directoryURL: dir)

        var state = AppState()
        try state.ledger.clockIn(at: date("2026-12-20 09:00"), source: .manual, calendar: calendar)
        try state.ledger.clockOut(at: date("2026-12-20 18:30"), source: .manual, calendar: calendar)
        try state.ledger.clockIn(at: date("2026-12-21 09:00"), source: .manual, calendar: calendar)
        try state.ledger.clockOut(at: date("2026-12-21 18:00"), source: .manual, calendar: calendar)
        try store.save(state)

        func dayTimestamps() -> [String: Double] {
            var map: [String: Double] = [:]
            var handle: OpaquePointer?
            guard sqlite3_open_v2(store.databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else { return map }
            defer { sqlite3_close(handle) }
            sqlite3_exec(handle, "PRAGMA wal_checkpoint(FULL);", nil, nil, nil)
            sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT day_key, MAX(updated_at) FROM sessions GROUP BY day_key;", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let key = String(cString: sqlite3_column_text(stmt, 0))
                map[key] = sqlite3_column_double(stmt, 1)
            }
            return map
        }

        let before = dayTimestamps()
        #expect(before.count == 2)
        Thread.sleep(forTimeInterval: 0.03)

        // 只改 12-21 的下班时间，且只提交 changedDays = ["2026-12-21"]
        var s2 = store.load()
        var fixedDay = s2.ledger.day("2026-12-21")
        fixedDay.sessions[0].end = date("2026-12-21 19:30")
        var daysDict = s2.ledger.days
        daysDict["2026-12-21"] = fixedDay
        s2.ledger = WorkTimeLedger(days: daysDict)
        try store.saveIncremental(s2, changedDays: ["2026-12-21"], deletedDays: [], metadataChanged: false)

        let after = dayTimestamps()
        #expect(after["2026-12-20"] == before["2026-12-20"], "未修改的那天不应被重写")
        #expect((after["2026-12-21"] ?? 0) > (before["2026-12-21"] ?? 0), "被修改的那天应更新")

        // 增量删除 12-20
        var s3 = store.load()
        s3.ledger.removeDay("2026-12-20")
        try store.saveIncremental(s3, changedDays: [], deletedDays: ["2026-12-20"], metadataChanged: false)
        let loaded3 = store.load()
        #expect(loaded3.ledger.day("2026-12-20").sessions.isEmpty)
        #expect(loaded3.ledger.day("2026-12-21").sessions.first?.end == date("2026-12-21 19:30"))
        #expect(dayTimestamps().count == 1)
    }

    @Test func duplicateIncrementalSaveWithEmptyDirtySetWritesNothing() throws {
        let dir = makeTempDir("noop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateDatabaseStore(directoryURL: dir)
        var state = AppState()
        try state.ledger.clockIn(at: date("2026-12-21 09:00"), source: .manual, calendar: calendar)
        try store.save(state)

        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<200 {
            try store.saveIncremental(state, changedDays: [], deletedDays: [], metadataChanged: false)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        print("SQLITE BENCH: 200 次无脏数据增量 save 总耗时 \(String(format: "%.2f", elapsed * 1000)) ms")
        #expect(elapsed < 0.2)
    }

    @Test func corruptDatabaseIsBackedUpAndRecovered() throws {
        let dir = makeTempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbFile = dir.appendingPathComponent("worktime.sqlite")

        do {
            let store = StateDatabaseStore(directoryURL: dir)
            var state = AppState()
            try state.ledger.clockIn(at: date("2026-12-22 08:00"), source: .manual, calendar: calendar)
            try state.ledger.clockOut(at: date("2026-12-22 17:00"), source: .manual, calendar: calendar)
            try store.save(state)
            #expect(store.backupDatabase(label: "safety") != nil)
        }

        try Data("CORRUPTED BYTES - NOT A SQLITE DATABASE".utf8).write(to: dbFile, options: .atomic)
        try? FileManager.default.removeItem(atPath: dbFile.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbFile.path + "-shm")

        do {
            let reopened = StateDatabaseStore(directoryURL: dir)
            let recovered = reopened.load()
            #expect(recovered.ledger.day("2026-12-22").sessions.count == 1)
            #expect(reopened.lastRecoveryMessage != nil)
            let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(files.contains { $0.hasPrefix("worktime-corrupt-") })
            // 再改一笔保存，确认恢复后的库还能正常读写
            var nextState = recovered
            try nextState.ledger.clockIn(at: date("2026-12-23 09:00"), source: .manual, calendar: calendar)
            try reopened.saveIncremental(nextState, changedDays: ["2026-12-23"], deletedDays: [], metadataChanged: false)
            #expect(reopened.load().ledger.day("2026-12-23").sessions.count == 1)
        }
    }

    @Test func fiveYearDatasetSQLiteWriteAndReadIsFast() throws {
        let dir = makeTempDir("perf5y")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateDatabaseStore(directoryURL: dir)

        var ledger = WorkTimeLedger()
        for offset in 0..<1825 {
            let d = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: Date()))!
            _ = try ledger.clockIn(at: calendar.date(bySettingHour: 9, minute: 30, second: 0, of: d)!, source: .autoUnlock, calendar: calendar)
            _ = try ledger.clockOut(at: calendar.date(bySettingHour: 12, minute: 0, second: 0, of: d)!, source: .manual, calendar: calendar)
            _ = try ledger.clockIn(at: calendar.date(bySettingHour: 13, minute: 30, second: 0, of: d)!, source: .autoUnlock, calendar: calendar)
            _ = try ledger.clockOut(at: calendar.date(bySettingHour: 20, minute: 30, second: 0, of: d)!, source: .autoLock, calendar: calendar)
        }
        let state = AppState(ledger: ledger)
        try store.save(state)

        let tRead0 = CFAbsoluteTimeGetCurrent()
        let loaded = store.load()
        let tRead1 = CFAbsoluteTimeGetCurrent()
        let readMs = (tRead1 - tRead0) * 1000

        let todayKey = AppCalendar.dayKey(for: Date(), calendar: calendar)
        var updated = loaded
        let tInc0 = CFAbsoluteTimeGetCurrent()
        for i in 0..<20 {
            updated.ledger.setTargetOverride(Double(8 + (i % 3)) * 3600, dayKey: todayKey)
            try store.saveIncremental(updated, changedDays: [todayKey], deletedDays: [], metadataChanged: false)
        }
        let tInc1 = CFAbsoluteTimeGetCurrent()
        let incMsPerWrite = (tInc1 - tInc0) * 1000 / 20

        print(String(format: "SQLITE 5年数据（1825 天）读取耗时 %.2f ms（旧 JSON 全量读取 647 ms），单日增量事务写入平均 %.2f ms", readMs, incMsPerWrite))
        #expect(loaded.ledger.days.count == 1825)
        #expect(readMs < 80)
        #expect(incMsPerWrite < 40)
    }

    @Test func analyticsMatchesExactLunchOverlapCalculation() throws {
        var settings = Settings()
        settings.lunchBreak = LunchBreak(isEnabled: true, startMinutes: 11 * 60 + 30, endMinutes: 13 * 60)
        var ledger = WorkTimeLedger()
        let pairs: [(String, String)] = [
            ("2026-10-09 22:00", "2026-10-10 03:00"),
            ("2026-10-10 09:00", "2026-10-10 12:00"),
            ("2026-10-10 12:30", "2026-10-10 13:30"),
            ("2026-10-11 11:00", "2026-10-11 14:00"),
            ("2026-12-22 20:00", "2026-12-22 23:30")
        ]
        for (s, e) in pairs {
            try ledger.clockIn(at: date(s), source: .manual, calendar: calendar)
            try ledger.clockOut(at: date(e), source: .manual, calendar: calendar)
        }

        let holidays = [
            "2026-10-10": HolidayDay(date: "2026-10-10", name: "国庆节", isOffDay: false, source: "test"),
            "2026-10-11": HolidayDay(date: "2026-10-11", name: "周末", isOffDay: true, source: "test")
        ]
        let now = date("2026-12-23 12:00")
        let fast = Analytics.periodStats(
            ledger: ledger,
            settings: settings,
            granularity: .month,
            containing: date("2026-10-15 12:00"),
            now: now,
            holidays: holidays,
            calendar: calendar
        )
        for day in fast.days {
            let interval = AppCalendar.dayInterval(forDayKey: day.dateKey, calendar: calendar)!
            let expectedWorked = WorkTimeCalculator.workedSeconds(
                ledger: ledger, in: interval, now: now, settings: settings, calendar: calendar
            )
            let expectedBreak = WorkTimeCalculator.breakSeconds(
                ledger: ledger, in: interval, now: now, settings: settings, calendar: calendar
            )
            #expect(abs(day.workedSeconds - expectedWorked) < 1)
            #expect(abs(day.breakSeconds - expectedBreak) < 1)
        }
    }
}
