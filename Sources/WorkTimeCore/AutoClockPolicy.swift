import Foundation

/// 自动打卡判定规则（纯函数，便于单测覆盖）。
public enum AutoClockPolicy {
    /// 自动上班：开启了自动上班、当前不在上班状态、已过时间门槛、且今天还没有正式打过卡。
    ///
    /// 铁律（解决“下班回家后远程唤醒电脑被自动算工时”的问题）：
    /// - 只要今天在时间门槛之后打过卡（不管是手动上班还是解锁自动上班）并且已经下班
    ///   （不管是手动下班还是锁屏/离席自动下班），当天之内再次解锁或远程唤醒电脑**一律不自动上班**。
    ///   想继续加班必须手动点击「撤销下班」或「上班打卡」。
    /// - 唯一允许的例外：今天 04:00（时间门槛）之前的所有片段都是“昨晚跨零点延续到今天的尾巴”
    ///   （开始于昨天、在今天门槛之前就已结束），今天尚未真正开始过工作，早上正常解锁可以自动上班。
    public static func shouldAutoClockIn(
        settings: Settings,
        ledger: WorkTimeLedger,
        now: Date,
        holidays: [String: HolidayDay] = [:],
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        guard settings.automaticClockInEnabled else { return false }
        guard ledger.activeEntry() == nil else { return false }
        guard hasPassedClockInThreshold(now: now, settings: settings, calendar: calendar) else { return false }
        if !settings.autoClockInOnOffDays,
           isOffDay(now: now, holidays: holidays, calendar: calendar) {
            return false
        }
        let key = AppCalendar.dayKey(for: now, calendar: calendar)
        let day = ledger.day(key)
        if day.sessions.isEmpty { return true }

        // 已有打卡片段：只要它们全部在凌晨时间门槛（默认 04:00）之前结束，
        // 就属于“昨晚熬夜跨零点延续的尾巴”，今天还没正式开始上班，早上可正常自动上班；
        // 只要有任何一段在门槛之后（或跨过门槛）结束，说明今天已经上过班/下过班，绝不再自动上班。
        let threshold = thresholdDate(now: now, settings: settings, calendar: calendar)
        let allEndedBeforeThreshold = day.sessions.allSatisfy { session -> Bool in
            guard let end = session.end else { return false }
            return end <= threshold && now >= end
        }
        return allEndedBeforeThreshold
    }

    /// 是否是非工作日（周末或节假日放假，调休补班算工作日）。
    public static func isOffDay(
        now: Date,
        holidays: [String: HolidayDay] = [:],
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        let key = AppCalendar.dayKey(for: now, calendar: calendar)
        if let holiday = holidays[key] { return holiday.isOffDay }
        return AppCalendar.isWeekend(now, calendar: calendar)
    }

    /// 自动下班（短时规则）：开启了自动下班、正在上班、且当天累计工时已达标。
    public static func shouldAutoClockOut(
        settings: Settings,
        ledger: WorkTimeLedger,
        now: Date,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        guard settings.automaticClockOutEnabled else { return false }
        guard ledger.activeEntry() != nil else { return false }
        let key = AppCalendar.dayKey(for: now, calendar: calendar)
        let target = ledger.targetSeconds(forDayKey: key, settings: settings)
        guard target > 0 else { return false }
        return workedSecondsToday(ledger: ledger, now: now, settings: settings, calendar: calendar) >= target
    }

    /// 解锁/唤醒回来时的“离席补下班”判定。
    ///
    /// 解决的核心场景：早退或没满 8 小时就锁屏/合盖离开，回来时如果还把下班时间算到“现在”，
    /// 就会把睡觉、吃饭、通勤的时间全算成工时。
    ///
    /// 判定顺序：
    /// 1. 锁屏那一刻已经达到当日目标，且开启 `automaticClockOutEnabled` → 在锁屏时刻下班（`.autoLock`）。
    /// 2. 离席时长达到 `lockAwayThresholdMinutes` 或跨过午夜，且开启 `lockAwayClockOutEnabled` → 在锁屏时刻下班（`.autoLockAway`）。
    /// 3. 其余（如短暂锁屏、午休 1 小时回来继续干）→ 保持上班中，不打断连续记录。
    ///
    /// 返回的结束时间永远不会早于当前片段的开始时间，也不会晚于解锁时间。
    public static func lockAwayClockOut(
        lockStartedAt: Date,
        unlockedAt: Date,
        ledger: WorkTimeLedger,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> (end: Date, source: ClockSource)? {
        guard unlockedAt >= lockStartedAt, let active = ledger.activeEntry() else { return nil }
        let sessionStart = active.session.start
        guard sessionStart <= unlockedAt else { return nil }
        // 如果片段开始得比本次锁屏还晚（例如锁屏期间补录过），不归本次锁屏处理。
        guard sessionStart <= lockStartedAt else { return nil }

        if shouldAutoClockOut(settings: settings, ledger: ledger, now: lockStartedAt, calendar: calendar) {
            return (end: max(sessionStart, lockStartedAt), source: .autoLock)
        }

        guard settings.lockAwayClockOutEnabled else { return nil }
        let lockDayKey = AppCalendar.dayKey(for: lockStartedAt, calendar: calendar)
        let unlockDayKey = AppCalendar.dayKey(for: unlockedAt, calendar: calendar)
        let crossedMidnight = lockDayKey != unlockDayKey
        let thresholdSeconds = TimeInterval(max(30, settings.lockAwayThresholdMinutes)) * 60
        if crossedMidnight || unlockedAt.timeIntervalSince(lockStartedAt) >= thresholdSeconds {
            let effectiveLock = min(lockStartedAt, unlockedAt)
            return (end: max(sessionStart, effectiveLock), source: .autoLockAway)
        }
        return nil
    }

    /// 是否已过“自动上班时间门槛”（默认凌晨 4:00）。
    private static func thresholdDate(now: Date, settings: Settings, calendar: Calendar) -> Date {
        let startOfDay = calendar.startOfDay(for: now)
        return calendar.date(
            bySettingHour: settings.autoClockInHour,
            minute: settings.autoClockInMinute,
            second: 0,
            of: startOfDay
        ) ?? startOfDay
    }

    public static func hasPassedClockInThreshold(
        now: Date,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        now >= thresholdDate(now: now, settings: settings, calendar: calendar)
    }

    /// 当天（0 点起）累计净工时，进行中的片段算到 `now`，并扣除午休时段。
    public static func workedSecondsToday(
        ledger: WorkTimeLedger,
        now: Date,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> TimeInterval {
        let key = AppCalendar.dayKey(for: now, calendar: calendar)
        return WorkTimeCalculator.workedSeconds(
            ledger: ledger,
            dayKey: key,
            now: now,
            settings: settings,
            calendar: calendar
        )
    }

    /// 是否需要发出“可以下班了”的提醒。
    public static func shouldNotifyTargetReached(
        settings: Settings,
        ledger: WorkTimeLedger,
        now: Date,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        guard settings.notifyWhenTargetReached else { return false }
        guard ledger.activeEntry() != nil else { return false }
        let key = AppCalendar.dayKey(for: now, calendar: calendar)
        guard !ledger.day(key).targetNotified else { return false }
        let target = ledger.targetSeconds(forDayKey: key, settings: settings)
        guard target > 0 else { return false }
        return workedSecondsToday(ledger: ledger, now: now, settings: settings, calendar: calendar) >= target
    }
}

extension AutoClockPolicy {
    /// 定时心跳对进行中片段的即时收口决策（纯函数）。
    public enum TickReconciliation: Equatable {
        case none
        case closeAt(Date, ClockSource)
        case continueAcrossMidnight
    }

    public static func reconcileOnTick(
        ledger: WorkTimeLedger,
        now: Date,
        lockStartedAt: Date?,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> TickReconciliation {
        guard let active = ledger.activeEntry() else { return .none }
        let sessionStart = active.session.start

        if let lockStartedAt, now >= lockStartedAt {
            let lockMoment = min(now, lockStartedAt)
            if shouldAutoClockOut(settings: settings, ledger: ledger, now: lockMoment, calendar: calendar) {
                return .closeAt(max(sessionStart, lockMoment), .autoLock)
            }
            guard settings.lockAwayClockOutEnabled else {
                // 关闭离席下班时，跨午夜只收口到锁屏日 24:00（如果锁屏发生在昨天），不多算锁屏后工时
                let lockDayEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: lockStartedAt)) ?? lockStartedAt
                if lockDayEnd <= now, lockDayEnd > sessionStart {
                    return .closeAt(lockDayEnd, .autoRollover)
                }
                return .none
            }
            let lockKey = AppCalendar.dayKey(for: lockStartedAt, calendar: calendar)
            let nowKey = AppCalendar.dayKey(for: now, calendar: calendar)
            let threshold = TimeInterval(max(30, settings.lockAwayThresholdMinutes)) * 60
            if lockKey != nowKey || now.timeIntervalSince(lockStartedAt) >= threshold {
                let end = min(now, max(sessionStart, lockStartedAt))
                return .closeAt(end, .autoLockAway)
            }
            return .none
        }

        let currentDayStart = calendar.startOfDay(for: now)
        let currentKey = AppCalendar.dayKey(for: currentDayStart, calendar: calendar)
        if active.dateKey < currentKey, currentDayStart > sessionStart {
            let age = now.timeIntervalSince(currentDayStart)
            if age <= 10 * 60 {
                return .continueAcrossMidnight
            }
            return .closeAt(currentDayStart, .autoRollover)
        }
        return .none
    }
}
