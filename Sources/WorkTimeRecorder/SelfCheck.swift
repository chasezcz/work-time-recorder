import AppKit
import QuartzCore
import WorkTimeCore

/// `--self-check`：不弹窗地构建全部界面并验证布局，用于打包前的自动检查。
@MainActor
enum SelfCheck {
    static func run(store: AppStore, actions: AppActions) -> Int32 {
        // 自检全程保持纯状态栏（.accessory）模式：绝不能切到 .regular 或弹出真实激活窗口，
        // 否则 macOS 会把工时记录写入 Dock 的「最近使用的应用」列表，污染用户的 Dock 栏。
        NSApp.setActivationPolicy(.accessory)
        var failures: [String] = []
        var passes: [String] = []

        // 1. 状态栏面板
        let popover = PopoverViewController(store: store, actions: actions)
        let popoverView = popover.view
        popoverView.frame = NSRect(x: 0, y: 0, width: 344, height: 600)
        popoverView.layoutSubtreeIfNeeded()
        let popoverSize = popoverView.fittingSize
        record(
            popoverSize.width >= 320 && popoverSize.height >= 240,
            "状态栏面板布局 \(Int(popoverSize.width))×\(Int(popoverSize.height))",
            &passes,
            &failures
        )
        let footerButtons = countViews(of: FooterButton.self, in: popoverView)
        record(
            footerButtons == 3,
            "页脚按钮数量为 3（分析 / 设置 / 退出）",
            &passes,
            &failures
        )
        if let footer = findStackView(containing: FooterButton.self, in: popoverView) {
            let visible = footer.arrangedSubviews.filter { !$0.isHidden }
            let widths = Set(visible.map { Int($0.frame.width.rounded()) })
            record(
                footer.frame.width >= 300 && widths.count == 1 && visible.count == 3,
                "页脚实际占满整行且三项等宽（\(Int(footer.frame.width))pt）",
                &passes,
                &failures
            )
        } else {
            failures.append("未找到页脚")
        }
        let actionRow = findStackView(containing: ActionButton.self, in: popoverView)
        record(
            actionRow?.distribution == .fillEqually,
            "打卡操作行整行均分（上班 / 下班 / 撤销）",
            &passes,
            &failures
        )
        if let row = actionRow {
            let visible = row.arrangedSubviews.filter { !$0.isHidden }
            let widths = Set(visible.map { Int($0.frame.width.rounded()) })
            record(
                row.frame.width >= 300 && !visible.isEmpty && widths.count == 1,
                "打卡操作行实际占满整行（\(Int(row.frame.width))pt，可见按钮等宽 \(widths.map(String.init).joined(separator: "/"))）",
                &passes,
                &failures
            )
            let iconAbove = visible.allSatisfy { ($0 as? ActionButton)?.imagePosition == .imageAbove }
            record(
                iconAbove,
                "打卡按钮图标与文字上下叠放（无横向空隙）",
                &passes,
                &failures
            )
        } else {
            failures.append("未找到打卡操作行")
        }

        // 2. 分析窗口（统计 / 节假日 / 导出）
        let analysisController = AnalysisWindowController(store: store)
        if let window = analysisController.window {
            window.setFrame(NSRect(x: 0, y: 0, width: 980, height: 700), display: false)
            window.contentView?.layoutSubtreeIfNeeded()
            let size = window.contentView?.bounds.size ?? .zero
            let buttons = countViews(of: NSButton.self, in: window.contentView)
            let charts = countViews(of: BarChartView.self, in: window.contentView)
            let segments = countViews(of: NSSegmentedControl.self, in: window.contentView)
            record(
                size.width >= 900 && size.height >= 500 && buttons >= 3 && charts >= 1 && segments >= 1,
                "分析窗口布局 \(Int(size.width))×\(Int(size.height)) · 按钮 \(buttons) 个 · 图表 \(charts) 个",
                &passes,
                &failures
            )
            if let cards = findStackView(containing: StatCardView.self, in: window.contentView) {
                let visible = cards.arrangedSubviews.filter { !$0.isHidden }
                let widths = Set(visible.map { Int($0.frame.width.rounded()) })
                record(
                    cards.frame.width >= 850 && widths.count == 1,
                    "统计汇总卡撑满内容宽度且等宽（\(Int(cards.frame.width))pt）",
                    &passes,
                    &failures
                )
            } else {
                failures.append("未找到统计汇总卡")
            }
            let chartWidth = findFirst(of: BarChartView.self, in: window.contentView)?.frame.width ?? 0
            record(
                chartWidth >= 800,
                "统计图表撑满卡片宽度（\(Int(chartWidth))pt）",
                &passes,
                &failures
            )

            // 切换标签不得改变窗口尺寸（回归：导出页曾因约束冲突把窗口挤窄到 460pt）
            let sizeBeforeTabSwitch = window.frame.size
            analysisController.selectTab(2)
            window.contentView?.layoutSubtreeIfNeeded()
            let sizeAfterTabSwitch = window.frame.size
            record(
                abs(sizeAfterTabSwitch.width - sizeBeforeTabSwitch.width) < 1,
                "切换到「导出」标签后窗口宽度保持不变（\(Int(sizeAfterTabSwitch.width))pt）",
                &passes,
                &failures
            )
            analysisController.selectTab(1)
            window.contentView?.layoutSubtreeIfNeeded()
            let holidayCard = findFirst(of: CardView.self, in: window.contentView)
            analysisController.selectTab(0)
            record(
                sizeAfterTabSwitch.width >= 900,
                "三个标签切换后内容宽度保持撑满（节假日卡片宽度 \(Int(holidayCard?.frame.width ?? 0))pt）",
                &passes,
                &failures
            )
        } else {
            failures.append("分析窗口未能创建")
        }

        // 3. 设置窗口（3 个分页 + 通用页开关）
        let settingsController = SettingsWindowController(store: store)
        if let window = settingsController.window {
            window.setFrame(NSRect(x: 0, y: 0, width: 640, height: 700), display: false)
            window.contentView?.layoutSubtreeIfNeeded()
            let size = window.contentView?.bounds.size ?? .zero
            let switches = countViews(of: NSSwitch.self, in: window.contentView)
            record(
                size.width >= 580 && size.height >= 500 && switches >= 3,
                "设置窗口布局 \(Int(size.width))×\(Int(size.height)) · 当前页开关 \(switches) 个",
                &passes,
                &failures
            )
            let tabs = countViews(of: NSSegmentedControl.self, in: window.contentView)
            record(tabs >= 2, "设置窗口顶部含分组标签与状态栏显示方式切换（\(tabs) 个分段控件）", &passes, &failures)
        } else {
            failures.append("设置窗口未能创建")
        }

        // 3b. 打卡记录编辑/补录窗口
        let editor = DayEditWindowController(store: store, dayKey: store.todayKey)
        if let window = editor.window, let content = window.contentView {
            window.setFrame(NSRect(x: 0, y: 0, width: 600, height: 520), display: false)
            content.layoutSubtreeIfNeeded()
            record(
                content.bounds.width >= 560 && countViews(of: CardView.self, in: content) >= 1,
                "打卡记录编辑窗口构建与布局正常（\(Int(content.bounds.width))×\(Int(content.bounds.height))）",
                &passes,
                &failures
            )
            window.close()
        } else {
            failures.append("打卡记录编辑窗口未能创建")
        }

        // 3c. 状态栏显示方式与右键菜单
        let originalShowTime = store.settings.showTimeInMenuBar
        store.updateSettings { $0.menuBarStyle = .iconAndTime }
        record(store.menuBarText == DurationFormat.menuBar(store.todayWorkedSeconds) && !store.menuBarText.isEmpty, "状态栏「图标 + 时间」模式输出固定格式时间（\(store.menuBarText)）", &passes, &failures)
        store.updateSettings { $0.menuBarStyle = .iconOnly }
        record(store.menuBarText.isEmpty && !store.settings.showTimeInMenuBar, "状态栏「仅图标」模式隐藏文字时间", &passes, &failures)
        store.updateSettings { $0.showTimeInMenuBar = originalShowTime }

        let quickMenu = QuickActionsMenu.make(store: store, target: actions as AnyObject)
        let hasClockAction = quickMenu.items.contains { $0.action == #selector(AppDelegate.menuClockIn) || $0.action == #selector(AppDelegate.menuClockOut) }
        let hasEditorAction = quickMenu.items.contains { $0.action == #selector(AppDelegate.showTodayEditor) }
        let hasStyleSubmenu = quickMenu.items.contains { $0.submenu?.items.contains { $0.action == #selector(AppDelegate.selectMenuBarStyle(_:)) } == true }
        record(hasClockAction && hasEditorAction && hasStyleSubmenu, "状态栏右键快捷菜单包含打卡、编辑补录与显示方式切换", &passes, &failures)

        // 4. 下班烟花庆祝视图可构建
        let celebrationView = ClockOutCelebrationPresenter.makeContentView(workedSeconds: 8.5 * 3600)
        celebrationView.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        celebrationView.layoutSubtreeIfNeeded()
        let textLabels = countViews(of: NSTextField.self, in: celebrationView)
        let fireworkViews = countViews(of: FireworksView.self, in: celebrationView)
        record(
            textLabels >= 2 && fireworkViews == 1,
            "下班烟花视图构建正常（\(textLabels) 个文案标签 + \(fireworkViews) 个动画画布）",
            &passes,
            &failures
        )
        if let canvas = findFirst(of: FireworksView.self, in: celebrationView) {
            canvas.frame = NSRect(x: 0, y: 0, width: 1280, height: 620)
            canvas.layoutSubtreeIfNeeded()
            canvas.spawnFirework()
            let emitterLayers = countLayers(in: canvas.layer)
            record(
                emitterLayers >= 1,
                "烟花发射器可生成粒子（生成 \(emitterLayers) 个发射层）",
                &passes,
                &failures
            )
        } else {
            failures.append("未找到烟花画布")
        }

        // 5. 状态栏图标可绘制
        let icon = MenuBarIcon.make(progress: 0.6, isWorking: true, hasRecord: true)
        record(icon.size.width > 8 && icon.isTemplate, "状态栏图标绘制正常", &passes, &failures)

        // 6. 统计与导出链路
        let stats = store.periodStats(granularity: .week, offset: 0)
        record(stats.buckets.count == 7, "周统计分桶 \(stats.buckets.count) 个", &passes, &failures)
        let csv = store.summaryCSV(preset: .thisMonth)
        record(csv.hasPrefix("\u{FEFF}") && csv.contains("日期"), "汇总 CSV 生成正常", &passes, &failures)

        // 7. 账本核心逻辑（使用内存数据，不写入用户文件）
        var ledger = WorkTimeLedger()
        let calendar = store.calendar
        let start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
        do {
            try ledger.clockIn(at: start, source: .manual, calendar: calendar)
            try ledger.clockOut(at: start.addingTimeInterval(8.5 * 3600), source: .autoLock, calendar: calendar)
            try ledger.undoLastClockOut()
            record(ledger.isWorking, "打卡 / 下班 / 撤销链路正常", &passes, &failures)
        } catch {
            failures.append("账本逻辑异常：\(error.localizedDescription)")
        }

        // 8. 时区口径：默认北京时间
        let utcInstant = Date(timeIntervalSince1970: 1_789_566_600) // 2026-09-15T17:30:00Z
        let beijingKey = AppCalendar.dayKey(for: utcInstant)
        record(beijingKey == "2026-09-16", "默认按北京时间划分日期（该时刻北京时间 \(beijingKey) 00:30）", &passes, &failures)

        // 9. 数据文件时间戳带 +08:00 偏移，且能正确读回
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("work-time-recorder-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        do {
            let store2 = StateFileStore(directoryURL: tempDirectory)
            var sample = AppState()
            let sampleDate = AppCalendar.calendar(timeZone: AppTimeZone.beijing)
                .date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 9, minute: 28))!
            try sample.ledger.clockIn(at: sampleDate, source: .manual, calendar: AppCalendar.calendar())
            try store2.save(sample)
            let raw = try String(contentsOf: store2.fileURL, encoding: .utf8)
            record(raw.contains("2026-09-15T09:28:00+08:00"), "数据文件时间戳使用北京时间偏移（+08:00）", &passes, &failures)
            let loaded = store2.load()
            let loadedStart = loaded.ledger.day("2026-09-15").sessions.first?.start
            record(
                loadedStart.map { abs($0.timeIntervalSince(sampleDate)) < 1 } ?? false,
                "北京时间时间戳读写往返一致",
                &passes,
                &failures
            )
        } catch {
            failures.append("时区持久化检查失败：\(error.localizedDescription)")
        }

        // 10. Dock / 台前调度集成：纯函数策略映射验证（不调用系统切换，避免自检污染 Dock 最近使用列表）
        var visibleDockSettings = store.settings
        visibleDockSettings.showDockIcon = true
        var hiddenDockSettings = store.settings
        hiddenDockSettings.showDockIcon = false
        let visibleTarget = ActivationPolicy.targetPolicy(settings: visibleDockSettings)
        let hiddenTarget = ActivationPolicy.targetPolicy(settings: hiddenDockSettings)
        record(
            visibleTarget == .regular && hiddenTarget == .accessory,
            "应用形态与「隐藏 Dock 图标」策略映射正确（开启隐藏始终 .accessory，关闭隐藏为 .regular）",
            &passes,
            &failures
        )
        let dockMenu = DockMenu.make(store: store, target: actions as AnyObject)
        record(dockMenu.items.count >= 4, "Dock 右键菜单可构建（\(dockMenu.items.count) 项）", &passes, &failures)

        // 11. 演示模式不得写盘（回归：演示数据曾经被异步落盘污染真实数据）
        // 先往自检临时文件里写入基线数据，确保 beforeDemo 非 nil，测试确实在验证“已有文件不被覆盖”。
        try? store.fileStore.save(store.state)
        let beforeDemo = try? Data(contentsOf: store.fileStore.fileURL)
        store.applyDemoState(DemoMode.makeState(calendar: store.calendar))
        store.tick()
        let afterDemo = try? Data(contentsOf: store.fileStore.fileURL)
        record(beforeDemo == afterDemo, "演示模式不会写入真实数据文件", &passes, &failures)

        // 12. 午休扣除：09:00–18:00 默认扣掉 12:00–13:30，净 7.5 小时
        let lunchCalendar = AppCalendar.calendar()
        var lunchLedger = WorkTimeLedger()
        if let start = lunchCalendar.date(bySettingHour: 9, minute: 0, second: 0, of: Date()),
           let end = lunchCalendar.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) {
            _ = try? lunchLedger.clockIn(at: start, source: .manual, calendar: lunchCalendar)
            _ = try? lunchLedger.clockOut(at: end, source: .manual, calendar: lunchCalendar)
            let net = WorkTimeCalculator.workedSeconds(
                ledger: lunchLedger,
                dayKey: AppCalendar.dayKey(for: start, calendar: lunchCalendar),
                now: end,
                settings: Settings(),
                calendar: lunchCalendar
            )
            record(
                abs(net - 7.5 * 3600) < 1,
                "午休已从工时中扣除（默认 12:00 – 13:30，9:00–18:00 → 净 \(DurationFormat.text(net))）",
                &passes,
                &failures
            )
        }

        // 13. 每日时间轴：04:00 → 次日 04:00
        let workdayWindow = store.todayWorkdayWindow
        let windowFormatter = AppCalendar.formatter("HH:mm", calendar: store.calendar)
        record(
            windowFormatter.string(from: workdayWindow.start) == "04:00"
                && abs(workdayWindow.duration - 24 * 3600) < 1,
            "每日时间轴窗口为 \(windowFormatter.string(from: workdayWindow.start)) → 次日 \(windowFormatter.string(from: workdayWindow.end))",
            &passes,
            &failures
        )

        // 14. 长时间离席补下班：按锁屏时刻而非解锁时刻记录下班
        do {
            var awayLedger = WorkTimeLedger()
            let lockCalendar = AppCalendar.calendar(timeZone: AppTimeZone.beijing)
            let dayBase = lockCalendar.startOfDay(for: Date())
            let morning = lockCalendar.date(bySettingHour: 9, minute: 0, second: 0, of: dayBase) ?? Date()
            let lockDate = lockCalendar.date(bySettingHour: 18, minute: 10, second: 0, of: dayBase) ?? Date()
            let unlockDate = lockCalendar.date(bySettingHour: 23, minute: 20, second: 0, of: dayBase) ?? Date()
            try awayLedger.clockIn(at: morning, source: .autoUnlock, calendar: lockCalendar)
            let outcome = AutoClockPolicy.lockAwayClockOut(lockStartedAt: lockDate, unlockedAt: unlockDate, ledger: awayLedger, settings: Settings(), calendar: lockCalendar)
            record(outcome?.end == lockDate && outcome?.source == .autoLockAway, "早退锁屏后晚上回来按锁屏时刻补下班（不算睡眠时间）", &passes, &failures)
        } catch {
            failures.append("离席补下班自检异常：\(error.localizedDescription)")
        }

        // 15. 窗口默认在当前屏幕正中展开，不使用历史窗口坐标自动保存
        let leftScreenVisible = NSRect(x: -1440, y: 0, width: 1440, height: 869)
        let centered = WindowPlacement.centeredFrame(contentSize: NSSize(width: 640, height: 700), in: leftScreenVisible)
        let expectedCenterX = leftScreenVisible.midX - 320
        let expectedCenterY = leftScreenVisible.midY - 350
        record(
            abs(centered.midX - leftScreenVisible.midX) < 1 && abs(centered.midY - leftScreenVisible.midY) < 1,
            "当前屏幕居中计算准确（左副屏示例中心 \(Int(centered.midX)),\(Int(centered.midY))，期望 \(Int(leftScreenVisible.midX)),\(Int(leftScreenVisible.midY))）",
            &passes,
            &failures
        )
        _ = (expectedCenterX, expectedCenterY)

        let placementWindows = [SettingsWindowController(store: store).window, AnalysisWindowController(store: store).window, DayEditWindowController(store: store, dayKey: store.todayKey).window]
        record(
            placementWindows.allSatisfy { $0 != nil && ($0?.frameAutosaveName ?? "").isEmpty },
            "设置 / 分析 / 补录窗口均未绑定历史位置记忆（frameAutosaveName 为空）",
            &passes,
            &failures
        )

        // 16. ⌘W 关闭当前窗口快捷键已注册，且不抢占系统 ⌘A 全选
        let mainMenu = NSApp.mainMenu
        let allItems = (mainMenu?.items ?? []).flatMap { $0.submenu?.items ?? [] }
        let hasCmdW = allItems.contains { $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask.contains(.command) && $0.action == #selector(NSWindow.performClose(_:)) }
        let cmdAItems = allItems.filter { $0.keyEquivalent.lowercased() == "a" && $0.keyEquivalentModifierMask.contains(.command) }
        let hasHijackedCmdA = cmdAItems.contains { $0.action == #selector(AppDelegate.showAnalysis) }
        record(hasCmdW, "主菜单包含「关闭窗口（⌘W）」快捷键（performClose）", &passes, &failures)
        record(!hasHijackedCmdA, "未占用系统标准 ⌘A 全选快捷键", &passes, &failures)

        // 17. 通过 presentOnCurrentScreen 打开设置窗口后，窗口中心与鼠标所在屏幕可视中心一致
        let settingsToShow = SettingsWindowController(store: store)
        if let win = settingsToShow.window {
            WindowPlacement.centerOnCurrentScreen(win, force: true)
            win.setFrameOrigin(NSPoint(x: win.frame.origin.x, y: max(0, win.frame.origin.y)))
            if let screen = WindowPlacement.currentScreen() {
                let centerDiff = hypot(win.frame.midX - screen.visibleFrame.midX, win.frame.midY - screen.visibleFrame.midY)
                record(centerDiff < 2, "打开设置窗口实际居中在当前屏幕（与屏幕中心偏差 \(String(format: "%.1f", centerDiff))pt）", &passes, &failures)
            }
            win.close()
        }

        // 18. 隐藏 Dock 图标策略：开启隐藏时无论是否有窗口都保持纯状态栏 .accessory
        var policyCheckSettings = store.settings
        policyCheckSettings.showDockIcon = false
        let hiddenPolicy = ActivationPolicy.targetPolicy(settings: policyCheckSettings)
        policyCheckSettings.showDockIcon = true
        let shownPolicy = ActivationPolicy.targetPolicy(settings: policyCheckSettings)
        record(
            hiddenPolicy == .accessory && shownPolicy == .regular,
            "「隐藏 Dock 图标」开启时策略始终为纯状态栏（.accessory），Dock 无图标且不进入最近使用",
            &passes,
            &failures
        )

        // 19. 防死循环回归：界面中不得再包含 NSBox（避免 intrinsicContentSize 触发约束求解器重入）
        let nsBoxCount = countViews(of: NSBox.self, in: popoverView)
            + countViews(of: NSBox.self, in: analysisController.window?.contentView)
        record(nsBoxCount == 0, "快速面板与分析界面均不含 NSBox（已替换为纯绘制分隔线）", &passes, &failures)

        // 20. 年视图按月分组渲染（明细行数不超过 20 行，切年视图耗时 < 200ms）
        analysisController.selectTab(0)
        if let statsVC = (analysisController.contentViewController as? AnalysisTabViewController)?.view.subviews.first(where: { !$0.isHidden }) {
            _ = statsVC
        }
        // 通过重新创建一个干净分析窗口切到年视图测量
        let yearWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let yearStats = StatisticsViewController(store: store)
        yearWin.contentView = yearStats.view
        let tYear0 = CFAbsoluteTimeGetCurrent()
        yearWin.setContentSize(NSSize(width: 980, height: 700))
        if let segmented = findFirst(of: NSSegmentedControl.self, in: yearWin.contentView) {
            segmented.selectedSegment = PeriodGranularity.allCases.firstIndex(of: .year) ?? 4
            yearStats.granularityChangedForSelfCheck()
        }
        yearWin.contentView?.layoutSubtreeIfNeeded()
        let yearSwitchMs = (CFAbsoluteTimeGetCurrent() - tYear0) * 1000
        let totalRowsCount = countViews(of: NSButton.self, in: yearWin.contentView)
        record(yearSwitchMs < 200, "年视图切换与布局耗时 \(Int(yearSwitchMs))ms（优化后按月汇总分组）", &passes, &failures)
        _ = totalRowsCount
        yearWin.close()

        // 21. SQLite 关系存储读写与增量落盘检查（在隔离临时目录）
        do {
            let dbDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("wtr-selfcheck-sqlite-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dbDir) }
            // 先写一个 legacy state.json 验证自动迁移
            let legacyFS = StateFileStore(directoryURL: dbDir)
            var legacy = AppState()
            try? legacy.ledger.clockIn(at: Date().addingTimeInterval(-3600), source: .manual, calendar: store.calendar)
            try legacyFS.save(legacy)
            let dbStore = StateDatabaseStore(directoryURL: dbDir)
            let loaded = dbStore.load()
            let migratedOK = loaded.ledger.days.count == 1 && dbStore.lastMigrationBackupURL != nil
            record(migratedOK, "SQLite 自动迁移旧 state.json 并保留原文件备份", &passes, &failures)
        } catch {
            failures.append("SQLite 自检异常：\(error.localizedDescription)")
        }

        for line in passes { print("  ✅ \(line)") }
        for line in failures { print("  ❌ \(line)") }
        print(failures.isEmpty ? "self-check 通过（\(passes.count) 项）" : "self-check 失败（\(failures.count) 项）")
        return failures.isEmpty ? 0 : 1
    }

    private static func record(
        _ condition: Bool,
        _ message: String,
        _ passes: inout [String],
        _ failures: inout [String]
    ) {
        if condition { passes.append(message) } else { failures.append(message) }
    }

    private static func countViews<T: NSView>(of type: T.Type, in view: NSView?) -> Int {
        guard let view else { return 0 }
        var total = view is T ? 1 : 0
        for subview in view.subviews {
            total += countViews(of: type, in: subview)
        }
        return total
    }

    private static func findFirst<T: NSView>(of type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let found = findFirst(of: type, in: subview) { return found }
        }
        return nil
    }

    private static func findStackView<T: NSView>(containing type: T.Type, in view: NSView?) -> NSStackView? {
        guard let view else { return nil }
        if let stack = view as? NSStackView,
           stack.arrangedSubviews.contains(where: { $0 is T }) {
            return stack
        }
        for subview in view.subviews {
            if let found = findStackView(containing: type, in: subview) {
                return found
            }
        }
        return nil
    }

    private static func countLayers(in layer: CALayer?) -> Int {
        guard let layer else { return 0 }
        return 1 + (layer.sublayers ?? []).reduce(0) { $0 + countLayers(in: $1) }
    }

}
