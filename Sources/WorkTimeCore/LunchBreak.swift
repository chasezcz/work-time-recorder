import Foundation

/// 午休时段设置。
///
/// 默认 12:00 – 13:30，可在设置里开关与自定义；午休时段不计入工时。
public struct LunchBreak: Codable, Equatable, Sendable {
    public static let defaultStartMinutes = 12 * 60
    public static let defaultEndMinutes = 13 * 60 + 30

    /// 是否启用午休。
    public var isEnabled: Bool
    /// 从当天 00:00 起算的分钟数。
    public var startMinutes: Int
    public var endMinutes: Int

    public init(
        isEnabled: Bool = true,
        startMinutes: Int = LunchBreak.defaultStartMinutes,
        endMinutes: Int = LunchBreak.defaultEndMinutes
    ) {
        self.isEnabled = isEnabled
        self.startMinutes = startMinutes
        self.endMinutes = endMinutes
    }

    public var durationMinutes: Int { max(0, endMinutes - startMinutes) }

    public var isValid: Bool {
        startMinutes >= 0 && endMinutes <= 24 * 60 && endMinutes > startMinutes
    }

    /// `12:00 – 13:30`
    public var displayText: String {
        "\(Self.timeText(startMinutes)) – \(Self.timeText(endMinutes))"
    }

    /// `1 小时 30 分`
    public var durationText: String {
        DurationFormat.text(TimeInterval(durationMinutes * 60))
    }

    public static func timeText(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    public mutating func normalize() {
        startMinutes = min(max(startMinutes, 0), 24 * 60)
        endMinutes = min(max(endMinutes, 0), 24 * 60)
        if !isValid {
            startMinutes = Self.defaultStartMinutes
            endMinutes = Self.defaultEndMinutes
        }
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case startMinutes
        case endMinutes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = LunchBreak()
        isEnabled = (try? container.decode(Bool.self, forKey: .isEnabled)) ?? defaults.isEnabled
        startMinutes = (try? container.decode(Int.self, forKey: .startMinutes)) ?? defaults.startMinutes
        endMinutes = (try? container.decode(Int.self, forKey: .endMinutes)) ?? defaults.endMinutes
        normalize()
    }
}

/// 工时口径计算：把午休时段从打卡时长里扣掉。
public enum WorkTimeCalculator {
    /// 某天的午休区间（未启用或设置无效时返回 nil）。
    public static func lunchInterval(
        forDayKey key: String,
        lunch: LunchBreak,
        calendar: Calendar = AppCalendar.calendar()
    ) -> DateInterval? {
        guard lunch.isEnabled, lunch.durationMinutes > 0 else { return nil }
        guard let day = AppCalendar.dayInterval(forDayKey: key, calendar: calendar) else { return nil }
        guard let start = calendar.date(
            bySettingHour: lunch.startMinutes / 60,
            minute: lunch.startMinutes % 60,
            second: 0,
            of: day.start
        ), let end = calendar.date(
            bySettingHour: lunch.endMinutes / 60,
            minute: lunch.endMinutes % 60,
            second: 0,
            of: day.start
        ) else { return nil }
        guard end > start else { return nil }
        return DateInterval(start: start, end: min(end, day.end))
    }

    /// 区间内被午休占用的时长（只统计与打卡时间重叠的部分）。
    public static func breakSeconds(
        ledger: WorkTimeLedger,
        in interval: DateInterval,
        now: Date,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> TimeInterval {
        guard settings.lunchBreak.isEnabled, settings.lunchBreak.durationMinutes > 0 else { return 0 }
        let breaks = breakIntervals(
            in: interval,
            lunch: settings.lunchBreak,
            calendar: calendar
        )
        guard !breaks.isEmpty else { return 0 }
        let grossInsideLunch = mergedOverlapSeconds(
            sessions: sessionIntervals(ledger: ledger, in: interval, now: now),
            against: breaks
        )
        return grossInsideLunch
    }

    /// 从账本中提取与区间相交且非零的 `(start, end)` 片段列表（一次遍历，不重复展开天数）。
    public static func sessionIntervals(
        ledger: WorkTimeLedger,
        in interval: DateInterval,
        now: Date
    ) -> [(start: Date, end: Date)] {
        var result: [(start: Date, end: Date)] = []
        result.reserveCapacity(64)
        for day in ledger.days.values {
            for session in day.sessions {
                let effectiveEnd = min(session.end ?? now, now)
                let start = max(session.start, interval.start)
                let end = min(effectiveEnd, interval.end)
                if end > start {
                    result.append((start, end))
                }
            }
        }
        result.sort { $0.start < $1.start }
        return result
    }

    /// 计算一组休息区间（内部先合并重叠休息段）与已排序打卡片段的总重叠秒数：双指针 O(n + m)。
    static func mergedOverlapSeconds(
        sessions: [(start: Date, end: Date)],
        against breakIntervals: [DateInterval]
    ) -> TimeInterval {
        guard !sessions.isEmpty, !breakIntervals.isEmpty else { return 0 }
        let breaks = mergeIntervals(breakIntervals)
        var total: TimeInterval = 0
        var bi = 0
        for s in sessions {
            while bi < breaks.count && breaks[bi].end <= s.start {
                bi += 1
            }
            var j = bi
            while j < breaks.count && breaks[j].start < s.end {
                let overlapStart = max(s.start, breaks[j].start)
                let overlapEnd = min(s.end, breaks[j].end)
                if overlapEnd > overlapStart {
                    total += overlapEnd.timeIntervalSince(overlapStart)
                }
                j += 1
            }
        }
        return total
    }

    private static func mergeIntervals(_ intervals: [DateInterval]) -> [DateInterval] {
        guard !intervals.isEmpty else { return [] }
        let sorted = intervals.sorted { $0.start < $1.start }
        var merged: [DateInterval] = [sorted[0]]
        for next in sorted.dropFirst() {
            if next.start <= merged[merged.count - 1].end {
                let last = merged[merged.count - 1]
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, next.end))
            } else {
                merged.append(next)
            }
        }
        return merged
    }

    private static func breakIntervals(
        in interval: DateInterval,
        lunch: LunchBreak,
        calendar: Calendar
    ) -> [DateInterval] {
        guard lunch.isEnabled, lunch.durationMinutes > 0 else { return [] }
        var result: [DateInterval] = []
        var dayStart = calendar.startOfDay(for: interval.start)
        while dayStart < interval.end {
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else { break }
            if let ls = calendar.date(bySettingHour: lunch.startMinutes / 60, minute: lunch.startMinutes % 60, second: 0, of: dayStart),
               let le = calendar.date(bySettingHour: lunch.endMinutes / 60, minute: lunch.endMinutes % 60, second: 0, of: dayStart),
               le > ls {
                let start = max(ls, interval.start)
                let end = min(le, interval.end, dayStart.addingTimeInterval(nextDay.timeIntervalSince(dayStart)))
                if end > start {
                    result.append(DateInterval(start: start, end: end))
                }
            }
            dayStart = nextDay
        }
        return result
    }

    /// 区间内的净工时 = 打卡时长 − 与午休重叠的时长。
    public static func workedSeconds(
        ledger: WorkTimeLedger,
        in interval: DateInterval,
        now: Date,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> TimeInterval {
        let sessions = sessionIntervals(ledger: ledger, in: interval, now: now)
        let gross = sessions.reduce(0) { $0 + ($1.end.timeIntervalSince($1.start)) }
        guard settings.lunchBreak.isEnabled else { return gross }
        let breaks = breakIntervals(in: interval, lunch: settings.lunchBreak, calendar: calendar)
        guard !breaks.isEmpty else { return gross }
        let deducted = mergedOverlapSeconds(sessions: sessions, against: breaks)
        return max(0, gross - deducted)
    }

    /// 某天的净工时。
    public static func workedSeconds(
        ledger: WorkTimeLedger,
        dayKey: String,
        now: Date,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> TimeInterval {
        guard let interval = AppCalendar.dayInterval(forDayKey: dayKey, calendar: calendar) else { return 0 }
        return workedSeconds(ledger: ledger, in: interval, now: now, settings: settings, calendar: calendar)
    }
}



extension WorkTimeCalculator {
    /// 预计达标时刻：从 `now` 起按非午休时间累计 `remainingSeconds` 净工时（自动跳过今天/明天的午休）。
    public static func estimatedTargetDate(
        now: Date,
        remainingSeconds: TimeInterval,
        settings: Settings,
        calendar: Calendar = AppCalendar.calendar()
    ) -> Date? {
        guard remainingSeconds > 0 else { return nil }
        var lunchIntervals: [DateInterval] = []
        let startDay = calendar.startOfDay(for: now)
        for offset in 0...3 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: startDay),
                  let lunch = lunchInterval(
                      forDayKey: AppCalendar.dayKey(for: day, calendar: calendar),
                      lunch: settings.lunchBreak,
                      calendar: calendar
                  ) else { continue }
            lunchIntervals.append(lunch)
        }
        lunchIntervals.sort { $0.start < $1.start }

        var remaining = remainingSeconds
        let step: TimeInterval = 60
        var cursor = now
        let limit = now.addingTimeInterval(72 * 3600)
        while cursor < limit {
            if let currentLunch = lunchIntervals.first(where: { $0.start <= cursor && cursor < $0.end }) {
                cursor = currentLunch.end
                continue
            }
            var stepEnd = cursor.addingTimeInterval(step)
            if let upcomingLunch = lunchIntervals.first(where: { $0.start >= cursor && $0.start < stepEnd }) {
                stepEnd = upcomingLunch.start
            }
            let segment = stepEnd.timeIntervalSince(cursor)
            if remaining <= segment {
                let rawTarget = cursor.addingTimeInterval(remaining)
                let elapsed = rawTarget.timeIntervalSince(now)
                return now.addingTimeInterval(max(step, ceil(elapsed / 60) * 60))
            }
            remaining -= segment
            cursor = stepEnd
        }
        return limit
    }
}
