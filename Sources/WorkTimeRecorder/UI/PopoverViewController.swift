import AppKit
import WorkTimeCore

/// 点击状态栏图标后弹出的快速面板。
@MainActor
final class PopoverViewController: NSViewController {
    private let store: AppStore
    private weak var actions: AppActions?

    // 头部
    private let dateLabel = UI.label("", font: Fonts.system(15, .semibold))
    private let offDayLabel = StatusPillView()
    private let holidayLabel = UI.label("", font: Fonts.system(10, .medium), color: Theme.warningText)
    private let demoBadge = StatusPillView()
    private let statusPill = StatusPillView()
    private lazy var moreButton: NSButton = {
        let button = NSButton(title: "···", target: self, action: #selector(showQuickMenu(_:)))
        button.isBordered = false
        button.font = Fonts.system(15, .bold)
        button.contentTintColor = .secondaryLabelColor
        button.translatesAutoresizingMaskIntoConstraints = false
        button.toolTip = "更多快捷操作（也可右键点击菜单栏图标）"
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }()

    // 进度卡
    private let ringView = ProgressRingView()
    private let ringValueLabel = UI.label("--", font: Fonts.rounded(16, .semibold), alignment: .center)
    private let ringCaptionLabel = UI.label("尚未打卡", font: Fonts.system(10), color: .secondaryLabelColor, alignment: .center)
    private let targetRow = InfoRowView(title: "今日目标")
    private let secondRow = InfoRowView(title: "剩余")
    private let estimateRow = InfoRowView(title: "预计下班")
    private let lunchRow = InfoRowView(title: "午休扣除")

    // 打卡
    private lazy var clockInButton = ActionButton(title: "上班打卡", symbol: "sun.max.fill", style: .primary, target: self, action: #selector(clockInTapped))
    private lazy var clockOutButton = ActionButton(title: "下班打卡", symbol: "moon.stars.fill", style: .primary, target: self, action: #selector(clockOutTapped))
    private lazy var undoButton = ActionButton(title: "撤销下班", symbol: "arrow.uturn.backward", style: .secondary, target: self, action: #selector(undoTapped))

    private lazy var targetMenuButton: NSButton = {
        let button = NSButton(title: "今日目标", target: self, action: #selector(showTargetMenu(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = Fonts.system(11, .medium)
        button.image = UI.symbolImage("target", size: 11, weight: .medium)
        button.imagePosition = .imageLeading
        button.contentTintColor = Theme.accent
        button.toolTip = "点击为“今天”单独设置工时目标（不影响其他日期）"
        return button
    }()

    // 今日记录
    private let recordHeaderLabel = UI.label("今日记录", font: Fonts.system(12, .semibold), color: .labelColor)
    private let recordCountLabel = UI.label("", font: Fonts.system(11), color: .secondaryLabelColor)
    private let sessionStack = UI.verticalStack(spacing: 6)
    private lazy var editTodayButton: NSButton = {
        let button = NSButton(title: "编辑 / 补录", target: self, action: #selector(editTodayTapped))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = Fonts.system(11)
        button.image = UI.symbolImage("pencil", size: 10, weight: .medium)
        button.imagePosition = .imageLeading
        button.toolTip = "修改上下班时间、删除错误片段或补录今天的打卡（保存前自动备份）"
        return button
    }()

    // 轻量反馈条
    private let feedbackLabel = UI.label("", font: Fonts.system(11, .medium), color: Theme.accent, alignment: .center)

    /// 弹出模态框时临时把 popover 设为常驻，避免编辑过程中面板自动收起。
    var onModalStateChange: ((Bool) -> Void)?
    var onRequestClose: (() -> Void)?

    private lazy var analysisButton = FooterButton(title: "统计", symbol: "chart.bar.xaxis", target: self, action: #selector(showAnalysis))
    private lazy var settingsButton = FooterButton(title: "设置", symbol: "gearshape", target: self, action: #selector(showSettings))
    private lazy var quitButton = FooterButton(title: "退出", symbol: "power", target: self, action: #selector(quitApp))

    init(store: AppStore, actions: AppActions?) {
        self.store = store
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()

        let stack = UI.verticalStack(spacing: 12)
        stack.alignment = .leading
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 348),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.contentPadding),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.contentPadding),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: Metrics.contentPadding),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Metrics.contentPadding)
        ])

        buildHeader(into: stack)
        buildStatusCard(into: stack)
        buildActionRow(into: stack)
        buildRecordSection(into: stack)
        UI.fillWidth(feedbackLabel, in: stack)
        UI.fillWidth(separator(), in: stack)
        buildFooter(into: stack)

        view = root
        refresh()
    }

    /// 在内容真正变化后计算一次尺寸（绝不在 viewDidLayout 回调里重入修改约束，避免布局死循环）。
    private var pendingSizeUpdate = false

    private func updatePreferredContentSizeIfNeeded() {
        guard isViewLoaded, !pendingSizeUpdate else { return }
        pendingSizeUpdate = true
        // 延后到下一轮 RunLoop 执行，绝不在 refresh()/布局回调中同步调用 layoutSubtreeIfNeeded 重入约束引擎。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingSizeUpdate = false
            guard self.view.window != nil else { return }
            let target = self.view.fittingSize
            if abs(self.preferredContentSize.width - target.width) > 0.5 || abs(self.preferredContentSize.height - target.height) > 0.5 {
                self.preferredContentSize = target
            }
        }
    }

    // MARK: - 构建

    private func buildHeader(into stack: NSStackView) {
        let row = UI.horizontalStack(spacing: 8, alignment: .centerY)
        let left = UI.verticalStack(spacing: 4)
        UI.fillWidth(dateLabel, in: left)
        let badges = UI.horizontalStack(spacing: 6)
        offDayLabel.text = "休息日"
        offDayLabel.tint = .secondaryLabelColor
        demoBadge.text = "演示数据"
        demoBadge.tint = Theme.warningText
        badges.addArrangedSubview(demoBadge)
        badges.addArrangedSubview(offDayLabel)
        badges.addArrangedSubview(holidayLabel)
        left.addArrangedSubview(badges)
        row.addArrangedSubview(left)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        row.addArrangedSubview(UI.flexibleSpace())
        row.addArrangedSubview(statusPill)
        row.addArrangedSubview(moreButton)
        UI.fillWidth(row, in: stack)
    }

    private func buildStatusCard(into stack: NSStackView) {
        let card = CardView(padding: 14, spacing: 8)
        let row = UI.horizontalStack(spacing: 16, alignment: .centerY)

        let ringContainer = NSView()
        ringContainer.translatesAutoresizingMaskIntoConstraints = false
        ringContainer.addSubview(ringView)
        ringContainer.addSubview(ringValueLabel)
        ringContainer.addSubview(ringCaptionLabel)
        NSLayoutConstraint.activate([
            ringView.widthAnchor.constraint(equalToConstant: 94),
            ringView.heightAnchor.constraint(equalToConstant: 94),
            ringContainer.widthAnchor.constraint(equalToConstant: 94),
            ringContainer.heightAnchor.constraint(equalToConstant: 94),
            ringView.leadingAnchor.constraint(equalTo: ringContainer.leadingAnchor),
            ringView.trailingAnchor.constraint(equalTo: ringContainer.trailingAnchor),
            ringView.topAnchor.constraint(equalTo: ringContainer.topAnchor),
            ringView.bottomAnchor.constraint(equalTo: ringContainer.bottomAnchor),
            ringValueLabel.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
            ringCaptionLabel.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
            ringValueLabel.centerYAnchor.constraint(equalTo: ringContainer.centerYAnchor, constant: -8),
            ringCaptionLabel.topAnchor.constraint(equalTo: ringValueLabel.bottomAnchor, constant: 2)
        ])

        let info = UI.verticalStack(spacing: 8)
        UI.fillWidth(targetRow, in: info)
        UI.fillWidth(secondRow, in: info)
        UI.fillWidth(estimateRow, in: info)
        UI.fillWidth(lunchRow, in: info)
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(ringContainer)
        row.addArrangedSubview(info)
        UI.fillWidth(row, in: card.contentStack)
        UI.fillWidth(card, in: stack)
    }

    private func buildActionRow(into stack: NSStackView) {
        let row = UI.horizontalStack(spacing: 8)
        row.distribution = .fillEqually
        row.addArrangedSubview(clockInButton)
        row.addArrangedSubview(clockOutButton)
        row.addArrangedSubview(undoButton)
        UI.fillWidth(row, in: stack)
        UI.fillWidth(targetMenuButton, in: stack)
    }

    private func buildRecordSection(into stack: NSStackView) {
        let header = UI.horizontalStack(spacing: 8, alignment: .centerY)
        header.addArrangedSubview(recordHeaderLabel)
        header.addArrangedSubview(recordCountLabel)
        header.addArrangedSubview(UI.flexibleSpace())
        header.addArrangedSubview(editTodayButton)
        UI.fillWidth(header, in: stack)
        UI.fillWidth(sessionStack, in: stack)
    }

    private func buildFooter(into stack: NSStackView) {
        let footer = UI.horizontalStack(spacing: 8, alignment: .centerY)
        footer.distribution = .fillEqually
        footer.addArrangedSubview(analysisButton)
        footer.addArrangedSubview(settingsButton)
        footer.addArrangedSubview(quitButton)
        UI.fillWidth(footer, in: stack)
    }

    private func separator() -> NSView {
        UI.separatorLine()
    }

    // MARK: - 刷新

    func refresh() {
        guard isViewLoaded else { return }
        dateLabel.stringValue = store.dayTitle
        offDayLabel.isHidden = !store.todayIsOffDay
        demoBadge.isHidden = !store.isDemoMode
        holidayLabel.isHidden = store.todayHoliday == nil
        holidayLabel.stringValue = store.todayHoliday?.name ?? ""

        if store.isWorking {
            statusPill.text = store.activeEntry?.dateKey == store.todayKey ? "上班中" : "上班中 · 跨天"
            statusPill.tint = Theme.accent
        } else if store.hasTodayRecords {
            statusPill.text = store.todayTargetSeconds > 0 && store.todayWorkedSeconds >= store.todayTargetSeconds ? "已达标" : "已下班"
            statusPill.tint = store.todayTargetSeconds > 0 && store.todayWorkedSeconds >= store.todayTargetSeconds
                ? Theme.teal
                : Theme.warning
        } else {
            statusPill.text = store.todayIsOffDay ? "休息日" : "未打卡"
            statusPill.tint = .secondaryLabelColor
        }

        ringView.progress = store.todayProgress
        let hasRecord = store.hasTodayRecords || store.isWorking
        ringValueLabel.stringValue = hasRecord ? DurationFormat.menuBar(store.todayWorkedSeconds) : "未打卡"
        ringValueLabel.font = hasRecord ? Fonts.rounded(16, .semibold) : Fonts.system(13, .medium)
        ringCaptionLabel.stringValue = hasRecord ? "净工时" : "解锁自动打卡"
        ringView.toolTip = "今日完成度 \(Int((store.todayProgress * 100).rounded()))% · 净工时（扣除午休后）"

        targetRow.value = store.todayTargetSeconds > 0
            ? DurationFormat.text(store.todayTargetSeconds) + (store.todayHasCustomTarget ? "*" : "")
            : "无（休息日）"
        targetRow.toolTip = store.todayHasCustomTarget ? "今天单独设置了目标（带 * 号），可点击上方目标按钮恢复默认" : "目标工时口径，可在设置中修改每日默认目标"

        if store.isWorking {
            if store.todayTargetSeconds <= 0 {
                secondRow.update(title: "完成度", value: "休息日加班")
                estimateRow.update(title: "状态", value: "自由计时")
            } else if store.remainingSeconds > 0 {
                secondRow.update(title: "距离达标还差", value: DurationFormat.text(store.remainingSeconds))
                if let estimate = WorkTimeCalculator.estimatedTargetDate(
                    now: store.now,
                    remainingSeconds: store.remainingSeconds,
                    settings: store.settings,
                    calendar: store.calendar
                ) {
                    let sameDay = store.calendar.isDateInToday(estimate)
                    estimateRow.update(title: "预计可下班", value: "\(sameDay ? "" : "次日 ")\(UI.time(estimate, calendar: store.calendar))")
                    estimateRow.toolTip = "按当前进度并跳过午休推算的达标时刻"
                } else {
                    estimateRow.update(title: "预计可下班", value: "—")
                }
            } else {
                secondRow.update(title: "目标状态", value: "已达标 🎉")
                estimateRow.update(title: "超额工时", value: "+\(DurationFormat.text(store.todayWorkedSeconds - store.todayTargetSeconds))")
            }
        } else {
            secondRow.update(title: "完成度", value: store.todayTargetSeconds > 0 ? "\(Int((store.todayProgress * 100).rounded()))%" : "—")
            estimateRow.update(title: "累计净工时", value: hasRecord ? DurationFormat.text(store.todayWorkedSeconds) : "0 分")
            estimateRow.toolTip = store.statusSubtitle
        }

        let lunch = store.settings.lunchBreak
        lunchRow.update(
            title: "午休扣除",
            value: lunch.isEnabled
                ? (store.todayLunchSeconds > 0.5 ? "−\(DurationFormat.text(store.todayLunchSeconds))" : "0 分")
                : "未启用"
        )
        lunchRow.toolTip = lunch.isEnabled ? "午休时段 \(lunch.displayText) 内已打卡的时间会从工时中扣除" : "当前未启用午休扣除"

        clockInButton.isHidden = store.isWorking
        clockOutButton.isHidden = !store.isWorking
        undoButton.isHidden = !store.canUndoClockOut
        undoButton.toolTip = "回来加班时，撤销最近一次下班打卡，恢复上班状态"
        clockInButton.toolTip = store.todayIsOffDay ? "今天是休息日，手动加班打卡" : "手动记录一次上班打卡（快捷键 ⇧⌘B）"
        clockOutButton.toolTip = "立即结束当前上班记录（快捷键 ⇧⌘D）"

        targetMenuButton.title = store.todayHasCustomTarget
            ? "今日目标：\(DurationFormat.text(store.todayTargetSeconds))（自定义 · 点击调整）"
            : "今日目标：\(DurationFormat.text(store.todayTargetSeconds))（点击单独调整今天）"

        rebuildSessions()
        refreshFeedback()
        updatePreferredContentSizeIfNeeded()
    }

    private func refreshFeedback() {
        if let event = store.lastEvent, Date().timeIntervalSince(event.date) < 30 {
            feedbackLabel.stringValue = event.message
            feedbackLabel.isHidden = false
        } else {
            feedbackLabel.stringValue = ""
            feedbackLabel.isHidden = true
        }
    }

    private var lastSessionSignature: String = ""

    private func sessionSignature() -> String {
        var parts = store.todaySessions.map { s -> String in
            "\(s.id.uuidString)-\(s.start.timeIntervalSince1970)-\(s.end?.timeIntervalSince1970 ?? -1)"
        }
        parts.append("active:\(store.isWorking)-\(store.todayIsOffDay)-\(store.todayLunchSeconds.rounded())")
        return parts.joined(separator: "|")
    }

    private func rebuildSessions() {
        let signature = sessionSignature()
        guard signature != lastSessionSignature else { return }
        lastSessionSignature = signature
        sessionStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        recordCountLabel.stringValue = store.todaySessions.isEmpty ? "" : "\(store.todaySessions.count) 段"

        // 若当前进行中的打卡属于昨天（极端情况下尚未收口），给出提示
        if let active = store.activeEntry, active.dateKey != store.todayKey {
            let banner = UI.label("注意：有一段从 \(active.dateKey) 开始的打卡仍在进行中", font: Fonts.system(11, .medium), color: Theme.warningText)
            UI.fillWidth(banner, in: sessionStack)
        }

        guard !store.todaySessions.isEmpty else {
            let text = store.todayIsOffDay ? "今天是休息日，加班可直接点上方上班打卡" : "今天还没有打卡记录，可点击右上角「编辑 / 补录」"
            let empty = UI.label(text, font: Fonts.system(11.5), color: .secondaryLabelColor, alignment: .center)
            UI.fillWidth(empty, in: sessionStack)
            return
        }

        for session in store.todaySessions {
            UI.fillWidth(makeSessionRow(session), in: sessionStack)
        }
    }

    private func makeSessionRow(_ session: WorkSession) -> NSView {
        let row = UI.horizontalStack(spacing: 8, alignment: .centerY)

        let icon = NSImageView()
        icon.image = UI.symbolImage(session.startSource.symbolName, size: 11, weight: .medium)
        icon.contentTintColor = session.startSource.tintColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true

        let timeText = "\(UI.time(session.start, calendar: store.calendar)) – \(session.end.map { UI.time($0, calendar: store.calendar) } ?? "进行中")"
        let startLabel = UI.label(timeText, font: Fonts.mono(12, .medium))
        let sourceText = session.endSource.map { "\($0.shortName)" } ?? "进行中"
        let subLabel = UI.label(sourceText, font: Fonts.system(9.5), color: .secondaryLabelColor)

        let textStack = UI.verticalStack(spacing: 1)
        textStack.addArrangedSubview(startLabel)
        textStack.addArrangedSubview(subLabel)

        // 显示扣除午休后的净工时，与“已工作”数字口径一致
        let effectiveEnd = session.end ?? store.now
        let interval = DateInterval(start: session.start, end: effectiveEnd)
        let net = WorkTimeCalculator.workedSeconds(
            ledger: WorkTimeLedger(days: [store.todayKey: WorkDay(dateKey: store.todayKey, sessions: [WorkSession(id: session.id, start: session.start, end: session.end, startSource: session.startSource)])]),
            in: interval,
            now: store.now,
            settings: store.settings,
            calendar: store.calendar
        )
        let gross = session.duration(until: store.now)
        let duration = UI.label(
            DurationFormat.menuBar(net),
            font: Fonts.mono(12, .semibold),
            alignment: .right
        )
        duration.textColor = session.isActive ? Theme.accent : .labelColor
        duration.toolTip = "本段净工时 \(DurationFormat.text(net))（毛时长 \(DurationFormat.text(gross)) − 午休扣除）"

        row.addArrangedSubview(icon)
        row.addArrangedSubview(textStack)
        row.addArrangedSubview(UI.flexibleSpace())
        row.addArrangedSubview(duration)
        row.toolTip = duration.toolTip
        return row
    }

    // MARK: - 动作

    @objc private func clockInTapped() {
        store.clockIn(source: .manual)
        refresh()
    }

    @objc private func clockOutTapped() {
        store.clockOut(source: .manual)
        refresh()
    }

    @objc private func undoTapped() {
        store.undoLastClockOut()
        refresh()
    }

    @objc private func editTodayTapped() {
        editToday()
    }

    private func editToday() {
        if let actions {
            onRequestClose?()
            actions.showDayEditor(dayKey: store.todayKey)
        } else {
            onModalStateChange?(true)
            defer { onModalStateChange?(false) }
            correctFirstClockInLegacy()
        }
    }

    private func correctFirstClockInLegacy() {
        guard let first = store.todaySessions.first else { return }
        let alert = NSAlert()
        alert.messageText = "修正今天首次打卡时间"
        alert.informativeText = "当前记录为 \(UI.time(first.start, calendar: store.calendar))，选择新的上班时间："
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.dateValue = first.start
        picker.maxDate = Date()
        picker.frame = NSRect(x: 0, y: 0, width: 240, height: 26)
        alert.accessoryView = picker
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            store.correctFirstClockIn(ofDayKey: store.todayKey, to: picker.dateValue)
        }
    }

    @objc private func showTargetMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let reset = NSMenuItem(title: "恢复默认目标（\(DurationFormat.text(store.settings.dailyTargetSeconds))）", action: #selector(targetMenuItemSelected(_:)), keyEquivalent: "")
        reset.target = self
        reset.tag = -1
        reset.state = store.todayHasCustomTarget ? .off : .on
        menu.addItem(reset)
        menu.addItem(.separator())
        for hours in [0.0, 4.0, 6.0, 7.0, 7.5, 8.0, 8.5, 9.0, 10.0, 12.0] {
            let title = hours == 0 ? "今天不设目标（0 小时）" : "今天设为 \(DurationFormat.text(hours * 3600))"
            let item = NSMenuItem(title: title, action: #selector(targetMenuItemSelected(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(hours * 2)
            let currentTag = Int((store.todayTargetSeconds / 1800).rounded())
            item.state = store.todayTargetSeconds / 1800 == hours * 2 ? .on : (abs(Double(currentTag) - hours * 2) < 0.01 && store.todayTargetSeconds > 0 ? .on : .off)
            menu.addItem(item)
        }
        if let view = sender.superview {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
            _ = view
        }
    }

    @objc private func targetMenuItemSelected(_ sender: NSMenuItem) {
        if sender.tag == -1 {
            store.setTodayTarget(hours: nil)
        } else {
            store.setTodayTarget(hours: Double(sender.tag) / 2)
        }
        refresh()
    }

    @objc private func showQuickMenu(_ sender: NSButton) {
        let target: AnyObject = NSApp.delegate ?? (actions as AnyObject?) ?? self
        let menu = QuickActionsMenu.make(store: store, target: target, includeStatusBarStyle: true)
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func showAnalysis() {
        onRequestClose?()
        actions?.showAnalysis()
    }

    @objc private func showSettings() {
        onRequestClose?()
        actions?.showSettings()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
