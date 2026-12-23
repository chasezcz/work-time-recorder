import AppKit
import Combine
import WorkTimeCore

/// 统计页：周期切换、汇总卡片、图表与每日明细。
@MainActor
final class StatisticsViewController: NSViewController {
    private let store: AppStore
    private var offset = 0 {
        didSet {
            if offset > 0 { offset = 0 }
        }
    }
    private var cancellable: AnyCancellable?
    private var presentObserver: NSObjectProtocol?

    private lazy var granularityControl: NSSegmentedControl = {
        let control = NSSegmentedControl(
            labels: PeriodGranularity.allCases.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(granularityChanged(_:))
        )
        control.selectedSegment = 1
        control.translatesAutoresizingMaskIntoConstraints = false
        return control
    }()

    private lazy var previousButton = makeStepperButton(symbol: "chevron.left", action: #selector(previousPeriod))
    private lazy var nextButton = makeStepperButton(symbol: "chevron.right", action: #selector(nextPeriod))
    private let periodLabel = UI.label("", font: Fonts.system(15, .semibold))
    private lazy var todayButton: NSButton = {
        let button = NSButton(title: "回到今天", target: self, action: #selector(resetPeriod))
        button.isBordered = false
        button.contentTintColor = Theme.accent
        button.font = Fonts.system(12, .medium)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    private let workedCard = StatCardView(title: "累计工时", symbol: "clock", tint: Theme.accent)
    private let targetCard = StatCardView(title: "目标工时", symbol: "target", tint: Theme.teal)
    private let completionCard = StatCardView(title: "完成度", symbol: "chart.line.uptrend.xyaxis", tint: Theme.teal)
    private let overtimeCard = StatCardView(title: "加班时长", symbol: "flame", tint: Theme.warning)

    private let chartTitleLabel = UI.label("", font: Fonts.system(13, .semibold))
    private let chartView = BarChartView()
    private let timelineView = DayTimelineView()
    private let timelineStack = UI.verticalStack(spacing: 6)
    private let dayListStack = UI.verticalStack(spacing: 0)
    private let dayListHint = UI.label("", font: Fonts.system(11), color: .secondaryLabelColor)

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()

        let controls = UI.horizontalStack(spacing: 10, alignment: .centerY)
        controls.addArrangedSubview(granularityControl)
        controls.addArrangedSubview(previousButton)
        controls.addArrangedSubview(periodLabel)
        controls.addArrangedSubview(nextButton)
        controls.addArrangedSubview(todayButton)
        controls.addArrangedSubview(UI.flexibleSpace())

        root.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            controls.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            granularityControl.widthAnchor.constraint(equalToConstant: 250),
            periodLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)
        ])

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 14),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let documentView = FlippedView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        let content = UI.verticalStack(spacing: 16)
        content.alignment = .leading
        documentView.addSubview(content)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 2),
            content.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -20),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            documentView.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.heightAnchor)
        ])

        let cardsRow = makeCardsRow()
        let chartCard = makeChartCard()
        let dayListCard = makeDayListCard()
        for section in [cardsRow, chartCard, dayListCard] {
            addFullWidth(section, to: content)
            section.setContentHuggingPriority(.defaultHigh, for: .vertical)
        }

        // 滚动区高度大于内容时，由这块空白吸收多余高度，避免明细卡被纵向拉长。
        let bottomSpacer = NSView()
        bottomSpacer.translatesAutoresizingMaskIntoConstraints = false
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        bottomSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        content.addArrangedSubview(bottomSpacer)

        view = root
        refresh()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        cancellable = observeWhileVisible(store: store) { [weak self] in
            self?.refresh()
        }
        presentObserver = NotificationCenter.default.addObserver(forName: .workTimeWindowDidPresent, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.view.window?.isVisible == true && !self.view.isHidden else { return }
                self.refresh()
            }
        }
    }

    // MARK: - 构建

    private func makeCardsRow() -> NSView {
        let row = UI.horizontalStack(spacing: 12, alignment: .top)
        row.distribution = .fillEqually
        row.addArrangedSubview(workedCard)
        row.addArrangedSubview(targetCard)
        row.addArrangedSubview(completionCard)
        row.addArrangedSubview(overtimeCard)
        return row
    }

    private func makeChartCard() -> NSView {
        let card = CardView(padding: 14, spacing: 10)
        addFullWidth(chartTitleLabel, to: card.contentStack)

        chartView.translatesAutoresizingMaskIntoConstraints = false
        chartView.heightAnchor.constraint(equalToConstant: 250).isActive = true
        addFullWidth(chartView, to: card.contentStack)

        timelineView.translatesAutoresizingMaskIntoConstraints = false
        timelineView.heightAnchor.constraint(equalToConstant: 46).isActive = true
        addFullWidth(timelineView, to: card.contentStack)
        addFullWidth(timelineStack, to: card.contentStack)
        return card
    }

    private func makeDayListCard() -> NSView {
        let card = CardView(padding: 14, spacing: 8)
        let header = UI.horizontalStack(spacing: 8, alignment: .centerY)
        header.addArrangedSubview(UI.label("每日明细", font: Fonts.system(13, .semibold)))
        header.addArrangedSubview(UI.label("（点击某一行可补录/修改当天打卡）", font: Fonts.system(10.5), color: .secondaryLabelColor))
        header.addArrangedSubview(UI.flexibleSpace())
        header.addArrangedSubview(dayListHint)
        addFullWidth(header, to: card.contentStack)
        addFullWidth(dayListStack, to: card.contentStack)
        return card
    }

    private func addFullWidth(_ child: NSView, to stack: NSStackView) {
        UI.fillWidth(child, in: stack)
    }

    private func makeStepperButton(symbol: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.image = UI.symbolImage(symbol, size: 12, weight: .semibold)
        button.isBordered = false
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    // MARK: - 刷新

    private var granularity: PeriodGranularity {
        let index = max(0, min(granularityControl.selectedSegment, PeriodGranularity.allCases.count - 1))
        return PeriodGranularity.allCases[index]
    }

    func refreshFromShow() {
        guard isViewLoaded else { return }
        refresh()
    }

    private func refresh() {
        guard isViewLoaded else { return }
        let stats = store.periodStats(granularity: granularity, offset: offset)
        store.ensureHolidaysLoaded(forInterval: stats.interval)

        periodLabel.stringValue = AppCalendar.describe(stats.interval, granularity: granularity)
        todayButton.isHidden = offset == 0
        nextButton.isHidden = offset == 0

        let breakCaption = stats.totalBreakSeconds > 0 ? "已扣午休 \(DurationFormat.text(stats.totalBreakSeconds))" : "打卡 \(stats.activeDayCount) 天"
        workedCard.update(value: DurationFormat.text(stats.totalWorkedSeconds), caption: breakCaption)
        targetCard.update(value: DurationFormat.text(stats.totalTargetSeconds), caption: "\(stats.requiredDayCount) 个应出勤日")
        completionCard.update(
            value: "\(Int((stats.completionRatio * 100).rounded()))%",
            caption: stats.isTargetReached
                ? "已达标"
                : "还差 \(DurationFormat.text(max(0, stats.totalTargetSeconds - stats.totalWorkedSeconds)))"
        )
        overtimeCard.update(
            value: DurationFormat.text(stats.overtimeSeconds),
            caption: stats.activeDayCount > 0 ? "平均每天 \(DurationFormat.text(stats.averageSecondsPerActiveDay))" : "暂无记录"
        )

        let isDay = granularity == .day
        let selectedDayKey = stats.days.first?.dateKey ?? store.todayKey
        let isSelectedToday = selectedDayKey == store.todayKey
        todayButton.title = granularity == .day ? "回到今天" : "回到当前周期"
        todayButton.toolTip = "回到当前周期（快捷键 ⇧⌘T）"
        chartTitleLabel.stringValue = isDay
            ? "\(isSelectedToday ? "今天" : AppCalendar.dayLabel(stats.days.first?.date ?? store.now, calendar: store.calendar))时间轴（\(store.workdayWindowText(for: store.workdayWindow(forDayKey: selectedDayKey)))）"
            : granularity.chartTitle
        chartView.isHidden = isDay
        timelineView.isHidden = !isDay
        timelineStack.isHidden = !isDay

        if isDay {
            let window = store.workdayWindow(forDayKey: selectedDayKey)
            let entries = store.ledger.sessions(in: window, now: store.now, calendar: store.calendar)
            timelineView.calendar = store.calendar
            timelineView.interval = window
            timelineView.segments = entries.map { (start: $0.start, end: $0.end) }
            rebuildTimelineRows(entries)
        } else {
            chartView.onSelectIndex = { [weak self] index in
                guard let self, index >= 0, index < stats.buckets.count else { return }
                let bucket = stats.buckets[index]
                if granularity == .week || granularity == .month {
                    self.jumpToDay(key: bucket.id)
                }
            }
            chartView.toolTip = (granularity == .week || granularity == .month) ? "点击任意柱子查看当天明细" : nil
            chartView.data = stats.buckets.map { bucket in
                let regular = bucket.targetSeconds > 0 ? min(bucket.workedSeconds, bucket.targetSeconds) : bucket.workedSeconds
                return BarChartDatum(
                    title: bucket.title,
                    regularHours: regular / 3600,
                    overtimeHours: max(0, bucket.workedSeconds - regular) / 3600,
                    targetHours: bucket.targetHours,
                    isCurrent: bucket.isCurrent,
                    isOffDay: bucket.isOffDay
                )
            }
        }

        rebuildDayList(stats)
    }

    private var lastTimelineSignature = ""

    private func rebuildTimelineRows(_ entries: [(dateKey: String, session: WorkSession, start: Date, end: Date)]) {
        let signature = entries.map { "\($0.session.id.uuidString)-\(Int($0.start.timeIntervalSince1970))-\(Int($0.end.timeIntervalSince1970))" }.joined(separator: "|") + "-\(Int(store.now.timeIntervalSince1970) / 30)"
        guard signature != lastTimelineSignature else { return }
        lastTimelineSignature = signature
        timelineStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !entries.isEmpty else {
            addFullWidth(
                UI.label("这一天没有打卡记录", font: Fonts.system(12), color: .tertiaryLabelColor),
                to: timelineStack
            )
            return
        }
        for entry in entries {
            let row = UI.horizontalStack(spacing: 10, alignment: .centerY)
            let icon = NSImageView()
            icon.image = UI.symbolImage(entry.session.startSource.symbolName, size: 11)
            icon.contentTintColor = entry.session.startSource.tintColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true

            let session = entry.session
            let dayEnd = AppCalendar.dayInterval(forDayKey: entry.dateKey, calendar: store.calendar)?.end
            let endStr: String
            if session.end == nil && entry.end >= store.now.addingTimeInterval(-1) {
                endStr = "进行中"
            } else if entry.end == dayEnd {
                endStr = "24:00"
            } else {
                endStr = UI.time(entry.end, calendar: store.calendar)
            }
            let range = "\(UI.time(entry.start, calendar: store.calendar)) – \(endStr)"
            let source = session.endSource.map { "· \($0.shortName)" } ?? "· 进行中"
            row.addArrangedSubview(icon)
            let net = WorkTimeCalculator.workedSeconds(
                ledger: WorkTimeLedger(days: [entry.dateKey: WorkDay(dateKey: entry.dateKey, sessions: [session])]),
                in: DateInterval(start: entry.start, end: entry.end),
                now: store.now,
                settings: store.settings,
                calendar: store.calendar
            )
            row.addArrangedSubview(UI.label(range, font: Fonts.mono(12)))
            row.addArrangedSubview(UI.label(source, font: Fonts.system(11), color: .secondaryLabelColor))
            row.addArrangedSubview(UI.flexibleSpace())
            row.addArrangedSubview(
                UI.label(DurationFormat.text(net) + "（净）", font: Fonts.mono(12, .medium), alignment: .right)
            )
            addFullWidth(row, to: timelineStack)
        }
    }

    private var lastDayListSignature = ""

    private func rebuildDayList(_ stats: PeriodStats) {
        let rowsToCheck = granularity == .day ? stats.days : stats.days.filter { $0.hasRecords || $0.isFuture == false }
        let signature = rowsToCheck.map { "\($0.dateKey):\(Int($0.workedSeconds / 60)):\($0.sessionCount):\(Int($0.targetSeconds)):\($0.isFuture)" }.joined(separator: "|")
        guard signature != lastDayListSignature else { return }
        lastDayListSignature = signature
        dayListStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let rows = granularity == .day ? stats.days : stats.days.filter { $0.hasRecords || $0.isFuture == false }
        let missing = stats.days.filter { !$0.hasRecords && !$0.isOffDay && !$0.isFuture }.count
        dayListHint.stringValue = missing > 0 ? "有 \(missing) 个工作日没有打卡记录" : ""

        guard !rows.isEmpty else {
            addFullWidth(
                UI.label("当前周期还没有打卡记录", font: Fonts.system(12), color: .tertiaryLabelColor),
                to: dayListStack
            )
            return
        }

        for (index, day) in rows.enumerated() {
            addFullWidth(makeDayRow(day), to: dayListStack)
            if index != rows.count - 1 {
                UI.fillWidth(UI.separatorLine(), in: dayListStack)
            }
        }
    }

    private func makeDayRow(_ day: DayStat) -> NSView {
        let row = UI.horizontalStack(spacing: 12, alignment: .centerY)

        let left = UI.verticalStack(spacing: 2)
        let titleRow = UI.horizontalStack(spacing: 6)
        titleRow.addArrangedSubview(UI.label(AppCalendar.dayLabel(day.date, calendar: store.calendar), font: Fonts.system(12.5, .medium)))
        titleRow.addArrangedSubview(UI.label(AppCalendar.weekdayName(day.date, calendar: store.calendar), font: Fonts.system(11), color: .secondaryLabelColor))
        if let holiday = day.holidayName {
            titleRow.addArrangedSubview(makeBadge(holiday, color: Theme.warningText))
        }
        left.addArrangedSubview(titleRow)
        left.addArrangedSubview(
            UI.label(
                day.firstClockIn.map { "\(UI.time($0, calendar: store.calendar)) 上班" } ?? "—",
                font: Fonts.system(10),
                color: .tertiaryLabelColor
            )
        )

        let status = dayStatus(day)

        row.addArrangedSubview(left)
        row.addArrangedSubview(UI.flexibleSpace())
        row.addArrangedSubview(UI.label(day.sessionCount > 0 ? "\(day.sessionCount) 段" : "", font: Fonts.system(11), color: .secondaryLabelColor, alignment: .right))
        let worked = UI.label(DurationFormat.text(day.workedSeconds), font: Fonts.mono(12.5, .medium), alignment: .right)
        worked.widthAnchor.constraint(equalToConstant: 110).isActive = true
        row.addArrangedSubview(worked)
        let target = UI.label(day.targetSeconds > 0 ? "/ \(DurationFormat.text(day.targetSeconds))" : "", font: Fonts.system(10.5), color: .tertiaryLabelColor, alignment: .right)
        target.widthAnchor.constraint(equalToConstant: 100).isActive = true
        row.addArrangedSubview(target)
        let statusLabel = UI.label(status.text, font: Fonts.system(11, .medium), color: status.color, alignment: .right)
        statusLabel.widthAnchor.constraint(equalToConstant: 78).isActive = true
        row.addArrangedSubview(statusLabel)

        let wrapper = DayRowButtonView(dayKey: day.dateKey)
        wrapper.target = self
        wrapper.action = #selector(dayRowClicked(_:))
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.toolTip = "点击编辑或补录 \(day.dateKey) 的打卡记录"
        row.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -6)
        ])
        return wrapper
    }

    @objc private func dayRowClicked(_ sender: DayRowButtonView) {
        (NSApp.delegate as? AppActions)?.showDayEditor(dayKey: sender.dayKey)
    }

    private func jumpToDay(key: String) {
        guard let targetDate = AppCalendar.date(fromDayKey: key, calendar: store.calendar) else { return }
        let currentInterval = AppCalendar.interval(for: .day, containing: store.now, calendar: store.calendar)
        let targetInterval = AppCalendar.interval(for: .day, containing: targetDate, calendar: store.calendar)
        let daysDiff = store.calendar.dateComponents([.day], from: currentInterval.start, to: targetInterval.start).day ?? 0
        offset = daysDiff
        granularityControl.selectedSegment = PeriodGranularity.allCases.firstIndex(of: .day) ?? 0
        refresh()
    }

    private func makeBadge(_ text: String, color: NSColor) -> NSView {
        let badge = StatusPillView()
        badge.text = text
        badge.tint = color
        return badge
    }

    private func dayStatus(_ day: DayStat) -> (text: String, color: NSColor) {
        if day.isFuture { return ("未开始", .tertiaryLabelColor) }
        if !day.hasRecords { return (day.isOffDay ? "休息" : "无记录", .tertiaryLabelColor) }
        if day.targetSeconds == 0 { return ("休息日加班", Theme.teal) }
        return day.workedSeconds >= day.targetSeconds ? ("已达标", Theme.teal) : ("未达标", Theme.warningText)
    }

    // MARK: - 动作

    @objc private func granularityChanged(_ sender: NSSegmentedControl) {
        offset = 0
        refresh()
    }

    @objc private func previousPeriod() {
        offset = max(offset - 1, -600)
        refresh()
    }

    @objc private func nextPeriod() {
        offset = min(offset + 1, 0)
        refresh()
    }

    @objc private func resetPeriod() {
        offset = 0
        refresh()
    }
}


/// 可点击的整行明细视图（鼠标悬停时轻量高亮）。
@MainActor
final class DayRowButtonView: NSView {
    let dayKey: String
    weak var target: AnyObject?
    var action: Selector?
    private var tracking: NSTrackingArea?

    init(dayKey: String) {
        self.dayKey = dayKey
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        layer?.cornerRadius = 6
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }

    override func mouseDown(with event: NSEvent) {
        if let target, let action {
            _ = (target as? NSObject)?.perform(action, with: self)
        }
    }
}
