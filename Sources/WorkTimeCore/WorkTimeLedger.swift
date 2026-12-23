import Foundation

/// 工时账本：按天保存打卡片段，并提供打卡、撤销、工时统计等纯逻辑能力。
///
/// 这里是全部工时口径的唯一来源，界面层只负责展示与触发。
public struct WorkTimeLedger: Codable, Equatable, Sendable {
    public private(set) var days: [String: WorkDay]

    public init(days: [String: WorkDay] = [:]) {
        self.days = days
    }

    private enum CodingKeys: String, CodingKey {
        case days
    }

    private struct DayKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let outer = try decoder.container(keyedBy: CodingKeys.self)
        let container = try outer.nestedContainer(keyedBy: DayKey.self, forKey: .days)
        var decoded: [String: WorkDay] = [:]
        for key in container.allKeys {
            guard key.stringValue.count == 10 else { continue }
            let day = try container.decode(WorkDay.self, forKey: key)
            decoded[key.stringValue] = day.dateKey == key.stringValue
                ? day
                : WorkDay(
                    dateKey: key.stringValue,
                    sessions: day.sessions,
                    targetSecondsOverride: day.targetSecondsOverride,
                    targetNotified: day.targetNotified
                )
        }
        days = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var outer = encoder.container(keyedBy: CodingKeys.self)
        var container = outer.nestedContainer(keyedBy: DayKey.self, forKey: .days)
        for (key, day) in days {
            try container.encode(day, forKey: DayKey(stringValue: key))
        }
    }

    // MARK: - 读取

    public func day(_ key: String) -> WorkDay {
        days[key] ?? WorkDay(dateKey: key)
    }

    public func contains(_ key: String) -> Bool {
        days[key] != nil
    }

    /// 所有天数按日期键升序排列。
    public var orderedDayKeys: [String] {
        days.keys.sorted()
    }

    /// 进行中的打卡片段（可能属于昨天，用于跨天连续上班）。
    public func activeEntry() -> (dateKey: String, session: WorkSession)? {
        var result: (dateKey: String, session: WorkSession)?
        for (key, day) in days {
            for session in day.sessions where session.isActive {
                if result == nil || session.start > result!.session.start {
                    result = (key, session)
                }
            }
        }
        return result
    }

    /// 最近一次打卡片段（不论是否结束）。
    public func latestEntry() -> (dateKey: String, session: WorkSession)? {
        var result: (dateKey: String, session: WorkSession)?
        for (key, day) in days {
            for session in day.sessions {
                if result == nil || session.start > result!.session.start {
                    result = (key, session)
                }
            }
        }
        return result
    }

    public var isWorking: Bool { activeEntry() != nil }

    /// 是否可以把最近一次下班打卡撤回（当前不在上班状态，且存在已结束的打卡片段）。
    public func canUndoClockOut() -> Bool {
        guard activeEntry() == nil else { return false }
        return latestEntry()?.session.end != nil
    }

    /// 面向界面的“撤销下班”可用性：只撤销**当天**且在 `maxAge`（默认 12 小时）以内结束的最近一次打卡。
    /// 避免第二天早上 9 点上班时，按钮把昨晚 21 点下班的记录复活成跨天上班。
    public func canUndoClockOut(
        onDayKey key: String,
        now: Date,
        maxAge: TimeInterval = 12 * 3600,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        guard activeEntry() == nil, let latest = latestEntry(), let end = latest.session.end else { return false }
        guard latest.dateKey == key else { return false }
        let age = now.timeIntervalSince(end)
        return age >= 0 && age <= maxAge
    }

    /// 对应 `canUndoClockOut(onDayKey:...)` 的安全撤销动作。
    public mutating func undoLastClockOut(
        onDayKey key: String,
        now: Date,
        maxAge: TimeInterval = 12 * 3600,
        calendar: Calendar = AppCalendar.calendar()
    ) throws -> WorkDay {
        guard canUndoClockOut(onDayKey: key, now: now, maxAge: maxAge, calendar: calendar) else {
            throw WorkTimeError.nothingToUndo
        }
        return try undoLastClockOut()
    }

    /// 区间内累计工时（按片段与区间求交集，进行中的片段算到 `now`）。
    public func workedSeconds(in interval: DateInterval, now: Date) -> TimeInterval {
        var total: TimeInterval = 0
        for day in days.values {
            for session in day.sessions {
                let effectiveEnd = session.end ?? now
                let start = max(session.start, interval.start)
                let end = min(effectiveEnd, interval.end)
                if end > start {
                    total += end.timeIntervalSince(start)
                }
            }
        }
        return total
    }

    public func workedSeconds(forDayKey key: String, now: Date, calendar: Calendar = AppCalendar.calendar()) -> TimeInterval {
        guard let interval = AppCalendar.dayInterval(forDayKey: key, calendar: calendar) else { return 0 }
        return workedSeconds(in: interval, now: now)
    }

    /// 区间内与时间有交集的打卡片段（已裁剪到区间边界和自然日午夜，进行中的片段以 `now` 结束）。
    /// 每一片段的 `start` 为该片在本自然日的实际开始时刻，`end` 不超过该日 24:00，`dateKey` 为该日键。
    public func sessions(
        in interval: DateInterval,
        now: Date,
        calendar: Calendar = AppCalendar.calendar()
    ) -> [(dateKey: String, session: WorkSession, start: Date, end: Date)] {
        var result: [(dateKey: String, session: WorkSession, start: Date, end: Date)] = []
        for day in days.values {
            for session in day.sessions {
                let effectiveEnd = min(session.end ?? now, now)
                let clippedStart = max(session.start, interval.start)
                let clippedEnd = min(effectiveEnd, interval.end)
                guard clippedEnd > clippedStart else { continue }

                var cursorDay = calendar.startOfDay(for: clippedStart)
                while cursorDay < clippedEnd {
                    let nextMidnight = calendar.date(byAdding: .day, value: 1, to: cursorDay) ?? cursorDay.addingTimeInterval(86400)
                    let pieceStart = max(clippedStart, cursorDay)
                    let pieceEnd = min(clippedEnd, nextMidnight)
                    if pieceEnd > pieceStart {
                        let key = AppCalendar.dayKey(for: pieceStart, calendar: calendar)
                        result.append((key, session, pieceStart, pieceEnd))
                    }
                    cursorDay = nextMidnight
                }
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    public func sessionCount(in interval: DateInterval, now: Date, calendar: Calendar = AppCalendar.calendar()) -> Int {
        sessions(in: interval, now: now, calendar: calendar).count
    }

    // MARK: - 写入

    /// 上班打卡。已有进行中的片段时抛出 `alreadyWorking`。
    @discardableResult
    public mutating func clockIn(
        at date: Date,
        source: ClockSource,
        calendar: Calendar = AppCalendar.calendar()
    ) throws -> WorkDay {
        if activeEntry() != nil {
            throw WorkTimeError.alreadyWorking
        }
        let key = AppCalendar.dayKey(for: date, calendar: calendar)
        var day = days[key] ?? WorkDay(dateKey: key)
        day.sessions.append(WorkSession(start: date, startSource: source))
        day.sessions.sort { $0.start < $1.start }
        days[key] = day
        return day
    }

    /// 下班打卡，结束当前进行中的片段。
    @discardableResult
    public mutating func clockOut(
        at date: Date,
        source: ClockSource,
        calendar: Calendar = AppCalendar.calendar()
    ) throws -> WorkDay {
        guard let active = activeEntry() else {
            throw WorkTimeError.notWorking
        }
        var day = days[active.dateKey] ?? WorkDay(dateKey: active.dateKey)
        if let index = day.sessions.firstIndex(where: { $0.id == active.session.id }) {
            day.sessions[index].end = max(date, day.sessions[index].start)
            day.sessions[index].endSource = source
        }
        days[active.dateKey] = day
        return day
    }

    /// 撤回最近一次下班打卡：把该片段恢复为"进行中"，用于"回来加班"。
    @discardableResult
    public mutating func undoLastClockOut() throws -> WorkDay {
        guard activeEntry() == nil else {
            throw WorkTimeError.alreadyWorking
        }
        guard let latest = latestEntry(), latest.session.end != nil else {
            throw WorkTimeError.nothingToUndo
        }
        var day = days[latest.dateKey] ?? WorkDay(dateKey: latest.dateKey)
        if let index = day.sessions.firstIndex(where: { $0.id == latest.session.id }) {
            day.sessions[index].end = nil
            day.sessions[index].endSource = nil
        }
        days[latest.dateKey] = day
        return day
    }

    /// 收口跨天仍未结束的打卡：把每个开始于更早日期（按 `date` 所在自然日判断）的进行中片段，
    /// 结束在“该片段所属那一天的次日 0 点”，绝不会跨到更后面的日期。
    ///
    /// 返回被收口的日期键（多个时取最早一个）；没有跨天片段时返回 `nil`。
    @discardableResult
    public mutating func closeCrossDayActiveSession(
        at date: Date,
        source: ClockSource = .autoRollover,
        calendar: Calendar = AppCalendar.calendar()
    ) -> String? {
        let currentKey = AppCalendar.dayKey(for: date, calendar: calendar)
        var closedKeys: [String] = []

        for key in orderedDayKeys where key < currentKey {
            guard var day = days[key] else { continue }
            var changed = false
            for index in day.sessions.indices where day.sessions[index].isActive {
                let sessionStart = day.sessions[index].start
                let anchorDay = calendar.startOfDay(for: sessionStart)
                guard let nextMidnight = calendar.date(byAdding: .day, value: 1, to: anchorDay) else { continue }
                let end = min(nextMidnight, date)
                guard end > sessionStart else { continue }
                day.sessions[index].end = end
                day.sessions[index].endSource = source
                changed = true
            }
            if changed {
                days[key] = day
                closedKeys.append(key)
            }
        }
        return closedKeys.first
    }

    /// 实时跨过午夜时的“切分续段”：把昨天开始的那段结束在昨天 24:00，并在今天 00:00 开启新的一段。
    /// 用于人在电脑前连续通宵（未锁屏）的场景，保证每天工时与打卡段都归属正确的自然日。
    ///
    /// 返回新的一天日期键；没有跨天活跃片段或 `now` 不在午夜后不久时不做任何修改。
    @discardableResult
    public mutating func rolloverActiveSessionContinuingIntoNewDay(
        at date: Date,
        latestAllowedStartAge: TimeInterval = 10 * 60,
        calendar: Calendar = AppCalendar.calendar()
    ) -> String? {
        guard let active = activeEntry() else { return nil }
        let currentDayStart = calendar.startOfDay(for: date)
        let currentKey = AppCalendar.dayKey(for: currentDayStart, calendar: calendar)
        guard active.dateKey < currentKey else { return nil }
        // 只有当 now 距离今天 00:00 很近（默认 10 分钟内）才续段，迟到场景只收口昨天不续段
        guard date.timeIntervalSince(currentDayStart) <= latestAllowedStartAge else { return nil }
        guard currentDayStart > active.session.start else { return nil }

        // 若今天已经有别的片段（极端补录情况），不自动叠加，避免重叠
        guard day(currentKey).sessions.isEmpty else {
            _ = closeCrossDayActiveSession(at: date, calendar: calendar)
            return nil
        }

        var ledger = self
        guard let closedKey = ledger.closeCrossDayActiveSession(at: date, source: .autoRollover, calendar: calendar) else {
            return nil
        }
        _ = closedKey
        let newSession = WorkSession(start: currentDayStart, startSource: .autoRollover)
        var newDay = ledger.days[currentKey] ?? WorkDay(dateKey: currentKey)
        newDay.sessions.append(newSession)
        newDay.sessions.sort { $0.start < $1.start }
        ledger.days[currentKey] = newDay
        self = ledger
        return currentKey
    }

    /// 修复旧版本跨天收口 Bug 遗留的异常记录：凡是 `endSource == .autoRollover` 但结束时间
    /// 超过了“该段开始日次日 00:00”的片段，一律截断回它自己那天的 24:00（旧 Bug 曾把结束时间
    /// 写成了几天后运行收口时的 00:00，凭空给中间整天各算了 24 小时）。
    ///
    /// 返回被修复的片段条数。纯数据修复，不改动其他任何字段。
    @discardableResult
    public mutating func repairAutoRolloverOverruns(calendar: Calendar = AppCalendar.calendar()) -> Int {
        var repaired = 0
        for key in orderedDayKeys {
            guard var day = days[key] else { continue }
            var changed = false
            for index in day.sessions.indices {
                let session = day.sessions[index]
                guard session.endSource == .autoRollover, let end = session.end else { continue }
                let sessionDayStart = calendar.startOfDay(for: session.start)
                guard let expectedEnd = calendar.date(byAdding: .day, value: 1, to: sessionDayStart) else { continue }
                // 允许 1 秒误差；超出超过 1 分钟即视为旧 Bug 的超界结束时间
                if end.timeIntervalSince(expectedEnd) > 60 {
                    day.sessions[index].end = expectedEnd
                    changed = true
                    repaired += 1
                }
            }
            if changed {
                days[key] = day
            }
        }
        return repaired
    }

    /// 整天替换某天的打卡片段（用于补录、修改上下班时间、删除或新增片段）。
    ///
    /// 规则：
    /// - 片段开始日期必须等于 `key`，结束时间必须晚于开始时间；
    /// - 同一天的片段不能重叠（允许首尾相接）；
    /// - 只有 `todayKey` 允许保留“进行中”（`end == nil`）的片段，且替换后全账本最多只能有一个进行中片段。
    @discardableResult
    public mutating func replaceDaySessions(
        ofDayKey key: String,
        sessions: [WorkSession],
        todayKey: String,
        calendar: Calendar = AppCalendar.calendar()
    ) throws -> WorkDay {
        let sorted = sessions.sorted { $0.start < $1.start }
        for session in sorted {
            guard AppCalendar.dayKey(for: session.start, calendar: calendar) == key else {
                throw WorkTimeError.invalidTimeRange("上班时间必须落在 \(key) 这一天内")
            }
            if let end = session.end, end <= session.start {
                throw WorkTimeError.invalidTimeRange("下班时间（\(Self.clockText(end, calendar: calendar))）必须晚于上班时间（\(Self.clockText(session.start, calendar: calendar))）")
            }
            if session.end == nil && key != todayKey {
                throw WorkTimeError.invalidTimeRange("历史日期不能设为“进行中”，请补上具体下班时间")
            }
        }
        for pair in zip(sorted, sorted.dropFirst()) {
            let firstEnd = pair.0.end ?? .distantFuture
            if pair.1.start < firstEnd {
                throw WorkTimeError.overlappingSessions(
                    "\(Self.clockText(pair.0.start, calendar: calendar)) 开始的片段与 \(Self.clockText(pair.1.start, calendar: calendar)) 开始的片段时间重叠"
                )
            }
        }
        if let openIndex = sorted.lastIndex(where: { $0.isActive }) {
            let openID = sorted[openIndex].id
            for (otherKey, otherDay) in days where otherKey != key {
                if otherDay.sessions.contains(where: { $0.isActive && $0.id != openID }) {
                    throw WorkTimeError.alreadyWorking
                }
            }
        }

        var day = days[key] ?? WorkDay(dateKey: key)
        day.dateKey = key
        day.sessions = sorted
        days[key] = day
        return day
    }

    private static func clockText(_ date: Date, calendar: Calendar) -> String {
        AppCalendar.formatter("HH:mm", calendar: calendar).string(from: date)
    }

    /// 标记当天已经提醒过目标达成。
    public mutating func markTargetNotified(dayKey: String) {
        var day = days[dayKey] ?? WorkDay(dateKey: dayKey)
        guard !day.targetNotified else { return }
        day.targetNotified = true
        days[dayKey] = day
    }

    public mutating func clearTargetNotified(dayKey: String) {
        guard var day = days[dayKey], day.targetNotified else { return }
        day.targetNotified = false
        days[dayKey] = day
    }

    /// 设置某天的独立目标（`nil` 表示沿用全局目标）。
    public mutating func setTargetOverride(_ seconds: TimeInterval?, dayKey: String) {
        var day = days[dayKey] ?? WorkDay(dateKey: dayKey)
        day.targetSecondsOverride = seconds
        days[dayKey] = day
    }

    public mutating func removeDay(_ key: String) {
        days.removeValue(forKey: key)
    }

    /// 修正某天最早一段打卡的开始时间（例如把今天的首次打卡改成 09:28）。
    ///
    /// 新的开始时间必须落在这天内，且早于该段打卡的结束时间。
    @discardableResult
    public mutating func correctFirstClockInStart(
        ofDayKey key: String,
        to date: Date,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Bool {
        guard AppCalendar.dayKey(for: date, calendar: calendar) == key else { return false }
        guard var day = days[key], let index = day.sessions.indices.min(by: { day.sessions[$0].start < day.sessions[$1].start }) else {
            return false
        }
        if let end = day.sessions[index].end, date >= end {
            return false
        }
        day.sessions[index].start = date
        day.sessions.sort { $0.start < $1.start }
        days[key] = day
        return true
    }

    public mutating func removeAll() {
        days.removeAll()
    }

    /// 某天的目标工时：优先使用当天覆盖值，否则使用全局值。
    public func targetSeconds(forDayKey key: String, settings: Settings) -> TimeInterval {
        days[key]?.targetSecondsOverride ?? settings.dailyTargetSeconds
    }
}
