import AppKit
import Foundation
import WorkTimeCore

/// 打开主窗口/设置窗口/补录窗口的统一入口，供状态栏面板与菜单调用。
@MainActor
protocol AppActions: AnyObject {
    func showAnalysis()
    func showSettings()
    func showExport()
    func showDayEditor(dayKey: String)
    func showTodayEditor()
}

extension AppActions {
    func showExport() {}
    func showDayEditor(dayKey: String) {}
    func showTodayEditor() {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, AppActions {
    private var statusItemController: StatusItemController?
    private var analysisWindowController: AnalysisWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var dayEditWindowController: DayEditWindowController?
    private var instanceLockFileDescriptor: Int32 = -1

    private lazy var store: AppStore = .shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()

        if CommandLine.arguments.contains("--self-check") {
            // 自检一律使用隔离的临时数据目录，绝不读写用户真实的 state.json。
            let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("work-time-recorder-selfcheck-\(UUID().uuidString)", isDirectory: true)
            let isolatedStore = AppStore(fileStore: StateFileStore(directoryURL: tempDir))
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let code = SelfCheck.run(store: isolatedStore, actions: self)
            exit(code)
        }
        let isDemoPreview = CommandLine.arguments.contains("--demo")
        let isCelebratePreview = CommandLine.arguments.contains("--celebrate-demo")

        if isDemoPreview || isCelebratePreview {
            // 演示与动画预览一律使用独立的内存/临时账本，不监听真实锁屏、不读写真实 state.json。
            let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("work-time-recorder-demo-\(UUID().uuidString)", isDirectory: true)
            store = AppStore(fileStore: StateFileStore(directoryURL: tempDir))
            store.applyDemoState(DemoMode.makeState(calendar: store.calendar))
        } else {
            WindowPlacement.clearLegacySavedFrames()
            // 防止从 dist/ 与 /Applications 同时启动两个进程写同一个 state.json。
            guard acquireSingleInstanceLock() else {
                NSLog("[WorkTimeRecorder] 检测到已有实例在运行，本实例直接退出。")
                NSApp.activate(ignoringOtherApps: true)
                exit(0)
            }
        }

        store.start()
        ActivationPolicy.install(store: store)
        statusItemController = StatusItemController(store: store, actions: self)
        installWindowLifecycleObservers()
        if isDemoPreview {
            showAnalysis()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.statusItemController?.showPopoverForDemo()
            }
        }

        if isCelebratePreview {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                ClockOutCelebrationPresenter.shared.celebrate(workedSeconds: 8 * 3600 + 32 * 60)
            }
        }
    }

    /// 窗口关闭时立即释放窗口控制器，让视图树与约束被销毁（绝不保留隐藏窗口在后台每 15 秒刷新重建列表）。
    private func installWindowLifecycleObservers() {
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let closing = note.object as? NSWindow else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let wc = self.analysisWindowController, wc.window === closing {
                    self.analysisWindowController = nil
                }
                if let wc = self.settingsWindowController, wc.window === closing {
                    self.settingsWindowController = nil
                }
                if let wc = self.dayEditWindowController, wc.window === closing {
                    self.dayEditWindowController = nil
                }
            }
        }

        // 锁屏/休眠瞬间主动关闭菜单栏面板，避免半开的浮层跨锁屏残留导致 AppKit 场景状态异常。
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.statusItemController?.closePopover()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.statusItemController?.closePopover()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.flushOnExit()
        releaseSingleInstanceLock()
    }

    private func lockFileURL() -> URL {
        store.fileStore.directoryURL.appendingPathComponent("instance.lock")
    }

    private func acquireSingleInstanceLock() -> Bool {
        let fd = open(lockFileURL().path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return true } // 无法创建锁文件时不阻止启动
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        instanceLockFileDescriptor = fd
        return true
    }

    private func releaseSingleInstanceLock() {
        if instanceLockFileDescriptor >= 0 {
            flock(instanceLockFileDescriptor, LOCK_UN)
            close(instanceLockFileDescriptor)
            instanceLockFileDescriptor = -1
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 点击 Dock 图标：若正开着编辑窗口则置前，否则打开工时分析。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || store.settings.showDockIcon {
            showAnalysis()
        }
        return true
    }

    /// Dock 右键菜单：快速上下班打卡与常用入口。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockMenu.make(store: store, target: self)
    }

    @objc func showAnalysis() {
        // 打开主窗口前先收起菜单栏快速面板；若开启了「隐藏 Dock 图标」，窗口打开期间临时进入常规模式以支持 ⌘W 和顶部菜单栏，
        // 等最后一个主窗口关闭后再自动隐藏 Dock 图标。
        statusItemController?.closePopover()
        if analysisWindowController == nil {
            analysisWindowController = AnalysisWindowController(store: store)
        }
        analysisWindowController?.presentOnCurrentScreen()
    }

    @objc func showExport() {
        showAnalysis()
        analysisWindowController?.selectTab(2)
    }

    @objc func showSettings() {
        statusItemController?.closePopover()
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(store: store)
        }
        settingsWindowController?.presentOnCurrentScreen()
    }

    func showDayEditor(dayKey: String) {
        statusItemController?.closePopover()
        if dayEditWindowController == nil {
            dayEditWindowController = DayEditWindowController(store: store, dayKey: dayKey)
        } else {
            dayEditWindowController?.edit(dayKey: dayKey)
        }
        dayEditWindowController?.showWindow(nil)
        ActivationPolicy.reconcile(settings: store.settings)
    }

    @objc func showTodayEditor() {
        showDayEditor(dayKey: store.todayKey)
    }

    @objc func menuClockIn() {
        if !store.isWorking {
            store.clockIn(source: .manual)
        }
    }

    @objc func menuClockOut() {
        if store.isWorking {
            store.clockOut(source: .manual)
        }
    }

    @objc func menuUndoClockOut() {
        store.undoLastClockOut()
    }

    @objc func selectMenuBarStyle(_ sender: NSMenuItem) {
        let style: MenuBarStyle = sender.tag == 1 ? .iconAndTime : .iconOnly
        store.updateSettings { $0.menuBarStyle = style }
    }

    @objc func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    // MARK: - 主菜单

    private func buildMainMenu() {
        let appName = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "工时记录"
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于\(appName)", action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏\(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出\(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let recordItem = NSMenuItem()
        mainMenu.addItem(recordItem)
        let recordMenu = NSMenu(title: "打卡")
        recordItem.submenu = recordMenu
        let clockInItem = recordMenu.addItem(withTitle: "上班打卡", action: #selector(menuClockIn), keyEquivalent: "b")
        clockInItem.keyEquivalentModifierMask = [.command, .shift]
        clockInItem.target = self
        let clockOutItem = recordMenu.addItem(withTitle: "下班打卡", action: #selector(menuClockOut), keyEquivalent: "d")
        clockOutItem.keyEquivalentModifierMask = [.command, .shift]
        clockOutItem.target = self
        recordMenu.addItem(.separator())
        let editItem = recordMenu.addItem(withTitle: "编辑今日打卡记录…", action: #selector(editTodayRecordMenu), keyEquivalent: "e")
        editItem.keyEquivalentModifierMask = [.command, .shift]
        editItem.target = self
        let analysisItem = recordMenu.addItem(withTitle: "工时统计与分析…", action: #selector(showAnalysis), keyEquivalent: "1")
        analysisItem.target = self

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowItem.submenu = windowMenu
        // ⌘W 关闭当前窗口：NSWindow.performClose 由 AppKit 自动路由到当前 key window（且会触发编辑窗口未保存确认）。
        let closeItem = windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeItem.target = nil
        let miniItem = windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        miniItem.target = nil
        windowMenu.addItem(.separator())
        let bringAll = windowMenu.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        bringAll.target = nil
        windowMenu.addItem(.separator())
        let statsMenuItem = windowMenu.addItem(withTitle: "工时分析", action: #selector(showAnalysis), keyEquivalent: "1")
        statsMenuItem.target = self

        NSApp.mainMenu = mainMenu
    }

    @objc private func editTodayRecordMenu() {
        showTodayEditor()
    }
}
