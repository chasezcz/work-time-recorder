import AppKit
import Combine
import Foundation
import WorkTimeCore

/// 应用状态中心：负责持久化、自动打卡调度、节假日缓存和统计数据组装。
@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    enum HolidayState: Equatable {
        case idle
        case loading
        case updated(Date)
        case failed(String)
    }

    /// 最近一次自动/手动动作，用于界面上的轻量反馈。
    struct LastEvent: Equatable {
        var message: String
        var date: Date
    }

    @Published private(set) var state: AppState
    @Published private(set) var now: Date = Date()
    @Published private(set) var holidayState: HolidayState = .idle
    @Published private(set) var lastEvent: LastEvent?
    /// 启动时检测到文件损坏并自动恢复备份的提示。
    @Published private(set) var dataRecoveryMessage: String?

    let persistence: StatePersisting
    let fileStore: StateFileStore
    private let holidayService: HolidayService
    private let screenMonitor: ScreenLockMonitor
    private var tickTimer: Timer?
    private var isStarted = false
    private var isLoadingHolidays = false
    private var holidayFailureBackoffUntil: Date?
    /// 演示模式下禁止写盘，避免演示数据污染真实记录。
    private(set) var isDemoMode = false
    /// 尚未落盘的被修改/删除日期键集合（用于 SQLite 按天增量写入）。
    private var dirtyDayKeys: Set<String> = []
    private var deletedDayKeys: Set<String> = []
    private var dirtyMetadata = false

    /// 时区口径：默认北京时间，可在设置里切换为跟随系统。
    var timeZone: TimeZone { state.settings.timeZone }

    var calendar: Calendar { AppCalendar.calendar(timeZone: timeZone) }

    init(
        persistence: StatePersisting? = nil,
        fileStore: StateFileStore? = nil,
        holidayService: HolidayService = HolidayService(),
        screenMonitor: ScreenLockMonitor = ScreenLockMonitor()
    ) {
        let store: StatePersisting
        if let persistence {
            store = persistence
        } else if let fileStore {
            // 显式传入 fileStore 的调用方（自检、演示、单元测试）一律以该 JSON 文件为存储，绝不触碰真实 SQLite 库。
            store = fileStore
        } else {
            store = StateDatabaseStore()
        }
        self.persistence = store
        if let fileStore {
            self.fileStore = fileStore
        } else if let dbStore = store as? StateDatabaseStore {
            self.fileStore = StateFileStore(directoryURL: dbStore.directoryURL)
        } else if let fsStore = store as? StateFileStore {
            self.fileStore = fsStore
        } else {
            self.fileStore = StateFileStore()
        }

        self.holidayService = holidayService
        self.screenMonitor = screenMonitor
        self.state = store.load()

        if let dbStore = store as? StateDatabaseStore {
            if let backup = dbStore.lastMigrationBackupURL {
                self.dataRecoveryMessage = "已将历史数据迁移到本地 SQLite 数据库，原数据文件已备份为 \(backup.lastPathComponent)。"
            } else if let message = dbStore.lastRecoveryMessage {
                self.dataRecoveryMessage = message
            }
        } else if let backup = self.fileStore.lastCorruptBackupURL {
            self.dataRecoveryMessage = "数据文件曾损坏，已备份到 \(backup.lastPathComponent) 后重新启动，可在设置中查看备份。"
        }
    }

    // MARK: - 生命周期

    func start() {
        guard !isStarted else { return }
        isStarted = true

        applyActivationPolicy()
        if isDemoMode { return }

        NotificationService.shared.requestAuthorizationIfNeeded()
        screenMonitor.onUnlock = { [weak self] unlockedAt, lockedAt in
            Task { @MainActor in self?.handleBecameActive(unlockedAt: unlockedAt, lockedAt: lockedAt) }
        }
        screenMonitor.onLock = { [weak self] lockedAt in
            Task { @MainActor in self?.handleScreenLocked(at: lockedAt) }
        }
        screenMonitor.start()

        startTicking()
        tick()

        // 启动安全修复：修正旧版本跨天收口 Bug 导致的跨天超界结束时间（先自动备份，不改其他字段）。
        var startupLedger = state.ledger
        let repairedCount = startupLedger.repairAutoRolloverOverruns(calendar: calendar)
        if repairedCount > 0 {
            fileStore.backupExistingState(label: "before-rollover-repair")
            updateLedger(startupLedger)
            setLastEvent("已自动修正 \(repairedCount) 条历史跨天收口记录（原数据已备份）")
            persist()
        }
        // 启动时若仍有历史未结束的片段，收口到它自己所属那一天的次日 0 点（不自动续到今天，避免开机虚增工时）。
        reconcileCrossDaySession(at: Date())

        // 启动时刷新缺失或过期的节假日缓存，失败时有本地缓存与冷却兜底。
        Task { [weak self] in
            await self?.refreshMissingOrStaleHolidays()
        }
    }

    private func startTicking() {
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    func tick() {
        let newNow = Date()
        // 每 30 秒或跨分钟时才触发一次 now 更新（驱动界面文案与倒计时），减少无意义的 Display Cycle 刷新。
        let minuteBucket = Int(newNow.timeIntervalSince1970) / 30
        let oldBucket = Int(now.timeIntervalSince1970) / 30
        if minuteBucket != oldBucket {
            now = newNow
        }
        reconcileActiveSessionOnTick(at: newNow, lockStartedAt: screenMonitor.lockedAt)
        checkTargetReminder()
    }

    // MARK: - 派生状态

    var settings: Settings { state.settings }
    var ledger: WorkTimeLedger { state.ledger }

    var todayKey: String { AppCalendar.dayKey(for: now, calendar: calendar) }

    /// “今天”的时间轴窗口：从自动上班时间门槛（默认 04:00）直到次日同一时刻。
    var todayWorkdayWindow: DateInterval {
        workdayWindow(forDayKey: todayKey)
    }

    /// 指定自然日（按 dayKey 对应日期 00:00）对应的“工作日时间轴窗口”：startHour 起 24 小时。
    func workdayWindow(forDayKey key: String) -> DateInterval {
        guard let dayDate = AppCalendar.date(fromDayKey: key, calendar: calendar) else {
            return todayWorkdayWindowFallback
        }
        return AppCalendar.dayWindow(
            anchoredOn: dayDate,
            startHour: state.settings.autoClockInHour,
            startMinute: state.settings.autoClockInMinute,
            calendar: calendar
        )
    }

    private var todayWorkdayWindowFallback: DateInterval {
        AppCalendar.dayWindow(
            anchoredOn: now,
            startHour: state.settings.autoClockInHour,
            startMinute: state.settings.autoClockInMinute,
            calendar: calendar
        )
    }

    /// 时间轴窗口文字，例如 `04:00 → 次日 04:00`。
    var workdayWindowText: String {
        workdayWindowText(for: todayWorkdayWindow)
    }

    func workdayWindowText(for window: DateInterval) -> String {
        let formatter = AppCalendar.formatter("HH:mm", calendar: calendar)
        return "\(formatter.string(from: window.start)) → 次日 \(formatter.string(from: window.end))"
    }

    var activeEntry: (dateKey: String, session: WorkSession)? { state.ledger.activeEntry() }

    var isWorking: Bool { state.ledger.isWorking }

    var canUndoClockOut: Bool {
        state.ledger.canUndoClockOut(onDayKey: todayKey, now: now, calendar: calendar)
    }

    var todayWorkedSeconds: TimeInterval {
        WorkTimeCalculator.workedSeconds(
            ledger: state.ledger,
            dayKey: todayKey,
            now: now,
            settings: state.settings,
            calendar: calendar
        )
    }

    /// 今天扣除的午休时长（只统计与打卡时间重叠的部分）。
    var todayLunchSeconds: TimeInterval {
        guard let interval = AppCalendar.dayInterval(forDayKey: todayKey, calendar: calendar) else { return 0 }
        return WorkTimeCalculator.breakSeconds(
            ledger: state.ledger,
            in: interval,
            now: now,
            settings: state.settings,
            calendar: calendar
        )
    }

    var todayTargetSeconds: TimeInterval {
        // 休息日与周期统计保持同一口径：未手动指定当天目标时目标为 0（不显示“未达标”）。
        if state.ledger.day(todayKey).targetSecondsOverride != nil {
            return state.ledger.targetSeconds(forDayKey: todayKey, settings: state.settings)
        }
        return todayIsOffDay ? 0 : state.settings.dailyTargetSeconds
    }

    var todayProgress: Double {
        guard todayTargetSeconds > 0 else { return todayWorkedSeconds > 0 ? 1 : 0 }
        return min(1, todayWorkedSeconds / todayTargetSeconds)
    }

    var remainingSeconds: TimeInterval { max(0, todayTargetSeconds - todayWorkedSeconds) }

    var todayDay: WorkDay { state.ledger.day(todayKey) }

    var todaySessions: [WorkSession] { todayDay.orderedSessions }

    var hasTodayRecords: Bool { !todayDay.sessions.isEmpty }

    var todayHoliday: HolidayDay? { currentHolidayIndex[todayKey] }

    var todayIsOffDay: Bool {
        if let holiday = todayHoliday { return holiday.isOffDay }
        return AppCalendar.isWeekend(now, calendar: calendar)
    }

    var todayHasCustomTarget: Bool { todayDay.targetSecondsOverride != nil }

    var statusTitle: String {
        if isWorking {
            return activeEntry?.dateKey == todayKey ? "上班中" : "上班中 · 跨天"
        }
        if hasTodayRecords {
            if todayTargetSeconds > 0 && todayWorkedSeconds >= todayTargetSeconds { return "已达标" }
            return "已下班"
        }
        if todayIsOffDay { return "休息日" }
        return "未打卡"
    }

    var statusSubtitle: String {
        if isWorking {
            guard todayTargetSeconds > 0 else { return "今日无工时目标，按实际情况记录" }
            return remainingSeconds > 0
                ? "距离目标还差 \(DurationFormat.text(remainingSeconds))"
                : "今日目标已完成，超额 \(DurationFormat.text(todayWorkedSeconds - todayTargetSeconds))"
        }
        if hasTodayRecords {
            if todayTargetSeconds > 0 && todayWorkedSeconds < todayTargetSeconds {
                return "今日累计 \(DurationFormat.text(todayWorkedSeconds))（还差 \(DurationFormat.text(remainingSeconds))）"
            }
            return "今日累计 \(DurationFormat.text(todayWorkedSeconds))"
        }
        if todayIsOffDay {
            return todayHoliday.map { "\($0.name) · 今天休息，加班可手动打卡" } ?? "周末休息，加班可手动打卡"
        }
        return "等待上班打卡（解锁会自动打卡）"
    }

    var dayTitle: String {
        let day = AppCalendar.dayLabel(now, calendar: calendar)
        let weekday = AppCalendar.weekdayName(now, calendar: calendar)
        return "\(day) \(weekday)"
    }

    /// 状态栏右侧文字（仅在 `showTimeInMenuBar == true` 时显示），固定 `0h05m` 结构避免宽度跳动。
    var menuBarText: String {
        guard settings.showTimeInMenuBar else { return "" }
        return DurationFormat.menuBar(todayWorkedSeconds)
    }

    var dataFileURL: URL { (persistence as? StateDatabaseStore)?.databaseFileURL ?? fileStore.fileURL }

    private var currentHolidayIndex: [String: HolidayDay] {
        let year = calendar.component(.year, from: now)
        return state.holidayIndex(countryCode: state.settings.holidayCountryCode, years: [year - 1, year, year + 1])
    }

    func holidaysDictionary(for interval: DateInterval) -> [String: HolidayDay] {
        holidayIndex(for: interval)
    }

    // MARK: - 打卡动作

    func clockIn(source: ClockSource = .manual) {
        let date = Date()
        now = date
        var ledger = state.ledger
        do {
            try ledger.clockIn(at: date, source: source, calendar: calendar)
            updateLedger(ledger)
            setLastEvent(source == .manual ? "已打上班卡 \(Self.timeText(date, timeZone: timeZone))" : "已自动记录上班 \(Self.timeText(date, timeZone: timeZone))")
            persist()
            tick()
        } catch {
            setLastEvent("上班打卡失败：\(error.localizedDescription)")
        }
    }

    func clockOut(source: ClockSource = .manual) {
        let date = Date()
        now = date
        var ledger = state.ledger
        do {
            try ledger.clockOut(at: date, source: source, calendar: calendar)
            updateLedger(ledger)
            setLastEvent(source == .manual ? "已打下班卡 \(Self.timeText(date, timeZone: timeZone))" : "已自动记录下班 \(Self.timeText(date, timeZone: timeZone))")
            persist()
            tick()
            if source == .manual && state.settings.showClockOutCelebration {
                ClockOutCelebrationPresenter.shared.celebrate(workedSeconds: todayWorkedSeconds)
            }
        } catch {
            setLastEvent("下班打卡失败：\(error.localizedDescription)")
        }
    }

    /// 撤回最近一次下班打卡，用于“回来加班”。
    func undoLastClockOut() {
        var ledger = state.ledger
        let date = Date()
        do {
            _ = try ledger.undoLastClockOut(onDayKey: todayKey, now: date, calendar: calendar)
            updateLedger(ledger)
            setLastEvent("已撤销下班，恢复上班中")
            persist()
            tick()
        } catch {
            setLastEvent("撤销失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 自动打卡

    /// 解锁或唤醒后：
    /// 1. 若之前锁屏期间正在上班且满足“离席下班”条件，按锁屏时刻补下班（不把睡眠/通勤算成工时）；
    /// 2. 若当天还没打过卡，或刚才那段是“自动下班/离席下班”且现在已过门槛并再次解锁，则自动开始新一段上班。
    private func handleBecameActive(unlockedAt: Date = Date(), lockedAt: Date? = nil) {
        let date = unlockedAt
        now = date

        var ledger = state.ledger
        var changed = false

        // 先处理本次锁屏对应的补下班（用真实锁屏时刻作为下班点），再做跨天兜底收口。
        if let lockedAt,
           let outcome = AutoClockPolicy.lockAwayClockOut(
               lockStartedAt: lockedAt,
               unlockedAt: date,
               ledger: ledger,
               settings: state.settings,
               calendar: calendar
           ) {
            do {
                try ledger.clockOut(at: outcome.end, source: outcome.source, calendar: calendar)
                updateLedger(ledger)
                changed = true
                let label = outcome.source == .autoLock ? "锁屏时已达目标自动下班" : "长时间离席按锁屏时间补下班"
                setLastEvent("\(label) \(Self.timeText(outcome.end, timeZone: timeZone))")
            } catch {
                NSLog("[WorkTimeRecorder] 离席补下班失败：%@", String(describing: error))
            }
        }

        // 仍未结束的跨天片段（如跨天处理未命中时）收口到它所属那一天的次日 00:00。
        reconcileCrossDaySession(at: date)

        let dayInterval = AppCalendar.dayInterval(forDayKey: todayKey, calendar: calendar)
            ?? DateInterval(start: date, duration: 86400)
        let holidays = holidayIndex(for: dayInterval)
        if AutoClockPolicy.shouldAutoClockIn(
            settings: state.settings,
            ledger: state.ledger,
            now: date,
            holidays: holidays,
            allowAfterAutomaticClockOut: true,
            calendar: calendar
        ) {
            var latest = state.ledger
            do {
                try latest.clockIn(at: date, source: .autoUnlock, calendar: calendar)
                updateLedger(latest)
                setLastEvent("已自动记录上班 \(Self.timeText(date, timeZone: timeZone))（解锁）")
                changed = true
            } catch {
                NSLog("[WorkTimeRecorder] 自动上班失败：%@", String(describing: error))
            }
        }
        if changed { persist() }
        tick()
    }

    /// 锁屏或休眠瞬间：若已达标立即按锁屏时间记录下班；否则等待解锁时根据离席时长决定是否补下班。
    private func handleScreenLocked(at date: Date = Date()) {
        now = date
        reconcileCrossDaySession(at: date)

        guard AutoClockPolicy.shouldAutoClockOut(
            settings: state.settings,
            ledger: state.ledger,
            now: date,
            calendar: calendar
        ) else { return }

        var ledger = state.ledger
        do {
            try ledger.clockOut(at: date, source: .autoLock, calendar: calendar)
            updateLedger(ledger)
            setLastEvent("工时已达标，锁屏自动记录下班 \(Self.timeText(date, timeZone: timeZone))")
            persist()
            NotificationService.shared.notify(
                title: "已自动记录下班",
                body: "今天已工作 \(DurationFormat.text(todayWorkedSeconds))，锁屏时间已记为下班。回来加班可以在菜单里点“撤销下班”。",
                identifier: "auto-clock-out-\(todayKey)"
            )
            if state.settings.showClockOutCelebration {
                ClockOutCelebrationPresenter.shared.celebrate(workedSeconds: todayWorkedSeconds)
            }
        } catch {
            NSLog("[WorkTimeRecorder] 自动下班失败：%@", String(describing: error))
        }
    }

    /// 定时心跳收口：锁屏时按离席规则立即在锁屏时刻下班；通宵未锁屏跨过午夜时自动切分续段。
    private func reconcileActiveSessionOnTick(at date: Date, lockStartedAt: Date?) {
        switch AutoClockPolicy.reconcileOnTick(
            ledger: state.ledger,
            now: date,
            lockStartedAt: lockStartedAt,
            settings: state.settings,
            calendar: calendar
        ) {
        case .none:
            return
        case .closeAt(let end, let source):
            var ledger = state.ledger
            do {
                try ledger.clockOut(at: end, source: source, calendar: calendar)
                updateLedger(ledger)
                if source == .autoLockAway {
                    setLastEvent("长时间离席自动记录下班 \(Self.timeText(end, timeZone: timeZone))（按锁屏时刻）")
                    if !isDemoMode {
                        NotificationService.shared.notify(
                        title: "已按离席时间自动记录下班",
                        body: "检测到你已离开电脑较久，已把下班时间记为锁屏时刻 \(Self.timeText(end, timeZone: timeZone))。若已回来工作，可在面板点击“撤销下班”。",
                        identifier: "lock-away-clock-out-\(todayKey)"
                    )
                    }
                } else {
                    setLastEvent("已自动记录下班 \(Self.timeText(end, timeZone: timeZone))")
                }
                persist()
            } catch {
                NSLog("[WorkTimeRecorder] 定时收口下班失败：%@", String(describing: error))
            }
        case .continueAcrossMidnight:
            var ledger = state.ledger
            if ledger.rolloverActiveSessionContinuingIntoNewDay(at: date, calendar: calendar) != nil {
                updateLedger(ledger)
                setLastEvent("已跨零点：昨天的打卡记至 24:00，今天从 00:00 继续计时")
                persist()
            }
        }
    }

    /// 启动/解锁时的兜底收口：把仍属于过去自然日的未结束片段收口到其自身那天的次日 00:00，不续到今天。
    @discardableResult
    private func reconcileCrossDaySession(at date: Date) -> String? {
        var ledger = state.ledger
        guard let closedKey = ledger.closeCrossDayActiveSession(at: date, calendar: calendar) else { return nil }
        updateLedger(ledger)
        setLastEvent("已自动收口 \(closedKey) 的跨天打卡（记至当天 24:00）")
        persist()
        return closedKey
    }

    /// 工时达标时发一次系统通知。
    private func checkTargetReminder() {
        guard !isDemoMode else { return }
        guard AutoClockPolicy.shouldNotifyTargetReached(
            settings: state.settings,
            ledger: state.ledger,
            now: now,
            calendar: calendar
        ) else { return }

        var ledger = state.ledger
        ledger.markTargetNotified(dayKey: todayKey)
        updateLedger(ledger)
        persist()

        NotificationService.shared.notify(
            title: "工时目标已完成 🎉",
            body: "今天已工作 \(DurationFormat.text(todayWorkedSeconds))，可以下班啦。",
            identifier: "target-reached-\(todayKey)"
        )
    }

    // MARK: - 记录编辑与补录

    /// 保存某一天的打卡片段（补录、改上下班时间、删除、改进行中）。
    /// 保存前自动备份现有数据文件，写入失败不会破坏原文件。
    @discardableResult
    func saveDaySessions(_ sessions: [WorkSession], forDayKey key: String) -> Result<Void, Error> {
        var ledger = state.ledger
        do {
            try ledger.replaceDaySessions(ofDayKey: key, sessions: sessions, todayKey: todayKey, calendar: calendar)
            fileStore.backupExistingState(label: "before-edit-\(key)")
            var nextLedger = ledger
            if sessions.isEmpty, nextLedger.day(key).targetSecondsOverride == nil {
                nextLedger.removeDay(key)
            }
            updateLedger(nextLedger)
            let count = sessions.count
            setLastEvent(count == 0 ? "已清空 \(key) 的打卡记录（已备份原数据）" : "已保存 \(key) 的 \(count) 段打卡记录")
            persist()
            tick()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    // MARK: - 设置

    func updateSettings(_ mutate: (inout Settings) -> Void) {
        var settings = state.settings
        mutate(&settings)
        settings.normalize()
        state.settings = settings
        dirtyMetadata = true
        applyActivationPolicy()
        persist()
        tick()
    }

    /// 根据设置与当前可见主窗口状态同步 Dock 图标显隐。
    func applyActivationPolicy() {
        ActivationPolicy.reconcile(settings: state.settings)
    }

    /// 修正某天首次打卡时间，用于补录/纠正上班时间。
    @discardableResult
    func correctFirstClockIn(ofDayKey key: String, to date: Date) -> Bool {
        var ledger = state.ledger
        guard ledger.correctFirstClockInStart(ofDayKey: key, to: date, calendar: calendar) else {
            setLastEvent("修正失败：新的时间需要早于下班时间，且在同一天内")
            return false
        }
        fileStore.backupExistingState(label: "before-edit-\(key)")
        updateLedger(ledger)
        let label = AppCalendar.formatter("HH:mm", calendar: calendar).string(from: date)
        setLastEvent("已把 \(AppCalendar.dayLabel(date, calendar: calendar)) 的首次打卡修正为 \(label)")
        persist()
        tick()
        return true
    }

    func setDailyTarget(hours: Double) {
        updateSettings { $0.dailyTargetSeconds = max(60, min(hours, 24) * 3600) }
    }

    func setTodayTarget(hours: Double?) {
        setTarget(hours: hours, forDayKey: todayKey)
    }

    func setTarget(hours: Double?, forDayKey key: String) {
        var ledger = state.ledger
        ledger.setTargetOverride(hours.map { max(0.5, min($0, 24)) * 3600 }, dayKey: key)
        updateLedger(ledger)
        persist()
        tick()
    }

    func resetAllData() {
        fileStore.backupExistingState(label: "before-clear")
        var ledger = WorkTimeLedger()
        ledger.removeAll()
        updateLedger(ledger)
        persist()
        setLastEvent("已清空全部打卡数据（清空前已自动备份）")
        tick()
    }

    /// 仅用于 `--demo` 与截图：替换内存状态，不写入磁盘。
    func applyDemoState(_ newState: AppState) {
        isDemoMode = true
        dirtyDayKeys.removeAll()
        deletedDayKeys.removeAll()
        dirtyMetadata = false
        state = newState
        tick()
    }

    /// App 退出前强制保存并写一份快照。
    func flushOnExit() {
        guard !isDemoMode else { return }
        do {
            try persistence.save(state)
            persistence.flushSnapshot(state)
            dirtyDayKeys.removeAll()
            deletedDayKeys.removeAll()
            dirtyMetadata = false
        } catch {
            NSLog("[WorkTimeRecorder] 退出落盘失败：%@", String(describing: error))
        }
    }

    func revealDataFileInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileStore.fileURL])
    }

    // MARK: - 节假日

    func holidays(countryCode: String? = nil, year: Int) -> [HolidayDay] {
        state.holidays(countryCode: countryCode ?? settings.holidayCountryCode, year: year)
    }

    func lastHolidayRefresh(year: Int) -> Date? {
        state.lastHolidayRefresh[HolidayDay.cacheKey(countryCode: settings.holidayCountryCode, year: year)]
    }

    /// 拉取指定年份的节假日并写入缓存；不传年份时刷新今年与明年。
    /// 手动触发时忽略退避冷却，但同一时间只允许一个刷新任务在跑。
    func refreshHolidays(years: [Int]? = nil) async {
        await performHolidayRefresh(years: years ?? currentAndNextYears(), respectBackoff: false)
    }

    /// 启动时只拉取“本地缓存缺失或超过 24 小时未更新”的年份；失败进入 1 小时退避，不反复重试拖慢启动。
    func refreshMissingOrStaleHolidays() async {
        guard let interval = currentYearInterval() else { return }
        let years = yearsSpanned(by: interval)
        let staleYears = years.filter { year in
            let key = HolidayDay.cacheKey(countryCode: settings.holidayCountryCode, year: year)
            let days = state.holidays[key] ?? []
            let last = state.lastHolidayRefresh[key] ?? .distantPast
            return days.isEmpty || Date().timeIntervalSince(last) > 24 * 3600
        }
        guard !staleYears.isEmpty else { return }
        await performHolidayRefresh(years: staleYears, respectBackoff: true)
    }

    private func currentAndNextYears() -> [Int] {
        let year = calendar.component(.year, from: Date())
        return [year, year + 1]
    }

    private func currentYearInterval() -> DateInterval? {
        AppCalendar.interval(for: .year, containing: Date(), calendar: calendar)
    }

    private func performHolidayRefresh(years: [Int], respectBackoff: Bool) async {
        guard !isLoadingHolidays else { return }
        if respectBackoff, let until = holidayFailureBackoffUntil, Date() < until {
            return
        }
        isLoadingHolidays = true
        defer { isLoadingHolidays = false }

        let countryCode = settings.holidayCountryCode
        let targetYears = Array(Set(years)).sorted()
        holidayState = .loading

        var successCount = 0
        var errors: [String] = []

        for year in targetYears {
            let key = HolidayDay.cacheKey(countryCode: countryCode, year: year)
            do {
                let days = try await holidayService.fetch(year: year, countryCode: countryCode)
                var newState = state
                newState.holidays[key] = days
                newState.lastHolidayRefresh[key] = Date()
                state = newState
                dirtyMetadata = true
                successCount += 1
            } catch {
                errors.append("\(year) 年：\(error.localizedDescription)")
            }
        }

        if successCount > 0 {
            holidayFailureBackoffUntil = nil
            persist()
            holidayState = .updated(Date())
        } else {
            holidayFailureBackoffUntil = Date().addingTimeInterval(3600)
            holidayState = .failed(errors.joined(separator: "；"))
        }
    }

    /// 缓存缺失时才拉取（供分析窗口按年份懒加载）。
    func ensureHolidaysLoaded(forInterval interval: DateInterval) {
        let missing = yearsSpanned(by: interval).filter { holidays(year: $0).isEmpty }
        guard !missing.isEmpty else { return }
        Task { await performHolidayRefresh(years: missing, respectBackoff: true) }
    }

    func yearsSpanned(by interval: DateInterval) -> [Int] {
        let startYear = calendar.component(.year, from: interval.start)
        let lastMoment = calendar.date(byAdding: .second, value: -1, to: interval.end) ?? interval.end
        let endYear = calendar.component(.year, from: lastMoment)
        return Array(Set([startYear, endYear])).sorted()
    }

    func holidayIndex(for interval: DateInterval) -> [String: HolidayDay] {
        state.holidayIndex(countryCode: settings.holidayCountryCode, years: yearsSpanned(by: interval))
    }

    // MARK: - 统计与导出

    /// `offset` 为相对当前周期的偏移，0 表示当前周期。
    func periodStats(granularity: PeriodGranularity, offset: Int = 0) -> PeriodStats {
        let current = AppCalendar.interval(for: granularity, containing: now, calendar: calendar)
        let interval = AppCalendar.interval(current, shiftedBy: granularity, offset: offset, calendar: calendar)
        return Analytics.periodStats(
            ledger: state.ledger,
            settings: state.settings,
            granularity: granularity,
            containing: interval.start,
            now: now,
            holidays: holidayIndex(for: interval),
            calendar: calendar
        )
    }

    func exportInterval(for preset: ExportPreset) -> DateInterval {
        preset.interval(ledger: state.ledger, now: now, calendar: calendar)
    }

    func sessionsCSV(preset: ExportPreset) -> String {
        let interval = exportInterval(for: preset)
        return CSVExport.sessionsCSV(
            ledger: state.ledger,
            settings: state.settings,
            interval: interval,
            now: now,
            holidays: holidayIndex(for: interval),
            calendar: calendar
        )
    }

    func summaryCSV(preset: ExportPreset) -> String {
        let interval = exportInterval(for: preset)
        return CSVExport.dailySummaryCSV(
            ledger: state.ledger,
            settings: state.settings,
            interval: interval,
            now: now,
            holidays: holidayIndex(for: interval),
            calendar: calendar
        )
    }

    /// 导出预览：按与统计一致的“自然日 + 净工时（扣午休）”口径汇总。
    func exportPreview(preset: ExportPreset) -> (days: Int, sessions: Int, workedSeconds: TimeInterval) {
        let interval = exportInterval(for: preset)
        let sessions = state.ledger.sessions(in: interval, now: now, calendar: calendar)
        let worked = WorkTimeCalculator.workedSeconds(
            ledger: state.ledger,
            in: interval,
            now: now,
            settings: state.settings,
            calendar: calendar
        )
        let dayKeys = Set(sessions.map(\.dateKey))
        return (dayKeys.count, sessions.count, worked)
    }

    // MARK: - 内部工具

    private func setLastEvent(_ message: String) {
        lastEvent = LastEvent(message: message, date: Date())
    }

    /// 订阅状态变化（界面层使用，回调在主线程下一次循环触发）。
    func observe(_ handler: @escaping () -> Void) -> AnyCancellable {
        var scheduled = false
        return objectWillChange
            .sink { _ in
                guard !scheduled else { return }
                scheduled = true
                DispatchQueue.main.async {
                    scheduled = false
                    handler()
                }
            }
    }

    /// 更新账本并自动记录本次改动的日期键（对比新旧 day 对象，增量写库只写变化的那几天）。
    private func updateLedger(_ newLedger: WorkTimeLedger) {
        let oldDays = state.ledger.days
        let newDays = newLedger.days
        for (key, day) in newDays where oldDays[key] != day {
            dirtyDayKeys.insert(key)
            deletedDayKeys.remove(key)
        }
        for key in oldDays.keys where newDays[key] == nil {
            dirtyDayKeys.remove(key)
            deletedDayKeys.insert(key)
        }
        state.ledger = newLedger
    }

    private func persist() {
        guard !isDemoMode else { return }
        do {
            try persistence.saveIncremental(
                state,
                changedDays: dirtyDayKeys,
                deletedDays: deletedDayKeys,
                metadataChanged: dirtyMetadata
            )
            dirtyDayKeys.removeAll()
            deletedDayKeys.removeAll()
            dirtyMetadata = false
        } catch {
            NSLog("[WorkTimeRecorder] SQLite 保存失败，尝试兜底 JSON 写入：%@", String(describing: error))
            do {
                try fileStore.save(state)
                dirtyDayKeys.removeAll()
                deletedDayKeys.removeAll()
                dirtyMetadata = false
            } catch {
                NSLog("[WorkTimeRecorder] 兜底 JSON 保存也失败：%@", String(describing: error))
            }
        }
    }

    private static func timeText(_ date: Date, timeZone: TimeZone) -> String {
        AppCalendar.formatter("HH:mm", calendar: AppCalendar.calendar(timeZone: timeZone)).string(from: date)
    }
}
