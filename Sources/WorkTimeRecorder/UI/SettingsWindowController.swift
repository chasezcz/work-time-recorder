import AppKit
import Combine
import ServiceManagement
import WorkTimeCore

/// 设置窗口：按“通用 / 打卡与午休 / 数据与节假日”分组，避免一屏长滚动找不到选项。
@MainActor
final class SettingsWindowController: NSWindowController {
    init(store: AppStore) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "工时记录设置"
        window.minSize = NSSize(width: 580, height: 520)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentViewController = SettingsViewController(store: store)
        window.setContentSize(NSSize(width: 640, height: 700))
        window.isReleasedWhenClosed = false
        super.init(window: window)
        // 不设置 setFrameAutosaveName：避免读取系统历史左下角/其他屏幕坐标，每次打开默认在当前屏幕正中。
        WindowPlacement.centerOnCurrentScreen(window, force: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 打开设置窗口：若当前窗口不在鼠标所在屏幕，则居中到当前屏幕，再激活并置前。
    func presentOnCurrentScreen() {
        guard let window else { return }
        if let currentScreen = WindowPlacement.currentScreen(), window.screen != currentScreen {
            WindowPlacement.centerOnCurrentScreen(window, force: true)
        }
        (contentViewController as? SettingsViewController)?.refreshFromShow()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    override func showWindow(_ sender: Any?) {
        (contentViewController as? SettingsViewController)?.refreshFromShow()
        super.showWindow(sender)
    }
}

@MainActor
final class SettingsViewController: NSViewController {
    private let store: AppStore
    private var cancellable: AnyCancellable?
    private var pageContainer: NSView!
    private var pages: [NSViewController] = []
    private var currentPageIndex = -1

    private lazy var tabControl: NSSegmentedControl = {
        let control = NSSegmentedControl(
            labels: ["通用", "打卡与午休", "数据与节假日"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(tabChanged(_:))
        )
        control.selectedSegment = 0
        control.segmentStyle = .rounded
        control.translatesAutoresizingMaskIntoConstraints = false
        return control
    }()

    // 通用页控件
    private lazy var menuBarStyleControl: NSSegmentedControl = {
        let control = NSSegmentedControl(
            labels: MenuBarStyle.allCases.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(menuBarStyleChanged(_:))
        )
        control.segmentStyle = .rounded
        return control
    }()
    private let menuBarPreviewLabel = UI.label("", font: Fonts.mono(12, .medium), color: .secondaryLabelColor)
    private lazy var hideDockIconSwitch = makeSwitch(action: #selector(hideDockIconToggled(_:)))
    private lazy var launchAtLoginSwitch = makeSwitch(action: #selector(launchAtLoginToggled(_:)))
    private lazy var notifySwitch = makeSwitch(action: #selector(notifyToggled(_:)))
    private lazy var celebrationSwitch = makeSwitch(action: #selector(celebrationToggled(_:)))
    private let notificationStatusLabel = UI.label("", font: Fonts.system(11), color: .secondaryLabelColor)
    private lazy var timeZonePopup: NSPopUpButton = {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.target = self
        popup.action = #selector(timeZoneChanged(_:))
        return popup
    }()

    // 打卡与午休页控件
    private let targetValueLabel = UI.label("", font: Fonts.mono(13, .semibold))
    private lazy var targetStepper: NSStepper = {
        let stepper = NSStepper()
        stepper.minValue = 1
        stepper.maxValue = 16
        stepper.increment = 0.5
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(targetStepperChanged(_:))
        return stepper
    }()
    private lazy var quickTargetButtons: NSStackView = {
        let stack = UI.horizontalStack(spacing: 6)
        for hours in [6.0, 7.0, 7.5, 8.0, 9.0, 10.0] {
            let button = NSButton(title: Self.hoursTitle(hours), target: self, action: #selector(quickTargetTapped(_:)))
            button.tag = Int(hours * 2)
            button.bezelStyle = .rounded
            button.controlSize = .small
            stack.addArrangedSubview(button)
        }
        stack.addArrangedSubview(UI.flexibleSpace())
        return stack
    }()

    private lazy var autoClockInSwitch = makeSwitch(action: #selector(autoClockInToggled(_:)))
    private lazy var autoClockInPicker: NSDatePicker = {
        let picker = makeTimePicker(action: #selector(autoClockInTimeChanged(_:)))
        return picker
    }()
    private lazy var autoClockInOffDaysSwitch = makeSwitch(action: #selector(autoClockInOffDaysToggled(_:)))
    private lazy var autoClockOutSwitch = makeSwitch(action: #selector(autoClockOutToggled(_:)))
    private lazy var lockAwaySwitch = makeSwitch(action: #selector(lockAwayToggled(_:)))
    private lazy var lockAwayThresholdPopup: NSPopUpButton = {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.target = self
        popup.action = #selector(lockAwayThresholdChanged(_:))
        return popup
    }()
    private lazy var lunchEnabledSwitch = makeSwitch(action: #selector(lunchEnabledToggled(_:)))
    private lazy var lunchStartPicker = makeTimePicker(action: #selector(lunchStartChanged(_:)))
    private lazy var lunchEndPicker = makeTimePicker(action: #selector(lunchEndChanged(_:)))
    private lazy var lunchPresetsStack: NSStackView = {
        let presets = UI.horizontalStack(spacing: 6)
        let disableButton = NSButton(title: "无午休", target: self, action: #selector(lunchPresetTapped(_:)))
        disableButton.tag = -1
        disableButton.bezelStyle = .rounded
        disableButton.controlSize = .small
        presets.addArrangedSubview(disableButton)
        for (index, preset) in Self.lunchPresets.enumerated() {
            let button = NSButton(title: preset.title, target: self, action: #selector(lunchPresetTapped(_:)))
            button.tag = index
            button.bezelStyle = .rounded
            button.controlSize = .small
            presets.addArrangedSubview(button)
        }
        presets.addArrangedSubview(UI.flexibleSpace())
        return presets
    }()

    // 数据与节假日页控件
    private lazy var countryField: NSTextField = {
        let field = NSTextField(string: "CN")
        field.placeholderString = "CN"
        field.target = self
        field.action = #selector(countryChanged(_:))
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true
        return field
    }()
    private let holidayCacheLabel = UI.label("", font: Fonts.system(12), color: .secondaryLabelColor)
    private lazy var refreshHolidayButton = NSButton(title: "立即更新节假日", target: self, action: #selector(refreshHolidays))
    private let dataPathLabel = UI.multilineLabel("", font: Fonts.system(11), color: .secondaryLabelColor)
    private let recoveryLabel = UI.multilineLabel("", font: Fonts.system(11), color: Theme.warningText)

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        pageContainer = container

        root.addSubview(tabControl)
        root.addSubview(container)
        NSLayoutConstraint.activate([
            tabControl.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            tabControl.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            tabControl.widthAnchor.constraint(equalToConstant: 390),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 12),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        pages = [
            PageWrapper(buildPageView(sections: [makeAppearanceSection(), makeIntegrationSection(), makeReminderSection(), makeTimeZoneSection()], bottomHint: nil)),
            PageWrapper(buildPageView(sections: [makeTargetSection(), makeAutoClockInSection(), makeAutoClockOutSection(), makeLunchSection()], bottomHint: nil)),
            PageWrapper(buildPageView(sections: [makeHolidaySection(), makeDataSection(), makeAboutSection()], bottomHint: nil))
        ]
        showPage(0)
        view = root
        refresh()
        Task { [weak self] in
            guard let self else { return }
            self.notificationStatusLabel.stringValue = await NotificationService.shared.authorizationStatusDescription()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        cancellable = store.observe { [weak self] in
            guard let self, self.view.window?.isVisible == true else { return }
            self.refresh()
        }
    }

    func refreshFromShow() {
        guard isViewLoaded else { return }
        refresh()
    }

    func selectTab(_ index: Int) {
        guard index >= 0, index < pages.count else { return }
        _ = view
        tabControl.selectedSegment = index
        showPage(index)
    }

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        showPage(sender.selectedSegment)
    }

    private func showPage(_ index: Int) {
        guard index >= 0, index < pages.count, index != currentPageIndex else { return }
        if currentPageIndex >= 0 {
            pages[currentPageIndex].view.removeFromSuperview()
        }
        currentPageIndex = index
        let child = pages[index]
        let pageView = child.view
        pageView.translatesAutoresizingMaskIntoConstraints = false
        pageContainer.addSubview(pageView)
        NSLayoutConstraint.activate([
            pageView.leadingAnchor.constraint(equalTo: pageContainer.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: pageContainer.trailingAnchor),
            pageView.topAnchor.constraint(equalTo: pageContainer.topAnchor),
            pageView.bottomAnchor.constraint(equalTo: pageContainer.bottomAnchor)
        ])
        refresh()
    }

    private func buildPageView(sections: [NSView], bottomHint: String?) -> NSView {
        let stack = UI.verticalStack(spacing: 16)
        stack.alignment = .width
        for section in sections {
            UI.fillWidth(section, in: stack)
        }
        if let bottomHint {
            UI.fillWidth(UI.multilineLabel(bottomHint, font: Fonts.system(11)), in: stack)
        }
        stack.addArrangedSubview(UI.verticalSpacer())
        return stack
    }

    // MARK: - 分区构建

    private func makeAppearanceSection() -> NSView {
        let previewRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        previewRow.addArrangedSubview(UI.label("预览", font: Fonts.system(12), color: .secondaryLabelColor))
        previewRow.addArrangedSubview(menuBarPreviewLabel)
        previewRow.addArrangedSubview(UI.flexibleSpace())
        return section(
            title: "状态栏显示",
            rows: [
                row(title: "显示方式", control: menuBarStyleControl),
                previewRow
            ],
            hint: "「仅图标」时外圈进度环照样显示进度；把鼠标悬停在图标上也能看到今日已工作多久。点击左键弹出面板，右键点击弹出快捷菜单。"
        )
    }

    private func makeIntegrationSection() -> NSView {
        return section(
            title: "应用形态与启动",
            rows: [
                row(title: "隐藏 Dock 图标（只保留右上角状态栏）", control: hideDockIconSwitch),
                row(title: "开机自动启动", control: launchAtLoginSwitch)
            ],
            hint: "开启“隐藏 Dock 图标”后，应用只保留状态栏图标，打开或 ⌘W 关闭任何窗口都不会在 Dock 中出现。若之前在 Dock 的“最近使用”区域残留了图标，在该图标上右键「选项 → 从程序坞中移除」一次即可彻底清除。"
        )
    }

    private func makeReminderSection() -> NSView {
        let statusRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        statusRow.addArrangedSubview(notificationStatusLabel)
        statusRow.addArrangedSubview(UI.flexibleSpace())
        let openButton = NSButton(title: "系统通知设置", target: self, action: #selector(openNotificationSettings))
        openButton.bezelStyle = .rounded
        openButton.controlSize = .small
        statusRow.addArrangedSubview(openButton)

        return section(
            title: "提醒与庆祝",
            rows: [
                row(title: "工时达标时发送系统通知", control: notifySwitch),
                row(title: "手动下班时播放全屏烟花庆祝", control: celebrationSwitch),
                statusRow
            ],
            hint: "手动下班、锁屏自动下班或长时间离席补下班时，会尊重上面的通知与烟花开关（离席补下班只在弹通知时告知，不会突然放烟花吓到你）。"
        )
    }

    private func makeTimeZoneSection() -> NSView {
        return section(
            title: "时区",
            rows: [row(title: "统计与记录时区", control: timeZonePopup)],
            hint: "决定一天的划分、界面时间显示，以及数据文件中时间戳的偏移量。默认北京时间（UTC+8），历史记录的时间点不会被改写。"
        )
    }

    private func makeTargetSection() -> NSView {
        let controlStack = UI.horizontalStack(spacing: 8, alignment: .centerY)
        controlStack.addArrangedSubview(targetValueLabel)
        controlStack.addArrangedSubview(targetStepper)
        return section(
            title: "工时目标",
            rows: [row(title: "每日目标工时（净工时）", control: controlStack), quickTargetButtons],
            hint: "工时统一按扣除午休后的“净工时”计算。在状态栏面板点击「今日目标」可以只为今天单独指定目标，不影响其他日期。"
        )
    }

    private func makeAutoClockInSection() -> NSView {
        return section(
            title: "自动上班（解锁时触发）",
            rows: [
                row(title: "解锁电脑后自动开始上班", control: autoClockInSwitch),
                row(title: "时间门槛（早于该时刻不自动打）", control: autoClockInPicker),
                row(title: "周末和节假日解锁也自动上班", control: autoClockInOffDaysSwitch)
            ],
            hint: "只在今天还没正式上过班时自动上班（默认仅限工作日，调休补班算工作日）。只要今天已经打过下班卡（无论手动还是自动），之后解锁或在家远程唤醒电脑都不会自动上班；需要加班请手动点「撤销下班」或「上班打卡」。"
        )
    }

    private func makeAutoClockOutSection() -> NSView {
        return section(
            title: "自动下班与离席补下班",
            rows: [
                row(title: "工时达标后，锁屏自动记录下班", control: autoClockOutSwitch),
                row(title: "长时间离席按锁屏时刻补记下班", control: lockAwaySwitch),
                row(title: "判定为“长时间离席”的阈值", control: lockAwayThresholdPopup)
            ],
            hint: "解决“早退锁屏忘了点下班，回来工时被多算几小时”的问题：解锁回来时，若离席超过阈值（或跨过午夜），自动把下班时间记成当时锁屏的时刻，并重新开启上班。短于阈值的午休锁屏不会打断连续上班。"
        )
    }

    private func makeLunchSection() -> NSView {
        return section(
            title: "午休（不计入工时）",
            rows: [
                row(title: "启用午休扣除", control: lunchEnabledSwitch),
                row(title: "开始 – 结束", control: {
                    let rowStack = UI.horizontalStack(spacing: 8, alignment: .centerY)
                    rowStack.addArrangedSubview(lunchStartPicker)
                    rowStack.addArrangedSubview(UI.label("–", font: Fonts.system(12), color: .secondaryLabelColor))
                    rowStack.addArrangedSubview(lunchEndPicker)
                    return rowStack
                }()),
                lunchPresetsStack
            ],
            hint: "只扣除午休时段内实际在打卡的部分。例如 09:00 上班、18:00 下班、午休 12:00–13:30，则净工时为 7.5 小时。"
        )
    }

    private func makeHolidaySection() -> NSView {
        let countryRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        countryRow.addArrangedSubview(UI.label("国家/地区代码", font: Fonts.system(13)))
        countryRow.addArrangedSubview(UI.flexibleSpace())
        countryRow.addArrangedSubview(countryField)

        let cacheRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        cacheRow.addArrangedSubview(holidayCacheLabel)
        cacheRow.addArrangedSubview(UI.flexibleSpace())
        refreshHolidayButton.bezelStyle = .rounded
        refreshHolidayButton.controlSize = .small
        cacheRow.addArrangedSubview(refreshHolidayButton)

        return section(
            title: "节假日与调休",
            rows: [countryRow, cacheRow],
            hint: "启动时自动补齐缺失或超过 24 小时未更新的缓存；离线或接口失败时使用本地缓存并每小时退避重试。CN 数据包含国务院放假安排与调休补班日。"
        )
    }

    private func makeDataSection() -> NSView {
        let pathRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        pathRow.addArrangedSubview(UI.label("数据文件", font: Fonts.system(13)))
        pathRow.addArrangedSubview(UI.flexibleSpace())
        let revealButton = NSButton(title: "在 Finder 中显示", target: self, action: #selector(revealDataFile))
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .small
        pathRow.addArrangedSubview(revealButton)

        let backupRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        backupRow.addArrangedSubview(UI.label("手动备份与编辑", font: Fonts.system(13)))
        backupRow.addArrangedSubview(UI.flexibleSpace())
        let backupButton = NSButton(title: "立即备份数据库", target: self, action: #selector(backupNow))
        backupButton.bezelStyle = .rounded
        backupButton.controlSize = .small
        backupRow.addArrangedSubview(backupButton)
        let editButton = NSButton(title: "编辑今日记录…", target: self, action: #selector(editTodayFromSettings))
        editButton.bezelStyle = .rounded
        editButton.controlSize = .small
        backupRow.addArrangedSubview(editButton)

        let clearRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        clearRow.addArrangedSubview(UI.label("清空打卡数据（自动先备份）", font: Fonts.system(13)))
        clearRow.addArrangedSubview(UI.flexibleSpace())
        let clearButton = NSButton(title: "清空…", target: self, action: #selector(clearData))
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.contentTintColor = Theme.danger
        clearRow.addArrangedSubview(clearButton)

        return section(
            title: "数据安全与补录",
            rows: [pathRow, backupRow, recoveryLabel, clearRow],
            hint: "打卡记录保存在本机 SQLite 数据库 worktime.sqlite 中（按天增量写入）。备份与手动编辑时会在同目录保存 worktime-backup-*.sqlite / state-backup-*.json 备份。"
        )
    }

    private func makeAboutSection() -> NSView {
        let versionRow = UI.horizontalStack(spacing: 8, alignment: .centerY)
        versionRow.addArrangedSubview(UI.label("版本", font: Fonts.system(13)))
        versionRow.addArrangedSubview(UI.flexibleSpace())
        versionRow.addArrangedSubview(UI.label(Self.version, font: Fonts.mono(12), color: .secondaryLabelColor))
        return section(title: "关于工时记录", rows: [versionRow], hint: nil)
    }

    private func section(title: String, rows: [NSView], hint: String?) -> NSView {
        let stack = UI.verticalStack(spacing: 8)
        stack.alignment = .width
        UI.fillWidth(makeSectionHeader(title), in: stack)
        let card = CardView(padding: 14, spacing: 10)
        for child in rows {
            UI.fillWidth(child, in: card.contentStack)
        }
        UI.fillWidth(card, in: stack)
        if let hint {
            UI.fillWidth(UI.multilineLabel(hint, font: Fonts.system(10.5)), in: stack)
        }
        return stack
    }

    private func row(title: String, control: NSView) -> NSView {
        let row = UI.horizontalStack(spacing: 12, alignment: .centerY)
        row.addArrangedSubview(UI.label(title, font: Fonts.system(13)))
        row.addArrangedSubview(UI.flexibleSpace())
        row.addArrangedSubview(control)
        return row
    }

    private func makeSwitch(action: Selector) -> NSSwitch {
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = action
        return toggle
    }

    private func makeTimePicker(action: Selector) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textField
        picker.datePickerElements = .hourMinute
        picker.target = self
        picker.action = action
        return picker
    }

    private func PageWrapper(_ content: NSView) -> NSViewController {
        PageViewController(content: content)
    }

    // MARK: - 刷新（避免覆盖正在编辑的控件）

    private func refresh() {
        guard isViewLoaded else { return }
        let settings = store.settings

        let styleIndex = settings.menuBarStyle == .iconOnly ? 0 : 1
        if menuBarStyleControl.selectedSegment != styleIndex {
            menuBarStyleControl.selectedSegment = styleIndex
        }
        menuBarPreviewLabel.stringValue = settings.showTimeInMenuBar
            ? "◔  \(DurationFormat.menuBar(store.todayWorkedSeconds))"
            : "◔（仅显示图标，隐藏文字）"

        hideDockIconSwitch.state = settings.showDockIcon ? .off : .on
        launchAtLoginSwitch.state = Self.isLaunchAtLoginEnabled ? .on : .off
        notifySwitch.state = settings.notifyWhenTargetReached ? .on : .off
        celebrationSwitch.state = settings.showClockOutCelebration ? .on : .off

        targetValueLabel.stringValue = DurationFormat.text(settings.dailyTargetSeconds)
        if targetStepper.currentEditor() == nil {
            targetStepper.doubleValue = settings.dailyTargetSeconds / 3600
        }

        autoClockInSwitch.state = settings.automaticClockInEnabled ? .on : .off
        autoClockInPicker.isEnabled = settings.automaticClockInEnabled
        if autoClockInPicker.currentEditor() == nil {
            autoClockInPicker.dateValue = timePickerDate(hour: settings.autoClockInHour, minute: settings.autoClockInMinute)
        }
        autoClockInOffDaysSwitch.state = settings.autoClockInOnOffDays ? .on : .off
        autoClockOutSwitch.state = settings.automaticClockOutEnabled ? .on : .off

        lockAwaySwitch.state = settings.lockAwayClockOutEnabled ? .on : .off
        lockAwayThresholdPopup.isEnabled = settings.lockAwayClockOutEnabled
        refreshThresholdPopup(settings.lockAwayThresholdMinutes)

        lunchEnabledSwitch.state = settings.lunchBreak.isEnabled ? .on : .off
        lunchStartPicker.isEnabled = settings.lunchBreak.isEnabled
        lunchEndPicker.isEnabled = settings.lunchBreak.isEnabled
        if lunchStartPicker.currentEditor() == nil {
            lunchStartPicker.dateValue = timePickerDate(minutes: settings.lunchBreak.startMinutes)
        }
        if lunchEndPicker.currentEditor() == nil {
            lunchEndPicker.dateValue = timePickerDate(minutes: settings.lunchBreak.endMinutes)
        }

        if countryField.currentEditor() == nil {
            countryField.stringValue = settings.holidayCountryCode
        }
        let year = store.calendar.component(.year, from: Date())
        let current = store.holidays(year: year).count
        let next = store.holidays(year: year + 1).count
        if store.holidayState == .loading {
            holidayCacheLabel.stringValue = "正在更新节假日…"
        } else if case .failed(let message) = store.holidayState {
            holidayCacheLabel.stringValue = "更新失败（已保留本地缓存）：\(message)"
        } else if let updated = store.lastHolidayRefresh(year: year) {
            let stamp = AppCalendar.formatter("MM-dd HH:mm").string(from: updated)
            holidayCacheLabel.stringValue = "\(year) 年 \(current) 条 · 明年 \(next) 条 · 更新于 \(stamp)"
        } else {
            holidayCacheLabel.stringValue = "\(year) 年 \(current) 条 · 明年 \(next) 条（使用本地缓存）"
        }
        refreshHolidayButton.isEnabled = store.holidayState != .loading

        refreshTimeZonePopup(settings: settings)
        dataPathLabel.stringValue = store.dataFileURL.path
        recoveryLabel.stringValue = store.dataRecoveryMessage ?? ""
        recoveryLabel.isHidden = store.dataRecoveryMessage == nil
    }

    private func refreshThresholdPopup(_ minutes: Int) {
        let options = [(60, "1 小时"), (90, "1.5 小时"), (120, "2 小时（推荐）"), (180, "3 小时"), (240, "4 小时")]
        var values = options.map(\.0)
        if !values.contains(minutes) { values.insert(minutes, at: 0) }
        let currentValues = (lockAwayThresholdPopup.menu?.items ?? []).compactMap { $0.representedObject as? Int }
        if currentValues != values || lockAwayThresholdPopup.menu == nil || (lockAwayThresholdPopup.numberOfItems == 0) {
            let menu = NSMenu(title: "离席阈值")
            for value in values {
                let label = options.first(where: { $0.0 == value })?.1 ?? "\(value) 分钟"
                let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                item.target = self
                item.representedObject = value
                menu.addItem(item)
            }
            lockAwayThresholdPopup.menu = menu
        }
        lockAwayThresholdPopup.selectItem(where: { ($0.representedObject as? Int) == minutes })
    }

    private func refreshTimeZonePopup(settings: Settings) {
        let beijingTitle = AppTimeZone.displayName(identifier: AppTimeZone.beijingIdentifier)
        let systemTitle = AppTimeZone.displayName(identifier: AppTimeZone.systemIdentifier)
        if timeZonePopup.numberOfItems != 2 || timeZonePopup.item(at: 0)?.title != beijingTitle || timeZonePopup.item(at: 1)?.title != systemTitle {
            let menu = NSMenu()
            for id in [AppTimeZone.beijingIdentifier, AppTimeZone.systemIdentifier] {
                let item = NSMenuItem(title: AppTimeZone.displayName(identifier: id), action: nil, keyEquivalent: "")
                item.representedObject = id
                menu.addItem(item)
            }
            for item in menu.items { item.target = self; item.action = #selector(timeZoneChanged(_:)) }
            timeZonePopup.menu = menu
        }
        timeZonePopup.selectItem(where: { ($0.representedObject as? String) == settings.timeZoneIdentifier })
    }

    private func timePickerDate(minutes: Int) -> Date {
        timePickerDate(hour: minutes / 60, minute: minutes % 60)
    }

    private func timePickerDate(hour: Int, minute: Int) -> Date {
        let base = store.calendar.startOfDay(for: Date())
        return store.calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
    }

    // MARK: - 动作

    @objc private func menuBarStyleChanged(_ sender: NSSegmentedControl) {
        let style = sender.selectedSegment == 0 ? MenuBarStyle.iconOnly : MenuBarStyle.iconAndTime
        store.updateSettings { $0.menuBarStyle = style }
        refresh()
    }

    @objc private func targetStepperChanged(_ sender: NSStepper) {
        store.setDailyTarget(hours: sender.doubleValue)
    }

    @objc private func quickTargetTapped(_ sender: NSButton) {
        store.setDailyTarget(hours: Double(sender.tag) / 2)
    }

    @objc private func autoClockInToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.automaticClockInEnabled = sender.state == .on }
    }

    @objc private func autoClockInTimeChanged(_ sender: NSDatePicker) {
        let components = store.calendar.dateComponents([.hour, .minute], from: sender.dateValue)
        store.updateSettings {
            $0.autoClockInHour = components.hour ?? 4
            $0.autoClockInMinute = components.minute ?? 0
        }
    }

    @objc private func autoClockInOffDaysToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.autoClockInOnOffDays = sender.state == .on }
    }

    @objc private func autoClockOutToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.automaticClockOutEnabled = sender.state == .on }
    }

    @objc private func lockAwayToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.lockAwayClockOutEnabled = sender.state == .on }
    }

    @objc private func lockAwayThresholdChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? Int else { return }
        store.updateSettings { $0.lockAwayThresholdMinutes = value }
    }

    @objc private func lunchEnabledToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.lunchBreak.isEnabled = sender.state == .on }
    }

    @objc private func lunchStartChanged(_ sender: NSDatePicker) {
        updateLunch(from: sender.dateValue, isStart: true)
    }

    @objc private func lunchEndChanged(_ sender: NSDatePicker) {
        updateLunch(from: sender.dateValue, isStart: false)
    }

    @objc private func lunchPresetTapped(_ sender: NSButton) {
        if sender.tag == -1 {
            store.updateSettings { $0.lunchBreak.isEnabled = false }
            return
        }
        guard sender.tag >= 0, sender.tag < Self.lunchPresets.count else { return }
        let preset = Self.lunchPresets[sender.tag]
        store.updateSettings { settings in
            settings.lunchBreak.isEnabled = true
            settings.lunchBreak.startMinutes = preset.startMinutes
            settings.lunchBreak.endMinutes = preset.endMinutes
        }
    }

    private func updateLunch(from date: Date, isStart: Bool) {
        let components = store.calendar.dateComponents([.hour, .minute], from: date)
        let minutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        store.updateSettings { settings in
            if isStart {
                if minutes >= settings.lunchBreak.endMinutes {
                    settings.lunchBreak.endMinutes = min(24 * 60, minutes + 30)
                    if settings.lunchBreak.endMinutes > 24 * 60 { settings.lunchBreak.endMinutes = 24 * 60 }
                }
                settings.lunchBreak.startMinutes = minutes
            } else {
                if minutes <= settings.lunchBreak.startMinutes {
                    settings.lunchBreak.startMinutes = max(0, minutes - 30)
                }
                settings.lunchBreak.endMinutes = minutes
            }
        }
    }

    @objc private func notifyToggled(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        store.updateSettings { $0.notifyWhenTargetReached = enabled }
        if enabled { NotificationService.shared.requestAuthorizationIfNeeded() }
    }

    @objc private func celebrationToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.showClockOutCelebration = sender.state == .on }
    }

    @objc private func hideDockIconToggled(_ sender: NSSwitch) {
        store.updateSettings { $0.showDockIcon = sender.state != .on }
    }

    @objc private func launchAtLoginToggled(_ sender: NSSwitch) {
        let enable = sender.state == .on
        guard Self.setLaunchAtLogin(enable) else {
            let alert = NSAlert()
            alert.messageText = "无法自动设置开机启动"
            alert.informativeText = "请确认正在运行的是打包后的 .app（例如 /Applications/工时记录.app），或在 macOS「系统设置 → 通用 → 登录项与扩展」中手动添加。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            launchAtLoginSwitch.state = .off
            return
        }
        launchAtLoginSwitch.state = Self.isLaunchAtLoginEnabled ? .on : .off
    }

    private static var isLaunchAtLoginEnabled: Bool {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    private static func setLaunchAtLogin(_ enable: Bool) -> Bool {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        do {
            if enable {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            NSLog("[WorkTimeRecorder] 开机启动设置失败：%@", String(describing: error))
            return false
        }
    }

    @objc private func timeZoneChanged(_ sender: NSPopUpButton) {
        guard let identifier = sender.selectedItem?.representedObject as? String else { return }
        store.updateSettings { $0.timeZoneIdentifier = identifier }
    }

    @objc private func countryChanged(_ sender: NSTextField) {
        let code = sender.stringValue.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        store.updateSettings { $0.holidayCountryCode = code.isEmpty ? "CN" : code }
        Task { await store.refreshHolidays() }
    }

    @objc private func refreshHolidays() {
        Task { await store.refreshHolidays() }
    }

    @objc private func openNotificationSettings() {
        NotificationService.shared.openSystemNotificationSettings()
    }

    @objc private func revealDataFile() {
        store.revealDataFileInFinder()
    }

    @objc private func backupNow() {
        if let dbStore = store.persistence as? StateDatabaseStore, let url = dbStore.backupDatabase(label: "manual") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        if let url = store.fileStore.backupExistingState(label: "manual") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func editTodayFromSettings() {
        (NSApp.delegate as? AppDelegate)?.showTodayEditor()
    }

    @objc private func clearData() {
        let alert = NSAlert()
        alert.messageText = "清空全部打卡数据？"
        alert.informativeText = "清空前会自动把当前数据备份为 state-backup-before-clear-*.json。所有打卡记录将被清空。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "备份并清空")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        store.resetAllData()
    }

    private static func hoursTitle(_ hours: Double) -> String {
        hours.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(hours))h" : "\(hours)h"
    }

    private static let lunchPresets: [(startMinutes: Int, endMinutes: Int, title: String)] = [
        (12 * 60, 13 * 60, "12:00–13:00"),
        (12 * 60, 13 * 60 + 30, "12:00–13:30"),
        (11 * 60 + 30, 13 * 60, "11:30–13:00"),
        (12 * 60, 14 * 60, "12:00–14:00")
    ]

    private static var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }
}

private final class PageViewController: NSViewController {
    private let content: NSView

    init(content: NSView) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let scrollView = ScrollContainer.make(
            content: content,
            horizontalPadding: 22,
            topPadding: 4,
            bottomPadding: 20
        )
        view = scrollView
    }
}

private extension NSPopUpButton {
    func selectItem(where predicate: (NSMenuItem) -> Bool) {
        if let item = menu?.items.first(where: predicate) {
            select(item)
        }
    }
}

extension AppStore {
    func settingsForSelfCheckShowDock(_ value: Bool) {
        updateSettings { $0.showDockIcon = value }
    }
}
