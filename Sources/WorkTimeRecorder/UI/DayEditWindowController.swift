import AppKit
import Combine
import WorkTimeCore

private struct EditableSession {
    var id: UUID
    var start: Date
    var end: Date
    var isOngoing: Bool
    var startSource: ClockSource
    var endSource: ClockSource?

    init(session: WorkSession) {
        self.id = session.id
        self.start = session.start
        self.end = session.end ?? session.start.addingTimeInterval(3600)
        self.isOngoing = session.end == nil
        self.startSource = session.startSource
        self.endSource = session.endSource
    }

    init(start: Date, end: Date) {
        self.id = UUID()
        self.start = start
        self.end = end
        self.isOngoing = false
        self.startSource = .manualEdit
        self.endSource = .manualEdit
    }

    func makeSession() -> WorkSession {
        WorkSession(
            id: id,
            start: start,
            end: isOngoing ? nil : end,
            startSource: startSource == .manualEdit ? .manual : startSource,
            endSource: isOngoing ? nil : (endSource ?? .manualEdit)
        )
    }
}

@MainActor
final class DayEditWindowController: NSWindowController, NSWindowDelegate {
    private let store: AppStore
    private var selectedDateKey: String
    private var draft: [EditableSession] = []
    private var hasUnsavedChanges = false
    private var isLoadingDraft = false
    private var cancellable: AnyCancellable?

    private let dateLabel = UI.label("", font: Fonts.system(16, .semibold))
    private let weekdayLabel = UI.label("", font: Fonts.system(12), color: .secondaryLabelColor)
    private lazy var previousButton: NSButton = {
        let button = NSButton(title: "‹", target: self, action: #selector(previousDay))
        button.bezelStyle = .rounded
        button.font = Fonts.system(16, .semibold)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.toolTip = "前一天"
        return button
    }()
    private lazy var nextButton: NSButton = {
        let button = NSButton(title: "›", target: self, action: #selector(nextDay))
        button.bezelStyle = .rounded
        button.font = Fonts.system(16, .semibold)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.toolTip = "后一天（→）"
        return button
    }()
    private lazy var todayButton: NSButton = {
        let button = NSButton(title: "今天", target: self, action: #selector(jumpToToday))
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }()

    private let daySummaryLabel = UI.label("", font: Fonts.system(12), color: .secondaryLabelColor)
    private let rowsStack: NSStackView = {
        let stack = UI.verticalStack(spacing: 10, alignment: .leading)
        stack.distribution = .fill
        return stack
    }()
    private lazy var addButton: NSButton = {
        let button = NSButton(title: "＋ 添加一段", target: self, action: #selector(addRow))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = Fonts.system(12, .medium)
        return button
    }()
    private lazy var capMidnightButton = NSButton(title: "下班截到 24:00", target: self, action: #selector(capAtMidnight))
    private lazy var clearButton = NSButton(title: "清空当天记录", target: self, action: #selector(clearDay))
    private lazy var revertButton = NSButton(title: "还原", target: self, action: #selector(revertDraft))
    private lazy var cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
    private lazy var saveButton: NSButton = {
        let button = NSButton(title: "保存修改", target: self, action: #selector(saveTapped))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        button.controlSize = .large
        button.font = Fonts.system(13, .semibold)
        return button
    }()

    private let previewLabel = UI.label("", font: Fonts.system(13, .semibold))
    private let errorLabel = UI.multilineLabel("", font: Fonts.system(11.5), color: Theme.danger)
    private let hintLabel = UI.multilineLabel(
        "提示：跨天加班建议拆成两段（如 9月28日 09:00–24:00、9月29日 00:00–02:00）以便归属对应日期。保存前会自动备份原数据。",
        font: Fonts.system(10.5)
    )

    convenience init(store: AppStore) {
        self.init(store: store, dayKey: AppCalendar.dayKey(for: Date(), calendar: store.calendar))
    }

    init(store: AppStore, dayKey: String) {
        self.store = store
        self.selectedDateKey = dayKey
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "编辑打卡记录"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 420)
        window.contentViewController = nil
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        loadDraft(for: dayKey)
        WindowPlacement.centerOnCurrentScreen(window, force: true)
        cancellable = store.observe { [weak self] in
            guard let self, self.window?.isVisible == true else { return }
            // 只有当天数据真的发生变化、且用户当前没有正在编辑的未保存修改时，才重新载入草稿。
            guard !self.hasUnsavedChanges else { return }
            let currentSessions = store.ledger.day(self.selectedDateKey).orderedSessions
            let draftIDs = self.draft.map { $0.id }
            let sameIDs = currentSessions.map { $0.id } == draftIDs
            if !sameIDs {
                self.loadDraft(for: self.selectedDateKey)
            } else {
                self.refreshSummary()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        if let window, let currentScreen = WindowPlacement.currentScreen(), window.screen != currentScreen {
            WindowPlacement.centerOnCurrentScreen(window, force: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nil)
    }

    func edit(dayKey: String) {
        guard confirmDiscardIfNeeded() else { return }
        loadDraft(for: dayKey)
        showWindow(nil)
    }

    private func buildContent(in window: NSWindow) {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 540))
        window.contentView = root

        // 顶部日期导航
        let dateRow = UI.horizontalStack(spacing: 10, alignment: .centerY)
        dateRow.addArrangedSubview(previousButton)
        dateRow.addArrangedSubview(dateLabel)
        dateRow.addArrangedSubview(weekdayLabel)
        dateRow.addArrangedSubview(nextButton)
        dateRow.addArrangedSubview(todayButton)
        dateRow.addArrangedSubview(UI.flexibleSpace())
        revertButton.bezelStyle = .rounded
        revertButton.controlSize = .small
        dateRow.addArrangedSubview(revertButton)

        let subRow = UI.horizontalStack(spacing: 10, alignment: .centerY)
        subRow.addArrangedSubview(daySummaryLabel)
        subRow.addArrangedSubview(UI.flexibleSpace())

        for button in [addButton, capMidnightButton, clearButton] {
            button.font = Fonts.system(12)
        }
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.contentTintColor = Theme.danger
        capMidnightButton.bezelStyle = .rounded
        capMidnightButton.controlSize = .small
        capMidnightButton.toolTip = "把超出当天 24:00 的下班时间收回到今天 24:00（适合忘记下班跨到半夜的场景）"
        let addRowBar = UI.horizontalStack(spacing: 10, alignment: .centerY)
        addRowBar.addArrangedSubview(addButton)
        addRowBar.addArrangedSubview(capMidnightButton)
        addRowBar.addArrangedSubview(clearButton)
        addRowBar.addArrangedSubview(UI.flexibleSpace())

        // 可滚动行列表
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let documentView = FlippedView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        documentView.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            rowsStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true

        let summaryCard = CardView(padding: 12, spacing: 6)
        UI.fillWidth(previewLabel, in: summaryCard.contentStack)
        UI.fillWidth(errorLabel, in: summaryCard.contentStack)
        summaryCard.setContentHuggingPriority(.required, for: .vertical)
        errorLabel.isHidden = true

        let bottomBar = UI.horizontalStack(spacing: 12, alignment: .centerY)
        bottomBar.addArrangedSubview(UI.flexibleSpace())
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .large
        cancelButton.keyEquivalent = "\u{1b}"
        bottomBar.addArrangedSubview(cancelButton)
        bottomBar.addArrangedSubview(saveButton)
        saveButton.widthAnchor.constraint(equalToConstant: 112).isActive = true

        let stack = UI.verticalStack(spacing: 12, alignment: .leading)
        stack.distribution = .fill
        for child in [dateRow, subRow, addRowBar, scrollView, summaryCard, hintLabel, bottomBar] {
            UI.fillWidth(child, in: stack)
        }
        for fixedView in [dateRow, subRow, addRowBar, summaryCard, hintLabel, bottomBar] {
            fixedView.setContentHuggingPriority(.required, for: .vertical)
            fixedView.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ])
    }

    private func loadDraft(for dayKey: String) {
        selectedDateKey = dayKey
        isLoadingDraft = true
        draft = store.ledger.day(dayKey).orderedSessions.map(EditableSession.init)
        hasUnsavedChanges = false
        isLoadingDraft = false
        rebuildRows()
        refreshSummary()
    }

    private func rebuildRows() {
        rowsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if draft.isEmpty {
            let emptyCard = CardView(padding: 18, cornerRadius: 10, spacing: 6)
            let title = UI.label("这一天还没有打卡记录", font: Fonts.system(13, .semibold), alignment: .center)
            let sub = UI.label("点击下方“添加一段”补录上下班时间", font: Fonts.system(11), color: .secondaryLabelColor, alignment: .center)
            emptyCard.contentStack.addArrangedSubview(title)
            emptyCard.contentStack.addArrangedSubview(sub)
            title.alignment = .center
            sub.alignment = .center
            UI.fillWidth(emptyCard, in: rowsStack)
            emptyCard.setContentHuggingPriority(.required, for: .vertical)
            return
        }

        for (index, item) in draft.enumerated() {
            let card = makeRow(index: index, item: item)
            card.setContentHuggingPriority(.required, for: .vertical)
            card.setContentCompressionResistancePriority(.required, for: .vertical)
            UI.fillWidth(card, in: rowsStack)
        }
        // 用底部弹性占位吸收多余高度，卡片紧贴顶部自然排列
        rowsStack.addArrangedSubview(UI.verticalSpacer())
    }

    private func makeRow(index: Int, item: EditableSession) -> NSView {
        let card = CardView(padding: 12, cornerRadius: 10, spacing: 8)
        card.contentStack.alignment = .leading
        card.setContentHuggingPriority(.required, for: .vertical)

        let line1 = UI.horizontalStack(spacing: 8, alignment: .centerY)
        let number = UI.label("#\(index + 1)", font: Fonts.mono(11, .semibold), color: .secondaryLabelColor)
        number.setContentHuggingPriority(.required, for: .horizontal)

        let startPicker = makeTimePicker(date: item.start, tag: index, isStart: true)
        let dash = UI.label("至", font: Fonts.system(12), color: .secondaryLabelColor)
        dash.setContentHuggingPriority(.required, for: .horizontal)

        let endPicker = makeTimePicker(date: item.end, tag: index, isStart: false)
        endPicker.isEnabled = !item.isOngoing
        endPicker.alphaValue = item.isOngoing ? 0.35 : 1

        let isNextDay = store.calendar.dateComponents([.day], from: dayStartDate(for: item.start), to: item.end).day ?? 0 >= 1
        let nextDayCheck = NSButton(checkboxWithTitle: "次日", target: self, action: #selector(nextDayToggled(_:)))
        nextDayCheck.tag = index
        nextDayCheck.font = Fonts.system(11)
        nextDayCheck.state = isNextDay ? .on : .off
        nextDayCheck.isEnabled = !item.isOngoing
        nextDayCheck.toolTip = "跨午夜下班时勾选（例如次日 01:30）"

        let deleteButton = NSButton(title: "删除", target: self, action: #selector(deleteRow(_:)))
        deleteButton.tag = index
        deleteButton.bezelStyle = .rounded
        deleteButton.controlSize = .small
        deleteButton.font = Fonts.system(11)
        deleteButton.contentTintColor = Theme.danger

        line1.addArrangedSubview(number)
        line1.addArrangedSubview(startPicker)
        line1.addArrangedSubview(makeAdjustStack(tag: index, isStart: true))
        line1.addArrangedSubview(dash)
        line1.addArrangedSubview(endPicker)
        line1.addArrangedSubview(makeAdjustStack(tag: index, isStart: false))
        line1.addArrangedSubview(nextDayCheck)
        line1.addArrangedSubview(UI.flexibleSpace())
        line1.addArrangedSubview(deleteButton)
        UI.fillWidth(line1, in: card.contentStack)

        let line2 = UI.horizontalStack(spacing: 8, alignment: .centerY)
        let netSeconds = item.isOngoing
            ? 0
            : WorkTimeCalculator.workedSeconds(
                ledger: ledgerWithSingle(item),
                dayKey: selectedDateKey,
                now: item.end,
                settings: store.settings,
                calendar: store.calendar
            )
        let metaText = item.isOngoing
            ? "来源：\(item.startSource.displayName) · 正在计时"
            : "净工时 \(DurationFormat.text(netSeconds)) · 来源：\(item.startSource.displayName)"
        let meta = UI.label(metaText, font: Fonts.system(10.5), color: .secondaryLabelColor)
        meta.setContentHuggingPriority(.defaultLow, for: .horizontal)
        line2.addArrangedSubview(meta)
        line2.addArrangedSubview(UI.flexibleSpace())

        let ongoingCheck = NSButton(checkboxWithTitle: "仍在上班（进行中）", target: self, action: #selector(ongoingToggled(_:)))
        ongoingCheck.tag = index
        ongoingCheck.font = Fonts.system(11)
        ongoingCheck.state = item.isOngoing ? .on : .off
        ongoingCheck.isEnabled = selectedDateKey == store.todayKey
        ongoingCheck.toolTip = selectedDateKey == store.todayKey ? "仍在上班，暂不计下班时间" : "只有今天可以设为“进行中”"
        ongoingCheck.setContentHuggingPriority(.required, for: .horizontal)
        line2.addArrangedSubview(ongoingCheck)
        UI.fillWidth(line2, in: card.contentStack)

        return card
    }

    private func ledgerWithSingle(_ item: EditableSession) -> WorkTimeLedger {
        let session = item.makeSession()
        return WorkTimeLedger(days: [selectedDateKey: WorkDay(dateKey: selectedDateKey, sessions: [session])])
    }

    private func dayStartDate(for date: Date) -> Date {
        store.calendar.startOfDay(for: date)
    }

    private func combineTime(onDayOf baseDate: Date, timeSource: Date, plusDays: Int = 0) -> Date {
        let cal = store.calendar
        let base = cal.startOfDay(for: baseDate)
        let hm = cal.dateComponents([.hour, .minute], from: timeSource)
        let anchor = cal.date(byAdding: .day, value: plusDays, to: base) ?? base
        return cal.date(bySettingHour: hm.hour ?? 9, minute: hm.minute ?? 0, second: 0, of: anchor) ?? timeSource
    }

    private func makeTimeColumn(picker: NSDatePicker, tag: Int, isStart: Bool) -> NSView {
        let stack = UI.verticalStack(spacing: 3, alignment: .centerX)
        stack.addArrangedSubview(picker)
        stack.addArrangedSubview(makeAdjustStack(tag: tag, isStart: isStart))
        return stack
    }

    private func makeAdjustStack(tag: Int, isStart: Bool) -> NSView {
        let stack = UI.horizontalStack(spacing: 2, alignment: .centerY)
        for (delta, title) in [(-15, "-15m"), (15, "+15m")] {
            let button = DeltaButton(title: title, delta: delta, target: self, action: isStart ? #selector(adjustStartTime(_:)) : #selector(adjustEndTime(_:)))
            button.tag = tag
            stack.addArrangedSubview(button)
        }
        return stack
    }

    private func makeTimePicker(date: Date, tag: Int, isStart: Bool) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.hourMinute]
        picker.dateValue = date
        picker.tag = tag
        picker.target = self
        picker.action = isStart ? #selector(startTimePicked(_:)) : #selector(endTimePicked(_:))
        picker.widthAnchor.constraint(equalToConstant: 82).isActive = true
        picker.toolTip = isStart ? "上班时间（当天时分，可用上下箭头微调）" : "下班时间（默认当天，跨午夜请勾选右侧“次日”）"
        return picker
    }

    @objc private func startTimePicked(_ sender: NSDatePicker) {
        guard !isLoadingDraft, draft.indices.contains(sender.tag) else { return }
        draft[sender.tag].start = combineTime(onDayOf: draft[sender.tag].start, timeSource: sender.dateValue)
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func endTimePicked(_ sender: NSDatePicker) {
        guard !isLoadingDraft, draft.indices.contains(sender.tag) else { return }
        let current = draft[sender.tag]
        let wasNextDay = (store.calendar.dateComponents([.day], from: dayStartDate(for: current.start), to: current.end).day ?? 0) >= 1
        draft[sender.tag].end = combineTime(onDayOf: current.start, timeSource: sender.dateValue, plusDays: wasNextDay ? 1 : 0)
        draft[sender.tag].endSource = .manualEdit
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func adjustStartTime(_ sender: NSButton) {
        guard let button = sender as? DeltaButton, draft.indices.contains(button.tag) else { return }
        shiftTime(index: button.tag, isStart: true, minutes: button.delta)
    }

    @objc private func adjustEndTime(_ sender: NSButton) {
        guard let button = sender as? DeltaButton, draft.indices.contains(button.tag) else { return }
        shiftTime(index: button.tag, isStart: false, minutes: button.delta)
    }

    private func shiftTime(index: Int, isStart: Bool, minutes: Int) {
        guard draft.indices.contains(index) else { return }
        let interval: TimeInterval = TimeInterval(minutes * 60)
        if isStart {
            let dayStart = dayStartDate(for: draft[index].start)
            let dayEnd = dayStart.addingTimeInterval(24 * 3600 - 60)
            draft[index].start = min(max(draft[index].start.addingTimeInterval(interval), dayStart), dayEnd)
            // 若移动后开始时间晚于结束时间且不是进行中，自动把结束时间同步顺移保持时长
            if !draft[index].isOngoing && draft[index].end <= draft[index].start {
                draft[index].end = min(draft[index].start.addingTimeInterval(3600), dayStart.addingTimeInterval(24 * 3600))
            }
        } else {
            draft[index].end = max(draft[index].start.addingTimeInterval(60), draft[index].end.addingTimeInterval(interval))
            draft[index].endSource = .manualEdit
        }
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func nextDayToggled(_ sender: NSButton) {
        guard draft.indices.contains(sender.tag) else { return }
        let current = draft[sender.tag]
        let baseDay = dayStartDate(for: current.start)
        let currentDayOffset = store.calendar.dateComponents([.day], from: baseDay, to: current.end).day ?? 0
        let targetOffset = sender.state == .on ? max(1, currentDayOffset) : 0
        draft[sender.tag].end = combineTime(onDayOf: current.start, timeSource: current.end, plusDays: targetOffset)
        draft[sender.tag].endSource = .manualEdit
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    private func refreshSummary() {
        guard let date = AppCalendar.date(fromDayKey: selectedDateKey, calendar: store.calendar) else { return }
        dateLabel.stringValue = AppCalendar.dayLabel(date, calendar: store.calendar)
        weekdayLabel.stringValue = AppCalendar.weekdayName(date, calendar: store.calendar)
        let holiday = store.holidaysDictionary(
            for: AppCalendar.dayInterval(forDayKey: selectedDateKey, calendar: store.calendar) ?? DateInterval(start: date, duration: 86400)
        )[selectedDateKey]
        let kind: String
        if let holiday {
            kind = holiday.isOffDay ? "\(holiday.name)（放假）" : "\(holiday.name)（调休补班）"
        } else if AppCalendar.isWeekend(date, calendar: store.calendar) {
            kind = "周末"
        } else {
            kind = "工作日"
        }
        daySummaryLabel.stringValue = "\(selectedDateKey) · \(kind) · 共 \(draft.count) 段"
        revertButton.isEnabled = hasUnsavedChanges
        nextButton.isEnabled = selectedDateKey < store.todayKey

        var tempLedger = WorkTimeLedger(days: store.ledger.days)
        let sessions = draft.map { $0.makeSession() }
        var validationError: String?
        do {
            try tempLedger.replaceDaySessions(ofDayKey: selectedDateKey, sessions: sessions, todayKey: store.todayKey, calendar: store.calendar)
        } catch {
            validationError = error.localizedDescription
        }
        // 额外的友好提示：日期跨天的说明
        if validationError == nil {
            for item in draft where !item.isOngoing && item.end > item.start {
                let endKey = AppCalendar.dayKey(for: item.end, calendar: store.calendar)
                if endKey != selectedDateKey {
                    validationError = "提示：下班时间已跨到 \(endKey)，超过当天 24:00 的部分不会重复计入；建议把第二天凌晨部分单独建段。"
                }
            }
        }

        let interval = AppCalendar.dayInterval(forDayKey: selectedDateKey, calendar: store.calendar)
            ?? DateInterval(start: date, duration: 86400)
        let net = WorkTimeCalculator.workedSeconds(
            ledger: tempLedger,
            in: interval,
            now: store.now,
            settings: store.settings,
            calendar: store.calendar
        )
        previewLabel.stringValue = "保存后当天净工时：\(DurationFormat.text(net))（已自动扣除午休重叠部分）"
        if let validationError {
            errorLabel.isHidden = false
            errorLabel.stringValue = validationError
            let isWarning = validationError.hasPrefix("提示：")
            errorLabel.textColor = isWarning ? Theme.warningText : Theme.danger
            saveButton.isEnabled = isWarning
            saveButton.title = isWarning ? "仍要保存" : "保存修改"
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
            saveButton.isEnabled = true
            saveButton.title = "保存修改"
        }
    }

    // MARK: - Actions

    @objc private func ongoingToggled(_ sender: NSButton) {
        guard draft.indices.contains(sender.tag) else { return }
        draft[sender.tag].isOngoing = sender.state == .on
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func deleteRow(_ sender: NSButton) {
        guard draft.indices.contains(sender.tag) else { return }
        draft.remove(at: sender.tag)
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func addRow() {
        let cal = store.calendar
        guard let dayStart = AppCalendar.date(fromDayKey: selectedDateKey, calendar: cal) else { return }
        let sortedEnds = draft.filter { !$0.isOngoing }.map(\.end).sorted()
        let defaultStart: Date
        let defaultEnd: Date
        if draft.contains(where: { $0.isOngoing }) {
            showInlineWarning("当前已有“进行中”的片段，请先填写它的下班时间再继续添加。")
            return
        } else if let lastEnd = sortedEnds.last {
            defaultStart = cal.date(bySettingHour: cal.component(.hour, from: lastEnd) + 1, minute: 0, second: 0, of: lastEnd)
                ?? lastEnd.addingTimeInterval(3600)
            defaultEnd = defaultStart.addingTimeInterval(2 * 3600)
        } else {
            defaultStart = cal.date(bySettingHour: 9, minute: 0, second: 0, of: dayStart) ?? dayStart
            defaultEnd = cal.date(bySettingHour: 18, minute: 30, second: 0, of: dayStart) ?? defaultStart.addingTimeInterval(9.5 * 3600)
        }
        draft.append(EditableSession(start: defaultStart, end: defaultEnd))
        draft.sort { $0.start < $1.start }
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    private func showInlineWarning(_ message: String) {
        errorLabel.isHidden = false
        errorLabel.stringValue = message
        errorLabel.textColor = Theme.warningText
        errorLabel.superview?.superview?.needsLayout = true
    }

    @objc private func capAtMidnight() {
        guard let dayEnd = AppCalendar.dayInterval(forDayKey: selectedDateKey, calendar: store.calendar)?.end else { return }
        var changed = false
        for index in draft.indices where draft[index].end > dayEnd {
            draft[index].end = dayEnd
            draft[index].isOngoing = false
            draft[index].endSource = .manualEdit
            changed = true
        }
        if changed {
            hasUnsavedChanges = true
            rebuildRows()
            refreshSummary()
        } else {
            showInlineWarning("当天没有超过 24:00 的下班时间，无需截断。")
        }
    }

    @objc private func clearDay() {
        guard !draft.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "清空 \(selectedDateKey) 的全部打卡记录？"
        alert.informativeText = "点击“保存修改”后才会生效，保存前会自动备份原数据文件。"
        alert.addButton(withTitle: "清空（待保存）")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        draft.removeAll()
        hasUnsavedChanges = true
        rebuildRows()
        refreshSummary()
    }

    @objc private func revertDraft() {
        loadDraft(for: selectedDateKey)
    }

    @objc private func previousDay() {
        shiftDay(by: -1)
    }

    @objc private func nextDay() {
        guard selectedDateKey < store.todayKey else { return }
        shiftDay(by: 1)
    }

    @objc private func jumpToToday() {
        guard confirmDiscardIfNeeded() else { return }
        loadDraft(for: store.todayKey)
    }

    private func shiftDay(by offset: Int) {
        guard confirmDiscardIfNeeded() else { return }
        guard let current = AppCalendar.date(fromDayKey: selectedDateKey, calendar: store.calendar),
              let next = store.calendar.date(byAdding: .day, value: offset, to: current) else { return }
        let nextKey = AppCalendar.dayKey(for: next, calendar: store.calendar)
        guard nextKey <= store.todayKey else { return }
        loadDraft(for: nextKey)
    }

    @objc private func cancelTapped() {
        if confirmDiscardIfNeeded() {
            window?.close()
        }
    }

    @objc private func saveTapped() {
        let sessions = draft.map { $0.makeSession() }
        switch store.saveDaySessions(sessions, forDayKey: selectedDateKey) {
        case .success:
            hasUnsavedChanges = false
            loadDraft(for: selectedDateKey)
            window?.close()
        case .failure(let error):
            errorLabel.isHidden = false
            errorLabel.stringValue = error.localizedDescription
            errorLabel.textColor = Theme.danger
            saveButton.isEnabled = true
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmDiscardIfNeeded()
    }

    private func confirmDiscardIfNeeded() -> Bool {
        guard hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "当前日期有尚未保存的修改"
        alert.informativeText = "要先保存再离开吗？"
        alert.addButton(withTitle: "保存并继续")
        alert.addButton(withTitle: "放弃修改")
        alert.addButton(withTitle: "取消")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let sessions = draft.map { $0.makeSession() }
            switch store.saveDaySessions(sessions, forDayKey: selectedDateKey) {
            case .success:
                hasUnsavedChanges = false
                return true
            case .failure(let error):
                errorLabel.isHidden = false
                errorLabel.stringValue = error.localizedDescription
                errorLabel.textColor = Theme.danger
                return false
            }
        }
        return response == .alertSecondButtonReturn
    }
}

private final class DeltaButton: NSButton {
    let delta: Int
    init(title: String, delta: Int, target: AnyObject?, action: Selector) {
        self.delta = delta
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.bezelStyle = .rounded
        self.controlSize = .mini
        self.font = Fonts.system(9.5)
        self.translatesAutoresizingMaskIntoConstraints = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
