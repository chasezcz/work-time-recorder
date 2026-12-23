import Foundation
import Testing
@testable import WorkTimeCore

@Suite struct ScenarioReliabilityTests {
    private let calendar = AppCalendar.calendar(timeZone: TimeZone(identifier: "Asia/Shanghai")!)

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    // MARK: - 跨天收口

    @Test func crossDayClosesAtItsOwnNextMidnightEvenAfterMultipleDays() throws {
        var ledger = WorkTimeLedger()
        // 还原真实脏数据场景：周六 21:58 上班，机器周末没运行，周一 09:26 才打开应用
        try ledger.clockIn(at: date("2026-10-24 21:58"), source: .autoUnlock, calendar: calendar)

        let closed = ledger.closeCrossDayActiveSession(at: date("2026-10-26 09:26"), calendar: calendar)

        #expect(closed == "2026-10-24")
        let session = ledger.day("2026-10-24").sessions[0]
        #expect(session.end == date("2026-10-25 00:00"))
        #expect(abs(session.duration(until: date("2026-10-26 09:26")) - (2 * 3600 + 2 * 60)) < 1)
        #expect(ledger.day("2026-10-25").sessions.isEmpty)
        #expect(!ledger.isWorking)
    }

    // MARK: - 长时间离席按锁屏时间补下班

    @Test func earlyLeaveLockAwayClosesAtLockTimeNotUnlockTime() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-15 09:00"), source: .autoUnlock, calendar: calendar)
        // 18:10 锁屏离开（未满 8h 净工时），23:30 回来解锁：应记为 18:10 下班，而不是 23:30
        let outcome = AutoClockPolicy.lockAwayClockOut(
            lockStartedAt: date("2026-12-15 18:10"),
            unlockedAt: date("2026-12-15 23:30"),
            ledger: ledger,
            settings: Settings(),
            calendar: calendar
        )

        #expect(outcome?.end == date("2026-12-15 18:10"))
        #expect(outcome?.source == .autoLockAway)

        try ledger.clockOut(at: outcome!.end, source: outcome!.source, calendar: calendar)
        let net = WorkTimeCalculator.workedSeconds(
            ledger: ledger,
            dayKey: "2026-12-15",
            now: date("2026-12-15 23:30"),
            settings: Settings(),
            calendar: calendar
        )
        #expect(abs(net - (7 * 3600 + 40 * 60)) < 1) // 09:00–18:10 毛 9h10m − 1.5h 午休 = 7h40m
    }

    @Test func shortLunchLockDoesNotBreakSession() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-15 09:00"), source: .autoUnlock, calendar: calendar)
        let outcome = AutoClockPolicy.lockAwayClockOut(
            lockStartedAt: date("2026-12-15 12:10"),
            unlockedAt: date("2026-12-15 13:20"), // 离席 70 分钟 < 默认 120 分钟
            ledger: ledger,
            settings: Settings(),
            calendar: calendar
        )
        #expect(outcome == nil)
        #expect(ledger.isWorking)
    }

    @Test func lockAwayAtMidnightBoundaryUsesLockTimeBeforeMidnight() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-18 09:33"), source: .autoUnlock, calendar: calendar)
        let outcome = AutoClockPolicy.lockAwayClockOut(
            lockStartedAt: date("2026-12-18 20:15"),
            unlockedAt: date("2026-12-19 00:30"), // 离席 4h15m 且跨午夜
            ledger: ledger,
            settings: Settings(),
            calendar: calendar
        )
        #expect(outcome?.end == date("2026-12-18 20:15"))
    }

    @Test func lockWhenTargetReachedUsesAutoLockSource() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-15 08:00"), source: .autoUnlock, calendar: calendar)
        // 08:00 → 19:00 毛 11h 扣 1.5h = 9.5h 已达标，离席仅 50 分钟也按达标锁屏下班
        let outcome = AutoClockPolicy.lockAwayClockOut(
            lockStartedAt: date("2026-12-15 19:00"),
            unlockedAt: date("2026-12-15 19:50"),
            ledger: ledger,
            settings: Settings(),
            calendar: calendar
        )
        #expect(outcome?.end == date("2026-12-15 19:00"))
        #expect(outcome?.source == .autoLock)
    }

    @Test func lockAwayDisabledOnlyClosesWhenTargetReached() throws {
        var settings = Settings()
        settings.lockAwayClockOutEnabled = false
        settings.automaticClockOutEnabled = false
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-15 09:00"), source: .manual, calendar: calendar)
        let outcome = AutoClockPolicy.lockAwayClockOut(
            lockStartedAt: date("2026-12-15 18:00"),
            unlockedAt: date("2026-12-16 10:00"),
            ledger: ledger,
            settings: settings,
            calendar: calendar
        )
        #expect(outcome == nil)
    }

    // MARK: - 休息日与工作/非工作日自动上班

    @Test func weekendDoesNotAutoClockInByDefaultButMakeupDayDoes() throws {
        let settings = Settings()
        let saturday = date("2026-10-24 10:00") // 普通周六
        #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: WorkTimeLedger(), now: saturday, calendar: calendar))

        // 2026-09-20 周日是国庆调休补班
        let makeup = date("2026-09-20 09:30")
        let holidays = ["2026-09-20": HolidayDay(date: "2026-09-20", name: "国庆节", isOffDay: false, source: "test")]
        #expect(AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: WorkTimeLedger(), now: makeup, holidays: holidays, calendar: calendar))

        var optIn = settings
        optIn.autoClockInOnOffDays = true
        #expect(AutoClockPolicy.shouldAutoClockIn(settings: optIn, ledger: WorkTimeLedger(), now: saturday, calendar: calendar))
    }

    @Test func unlockAfterAnyClockOutNeverAutoClocksInAgainSameDay() throws {
        let settings = Settings()
        let againAtNight = date("2026-12-15 21:00")

        // 自动下班后（锁屏达标或离席补下班）：晚上再解锁一律不自动上班
        for endSource: ClockSource in [.autoLock, .autoLockAway, .autoRollover, .manual] {
            var ledger = WorkTimeLedger()
            try ledger.clockIn(at: date("2026-12-15 09:00"), source: .autoUnlock, calendar: calendar)
            try ledger.clockOut(at: date("2026-12-15 19:00"), source: endSource, calendar: calendar)
            #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: ledger, now: againAtNight, calendar: calendar),
                    "\(endSource) 下班后在同一天内再解锁都不应自动上班")
        }

        // 昨晚延续到今晨 00:40 结束的尾巴：早上 09:30 解锁仍应正常自动上班（今天还没真正上过班）
        var overnight = WorkTimeLedger()
        try overnight.clockIn(at: date("2026-12-14 21:00"), source: .autoUnlock, calendar: calendar)
        try overnight.clockOut(at: date("2026-12-15 00:40"), source: .manual, calendar: calendar)
        #expect(AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: overnight, now: date("2026-12-15 09:30"), calendar: calendar))

        // 但如果今天白天已经上过班并下班了，即便凌晨也有尾巴也绝不自动上班
        try overnight.clockIn(at: date("2026-12-15 09:30"), source: .autoUnlock, calendar: calendar)
        try overnight.clockOut(at: date("2026-12-15 18:30"), source: .autoLock, calendar: calendar)
        #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: overnight, now: date("2026-12-15 23:10"), calendar: calendar))
    }

    @Test func remoteUnlockAfterClockOutDoesNotAddWorkUntilManualAction() throws {
        let settings = Settings()
        // 老板今晚真实场景：白天 09:28 上班，21:24 自动下班；23:10 在家远程唤醒公司电脑
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-23 09:28"), source: .autoUnlock, calendar: calendar)
        try ledger.clockOut(at: date("2026-12-23 21:24"), source: .autoLock, calendar: calendar)

        // 23:10 远程解锁：不应该产生新的打卡段
        #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: ledger, now: date("2026-12-23 23:10"), calendar: calendar))
        // 23:48 锁屏再解锁：仍然不应该产生新打卡段
        #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: ledger, now: date("2026-12-23 23:48"), calendar: calendar))

        // 如果老板手动点「上班打卡」或「撤销下班」继续加班 → 允许正常计时
        try ledger.undoLastClockOut(onDayKey: "2026-12-23", now: date("2026-12-23 23:15"), calendar: calendar)
        #expect(ledger.isWorking)
        try ledger.clockOut(at: date("2026-12-23 23:45"), source: .manual, calendar: calendar)
        #expect(!AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: ledger, now: date("2026-12-23 23:50"), calendar: calendar))
    }

    // MARK: - 整天编辑与校验

    @Test func replaceDaySessionsEditsAddsDeletesAndValidates() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-15 09:00"), source: .autoUnlock, calendar: calendar)
        try ledger.clockOut(at: date("2026-12-15 20:00"), source: .autoLock, calendar: calendar)
        let original = ledger.day("2026-12-15").sessions[0]

        // 改下班时间为 19:30
        var edited = original
        edited.end = date("2026-12-15 19:30")
        try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [edited], todayKey: "2026-12-15", calendar: calendar)
        #expect(ledger.day("2026-12-15").sessions[0].end == date("2026-12-15 19:30"))

        // 新增晚间加班段
        let extra = WorkSession(
            start: date("2026-12-15 20:00"),
            end: date("2026-12-15 22:00"),
            startSource: .manualEdit,
            endSource: .manualEdit
        )
        try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [edited, extra], todayKey: "2026-12-15", calendar: calendar)
        #expect(ledger.day("2026-12-15").sessions.count == 2)

        // 重叠被拒绝且不破坏原数据
        let overlap = WorkSession(
            start: date("2026-12-15 19:00"),
            end: date("2026-12-15 21:00"),
            startSource: .manualEdit
        )
        #expect(throws: WorkTimeError.self) {
            try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [edited, overlap], todayKey: "2026-12-15", calendar: calendar)
        }
        #expect(ledger.day("2026-12-15").sessions.count == 2)

        // 历史日期不能“进行中”
        let open = WorkSession(start: date("2026-12-15 20:00"), end: nil, startSource: .manualEdit)
        #expect(throws: WorkTimeError.self) {
            try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [edited, open], todayKey: "2026-12-16", calendar: calendar)
        }

        // 今天可以设进行中
        let todayOpen = WorkSession(start: date("2026-12-15 20:00"), end: nil, startSource: .manualEdit)
        try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [edited, todayOpen], todayKey: "2026-12-15", calendar: calendar)
        #expect(ledger.isWorking)

        // 清空历史某天
        try ledger.replaceDaySessions(ofDayKey: "2026-12-15", sessions: [], todayKey: "2026-12-16", calendar: calendar)
        #expect(ledger.day("2026-12-15").sessions.isEmpty)
        #expect(!ledger.isWorking)
    }

    // MARK: - 持久化容错与备份

    @Test func unknownClockSourceAndExtraFieldsDoNotWipeLedger() throws {
        let json = """
        {
          "settings": {"showTimeInMenuBar": true},
          "ledger": {
            "days": {
              "2026-12-15": {
                "dateKey": "2026-12-15",
                "sessions": [
                  {"id": "11111111-1111-1111-1111-111111111111", "start": "2026-12-15T09:00:00+08:00", "end": "2026-12-15T19:00:00+08:00", "startSource": "brandNewFutureSource", "endSource": "anotherFuture", "newField": 123},
                  {"id": "22222222-2222-2222-2222-222222222222", "start": "2026-12-15T19:30:00+08:00", "startSource": "autoLockAway"}
                ]
              }
            }
          },
          "createdAt": "2026-12-01T00:00:00+08:00"
        }
        """
        let directory = temporaryDirectory("forward-compat")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = StateFileStore(directoryURL: directory)
        try Data(json.utf8).write(to: store.fileURL)

        let loaded = store.load()
        #expect(loaded.ledger.day("2026-12-15").sessions.count == 2)
        #expect(loaded.ledger.day("2026-12-15").sessions[0].startSource == .manual)
        // autoLockAway 是本版本的新来源，应完整识别
        #expect(loaded.ledger.day("2026-12-15").sessions[1].startSource == .autoLockAway)
        #expect(store.lastCorruptBackupURL == nil)
    }

    @Test func structurallyBrokenLedgerTriggersBackupAndRecovery() throws {
        let directory = temporaryDirectory("corrupt-ledger")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = StateFileStore(directoryURL: directory)

        var valid = AppState()
        try valid.ledger.clockIn(at: date("2026-12-15 09:00"), source: .manual, calendar: calendar)
        try store.save(valid)

        // 把某一天的 start 改成无法解析的类型，模拟损坏
        let data = try Data(contentsOf: store.fileURL)
        let raw = String(data: data, encoding: .utf8)!.replacingOccurrences(of: "\"start\" : \"", with: "\"start\" : {\"bad\":")
        try Data(raw.utf8).write(to: store.fileURL)

        let loaded = store.load()
        #expect(loaded.ledger.days.isEmpty)
        #expect(store.lastCorruptBackupURL != nil)
        #expect(FileManager.default.fileExists(atPath: store.lastCorruptBackupURL!.path))

        // 手动备份接口也能工作
        try store.save(valid)
        let backup = store.backupExistingState(label: "before-edit")
        #expect(backup != nil && FileManager.default.fileExists(atPath: backup!.path))
    }

    private func temporaryDirectory(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("work-time-recorder-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - 展示与预估工具

    @Test func menuBarDurationIsStableWidthFormat() {
        #expect(DurationFormat.menuBar(0) == "0h00m")
        #expect(DurationFormat.menuBar(8.5 * 3600) == "8h30m")
        #expect(DurationFormat.menuBar(59 * 60 + 50) == "0h59m")
        #expect(DurationFormat.menuBar(12 * 3600 + 5 * 60) == "12h05m")
    }

    @Test func estimatedTargetDateSkipsLunchBreak() {
        let noon = date("2026-12-15 12:00")
        let estimate = WorkTimeCalculator.estimatedTargetDate(
            now: noon,
            remainingSeconds: 2 * 3600,
            settings: Settings(),
            calendar: calendar
        )
        // 12:00 开始，扣 12:00–13:30 午休，2 小时净工时应到 15:30
        #expect(estimate == date("2026-12-15 15:30"))
    }

    @Test func undoClockOutOnlyAppliesToTodayWithinWindow() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-22 09:30"), source: .autoUnlock, calendar: calendar)
        try ledger.clockOut(at: date("2026-12-22 20:00"), source: .autoLock, calendar: calendar)

        // 当晚 21:00 想回来加班：可以撤销今天的下班
        #expect(ledger.canUndoClockOut(onDayKey: "2026-12-22", now: date("2026-12-22 21:00"), calendar: calendar))
        #expect(ledger.canUndoClockOut(onDayKey: "2026-12-22", now: date("2026-12-22 21:00"), calendar: calendar))

        // 第二天 09:00（已经隔了 13 小时）：不能撤销昨晚的下班
        #expect(!ledger.canUndoClockOut(onDayKey: "2026-12-23", now: date("2026-12-23 09:00"), calendar: calendar))
        #expect(!ledger.canUndoClockOut(onDayKey: "2026-12-22", now: date("2026-12-23 09:00"), calendar: calendar))
        #expect(throws: WorkTimeError.self) {
            try ledger.undoLastClockOut(onDayKey: "2026-12-23", now: date("2026-12-23 09:00"), calendar: calendar)
        }
    }

    @Test func settingsDecodeDefaultsForNewFieldsAndLegacyShowTime() throws {
        let legacy = try JSONDecoder().decode(Settings.self, from: Data("{\"showTimeInMenuBar\": false}".utf8))
        #expect(legacy.menuBarStyle == .iconOnly)
        #expect(legacy.lockAwayClockOutEnabled)
        #expect(legacy.lockAwayThresholdMinutes == 120)
        #expect(!legacy.autoClockInOnOffDays)

        var styleSettings = Settings()
        styleSettings.menuBarStyle = .iconAndTime
        #expect(styleSettings.showTimeInMenuBar)
        styleSettings.menuBarStyle = .iconOnly
        #expect(!styleSettings.showTimeInMenuBar)
    }
}

@Suite struct CrossDayAndRepairTests {
    private let calendar = AppCalendar.calendar(timeZone: TimeZone(identifier: "Asia/Shanghai")!)

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    @Test func tickWhileLockedOvernightClosesAtLockTimeBeforeMidnight() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-22 09:30"), source: .autoUnlock, calendar: calendar)
        let lockTime = date("2026-12-22 18:30")
        let midnightTick = date("2026-12-23 00:00")

        let action = AutoClockPolicy.reconcileOnTick(
            ledger: ledger,
            now: midnightTick,
            lockStartedAt: lockTime,
            settings: Settings(),
            calendar: calendar
        )
        #expect(action == .closeAt(lockTime, .autoLockAway))
    }

    @Test func tickWhileUnlockedAfterMidnightContinuesIntoNewDayWithoutLosingOvertime() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-22 09:30"), source: .autoUnlock, calendar: calendar)

        let action = AutoClockPolicy.reconcileOnTick(
            ledger: ledger,
            now: date("2026-12-23 00:01"),
            lockStartedAt: nil,
            settings: Settings(),
            calendar: calendar
        )
        #expect(action == .continueAcrossMidnight)

        let newDayKey = ledger.rolloverActiveSessionContinuingIntoNewDay(at: date("2026-12-23 00:01"), calendar: calendar)
        #expect(newDayKey == "2026-12-23")
        #expect(ledger.day("2026-12-22").sessions[0].end == date("2026-12-23 00:00"))
        #expect(ledger.day("2026-12-23").sessions[0].start == date("2026-12-23 00:00"))
        #expect(ledger.isWorking)
        #expect(ledger.day("2026-12-23").sessions[0].startSource == .autoRollover)

        // 次日凌晨 2 点下班：昨天 13 小时净（22:30-9:30=13h - 1.5h = 11.5h? 09:30-24:00 14.5h - 1.5h = 13h），今天 2 小时
        try ledger.clockOut(at: date("2026-12-23 02:00"), source: .manual, calendar: calendar)
        let yNet = WorkTimeCalculator.workedSeconds(ledger: ledger, dayKey: "2026-12-22", now: date("2026-12-23 03:00"), settings: Settings(), calendar: calendar)
        let tNet = WorkTimeCalculator.workedSeconds(ledger: ledger, dayKey: "2026-12-23", now: date("2026-12-23 03:00"), settings: Settings(), calendar: calendar)
        #expect(abs(yNet - 13 * 3600) < 1)
        #expect(abs(tNet - 2 * 3600) < 1)
    }

    @Test func lateStartupClosesOldSessionWithoutStartingNewDay() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-22 09:30"), source: .autoUnlock, calendar: calendar)
        let tickAt = date("2026-12-23 09:20")

        let action = AutoClockPolicy.reconcileOnTick(
            ledger: ledger,
            now: tickAt,
            lockStartedAt: nil,
            settings: Settings(),
            calendar: calendar
        )
        #expect(action == .closeAt(date("2026-12-23 00:00"), .autoRollover))

        let newKey = ledger.rolloverActiveSessionContinuingIntoNewDay(at: tickAt, calendar: calendar)
        #expect(newKey == nil)
    }

    @Test func repairFixesOnlyOverrunAutoRolloverRecords() throws {
        var ledger = WorkTimeLedger()
        // 1. 旧 Bug 脏数据：10-24 21:58 -> 10-26 00:00 (跨了 26h)
        try ledger.clockIn(at: date("2026-10-24 21:58"), source: .autoUnlock, calendar: calendar)
        _ = ledger.closeCrossDayActiveSession(at: date("2026-10-25 08:00"), calendar: calendar)
        // 手动构造旧 Bug 的跨两天结束时间
        var brokenDay = ledger.day("2026-10-24")
        brokenDay.sessions[0].end = date("2026-10-26 00:00")
        var daysCopy = ledger.days
        daysCopy["2026-10-24"] = brokenDay
        ledger = WorkTimeLedger(days: daysCopy)

        // 2. 正常的跨天收口：09:26 -> 次日 00:00，不应被改
        try ledger.clockIn(at: date("2026-10-26 09:26"), source: .autoUnlock, calendar: calendar)
        _ = ledger.closeCrossDayActiveSession(at: date("2026-10-27 09:00"), calendar: calendar)

        // 3. 手动打卡跨午夜到 01:00：endSource 是 manual，不应被改
        try ledger.clockIn(at: date("2026-11-01 23:00"), source: .manual, calendar: calendar)
        try ledger.clockOut(at: date("2026-11-02 01:00"), source: .manual, calendar: calendar)

        // 4. 离席补下班（autoLockAway）：即使晚于 24:00 也不该发生，但若存在也不归 rollover 修，保留
        let repaired = ledger.repairAutoRolloverOverruns(calendar: calendar)
        #expect(repaired == 1)
        #expect(ledger.day("2026-10-24").sessions[0].end == date("2026-10-25 00:00"))
        #expect(ledger.day("2026-10-26").sessions[0].end == date("2026-10-27 00:00"))
        #expect(ledger.day("2026-11-01").sessions[0].end == date("2026-11-02 01:00"))
    }

    @Test func crossMidnightCSVDistributesClippedPartsToRespectiveDays() throws {
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-22 22:00"), source: .manual, calendar: calendar)
        try ledger.clockOut(at: date("2026-12-23 02:00"), source: .manual, calendar: calendar)
        let week = AppCalendar.interval(for: .week, containing: date("2026-12-22 12:00"), calendar: calendar)
        let csv = CSVExport.sessionsCSV(ledger: ledger, settings: Settings(), interval: week, now: date("2026-12-23 10:00"), calendar: calendar)
        #expect(csv.contains("2026-12-22,周二,,22:00,24:00"))
        #expect(csv.contains("2026-12-23,周三,,00:00,02:00"))
        // 22:00-24:00 毛 2 小时（午休扣除 0）
        #expect(csv.contains("22:00,24:00,2.00,0.00,2.00"))
        #expect(csv.contains("00:00,02:00,2.00,0.00,2.00"))
    }
}

@Suite struct FullDayLifecycleTests {
    private let calendar = AppCalendar.calendar(timeZone: TimeZone(identifier: "Asia/Shanghai")!)

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    /// 模拟 AppStore 的事件顺序（先 lockAwayClockOut 补下班 → reconcileCrossDay → 再判定 shouldAutoClockIn）
    private func simulateUnlock(ledger: inout WorkTimeLedger, lockAt: String, unlockAt: String, settings: Settings) {
        let lDate = date(lockAt)
        let uDate = date(unlockAt)
        if let outcome = AutoClockPolicy.lockAwayClockOut(lockStartedAt: lDate, unlockedAt: uDate, ledger: ledger, settings: settings, calendar: calendar) {
            try? ledger.clockOut(at: outcome.end, source: outcome.source, calendar: calendar)
        }
        _ = ledger.closeCrossDayActiveSession(at: uDate, calendar: calendar)
        if AutoClockPolicy.shouldAutoClockIn(settings: settings, ledger: ledger, now: uDate, calendar: calendar) {
            try? ledger.clockIn(at: uDate, source: .autoUnlock, calendar: calendar)
        }
    }

    @Test func typicalOvertimeDayWithEarlyLeaveLunchAndOvertimeReturn() throws {
        let settings = Settings()
        var ledger = WorkTimeLedger()

        // 1. 工作日早上 09:30 首次解锁
        simulateUnlock(ledger: &ledger, lockAt: "2026-12-21 09:30", unlockAt: "2026-12-21 09:30", settings: settings)
        #expect(ledger.isWorking)
        #expect(ledger.day("2026-12-21").sessions.count == 1)

        // 2. 12:00 午休锁屏，13:20 回来（80 分钟 < 120 分钟阈值）：不打断
        simulateUnlock(ledger: &ledger, lockAt: "2026-12-21 12:00", unlockAt: "2026-12-21 13:20", settings: settings)
        #expect(ledger.isWorking)
        #expect(ledger.day("2026-12-21").sessions.count == 1)

        // 3. 18:00 早退锁屏（当时净工时 = 09:30–18:00 毛 8.5h − 午休 1.5h = 7h，未达标），锁屏瞬间不打卡
        let lockedOut = AutoClockPolicy.shouldAutoClockOut(settings: settings, ledger: ledger, now: date("2026-12-21 18:00"), calendar: calendar)
        #expect(!lockedOut)

        // 4. 22:00 回来解锁：18:00 那段按离席规则补下班，但「不自动」开启新一段（加班必须手动）
        simulateUnlock(ledger: &ledger, lockAt: "2026-12-21 18:00", unlockAt: "2026-12-21 22:00", settings: settings)
        let afterUnlockSessions = ledger.day("2026-12-21").sessions
        #expect(afterUnlockSessions.count == 1)
        #expect(afterUnlockSessions[0].end == date("2026-12-21 18:00"))
        #expect(afterUnlockSessions[0].endSource == .autoLockAway)
        #expect(!ledger.isWorking, "离席补下班后再解锁不应自动开始加班计时")

        // 手动点「撤销下班」继续加班 → 恢复 18:00 那段继续计时（老板也可选「上班打卡」新开一段）
        try ledger.undoLastClockOut(onDayKey: "2026-12-21", now: date("2026-12-21 22:00"), calendar: calendar)
        #expect(ledger.isWorking)
        // 为保证测试跨午夜切分逻辑清晰，模拟手动新开一段 22:00
        try ledger.clockOut(at: date("2026-12-21 22:00"), source: .manual, calendar: calendar)
        try ledger.clockIn(at: date("2026-12-21 22:00"), source: .manual, calendar: calendar)
        let eveningSessions = ledger.day("2026-12-21").sessions
        #expect(eveningSessions.count == 2)
        #expect(eveningSessions[1].start == date("2026-12-21 22:00"))

        // 5. 跨过午夜人还在干（00:05 心跳，未锁屏）：切分为昨天到 24:00、今天从 00:00 起
        let action = AutoClockPolicy.reconcileOnTick(ledger: ledger, now: date("2026-12-22 00:05"), lockStartedAt: nil, settings: settings, calendar: calendar)
        #expect(action == .continueAcrossMidnight)
        _ = ledger.rolloverActiveSessionContinuingIntoNewDay(at: date("2026-12-22 00:05"), calendar: calendar)
        #expect(ledger.day("2026-12-21").sessions[1].end == date("2026-12-22 00:00"))
        #expect(ledger.day("2026-12-22").sessions.count == 1)
        #expect(ledger.day("2026-12-22").sessions[0].start == date("2026-12-22 00:00"))

        // 6. 00:40 终于收工手动下班，早上 09:30 正常上班不受昨晚影响
        try ledger.clockOut(at: date("2026-12-22 00:40"), source: .manual, calendar: calendar)
        simulateUnlock(ledger: &ledger, lockAt: "2026-12-22 08:00", unlockAt: "2026-12-22 09:30", settings: settings)
        let tuesday = ledger.day("2026-12-22").sessions
        #expect(tuesday.count == 2)
        guard tuesday.count >= 2 else { return }
        #expect(tuesday[1].start == date("2026-12-22 09:30"))
        #expect(tuesday[1].end == nil)
        #expect(ledger.isWorking)
    }

    @Test func manualClockOutIsNeverOverriddenByUnlock() throws {
        let settings = Settings()
        var ledger = WorkTimeLedger()
        try ledger.clockIn(at: date("2026-12-21 09:30"), source: .autoUnlock, calendar: calendar)
        try ledger.clockOut(at: date("2026-12-21 17:30"), source: .manual, calendar: calendar)

        simulateUnlock(ledger: &ledger, lockAt: "2026-12-21 18:30", unlockAt: "2026-12-21 20:00", settings: settings)
        #expect(!ledger.isWorking)
        #expect(ledger.day("2026-12-21").sessions.count == 1)

        // 第二天早上 09:30 新的一天仍然会自动上班
        simulateUnlock(ledger: &ledger, lockAt: "2026-12-22 08:00", unlockAt: "2026-12-22 09:30", settings: settings)
        #expect(ledger.day("2026-12-22").sessions.count == 1)
        #expect(ledger.isWorking)
    }
}
