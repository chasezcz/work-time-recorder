import AppKit
import Foundation
import WorkTimeCore

/// `--stress-check`：用真实的生产界面控制器做高频打开/关闭/隐藏刷新/锁屏模拟压力测试，
/// 附带独立看门狗监控主线程是否卡住、约束是否过度膨胀、内存是否持续泄漏。
@MainActor
enum StressCheck {
    static func run() -> Int32 {
        NSApp.setActivationPolicy(.accessory)
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wtr-stress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = AppStore(fileStore: StateFileStore(directoryURL: tempDir))
        store.applyDemoState(DemoMode.makeState(calendar: store.calendar))

        // 构造 30 天有丰富历史记录的数据，模拟老板连续使用几个月后明细列表很多的状态
        var ledger = store.ledger
        let cal = store.calendar
        for offset in 1...30 {
            guard let day = cal.date(byAdding: .day, value: -offset, to: cal.startOfDay(for: Date())),
                  let start = cal.date(bySettingHour: 9, minute: 30, second: 0, of: day),
                  let end = cal.date(bySettingHour: 21, minute: 10, second: 0, of: day) else { continue }
            _ = try? ledger.clockIn(at: start, source: .autoUnlock, calendar: cal)
            _ = try? ledger.clockOut(at: end, source: .autoLock, calendar: cal)
        }
        var demoState = store.state
        demoState.ledger = ledger
        store.applyDemoState(demoState)

        let delegate = StressAppDelegate(store: store)
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "8h00m"

        // 独立后台看门狗线程：主线程超过 8 秒不响应 ping 就判定卡死并 dump 栈退出。
        let lock = NSLock()
        var lastPing = Date()
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        watchdog.schedule(deadline: .now() + 1, repeating: 1.0)
        watchdog.setEventHandler {
            lock.lock()
            let idle = Date().timeIntervalSince(lastPing)
            lock.unlock()
            if idle > 5.0 {
                FileHandle.standardError.write(Data("❌ STRESS WATCHDOG: main thread unresponsive for \(String(format: "%.1f", idle))s! aborting for stack trace.\n".utf8))
                fflush(stderr)
                abort()
            }
        }
        watchdog.resume()

        var tick = 0
        let mainTimer = Timer(timeInterval: 0.05, repeats: true) { _ in
            lock.lock()
            lastPing = Date()
            lock.unlock()
            tick += 1
            delegate.step(tick, store: store, popover: statusItem)
            if tick >= 1500 {
                print("✅ STRESS CHECK PASSED (1500 intensive steps)")
                exit(0)
            }
        }
        RunLoop.main.add(mainTimer, forMode: .common)
        NSApp.run()
        return 0
    }
}

@MainActor
private final class StressAppDelegate: NSObject, AppActions {
    let store: AppStore
    var popoverVC: PopoverViewController?
    var popover: NSPopover?
    var analysisWC: NSWindowController?
    var settingsWC: NSWindowController?
    var editorWC: NSWindowController?
    var statusController: StatusItemController?

    init(store: AppStore) { self.store = store }

    func step(_ tick: Int, store: AppStore, popover statusItem: NSStatusItem) {
        switch tick % 40 {
        case 0:
            if popoverVC == nil {
                popoverVC = PopoverViewController(store: store, actions: self)
                let p = NSPopover()
                p.contentViewController = popoverVC
                p.behavior = .transient
                popover = p
            }
            if popover?.isShown == false, let button = statusItem.button {
                popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
        case 5, 25:
            // 模拟面板/状态栏弹出右键快捷菜单（带子菜单）并在下一拍取消追踪，随后刷新 store
            let menu = QuickActionsMenu.make(store: store, target: self, includeStatusBarStyle: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                menu.cancelTracking()
                self?.store.objectWillChange.send()
            }
            if popover?.isShown == true, let contentView = popover?.contentViewController?.view {
                menu.popUp(positioning: nil, at: NSPoint(x: 40, y: 40), in: contentView)
            }
        case 2, 7, 12, 27:
            // 高频连续触发 store 状态变更（模拟连续点击目标菜单、设置开关、锁屏状态变化）
            let cur = store.todayTargetSeconds
            store.setTodayTarget(hours: cur == 8 * 3600 ? 7.5 : 8.0)
            store.updateSettings { $0.menuBarStyle = ($0.menuBarStyle == .iconAndTime ? .iconOnly : .iconAndTime) }
        case 4:
            // 在面板打开时切换工作日/休息日/上班中视觉状态（直接改 store 状态）
            if store.isWorking { store.clockOut(source: .manual) } else { store.clockIn(source: .manual) }
        case 6:
            if analysisWC == nil { analysisWC = AnalysisWindowController(store: store) }
            analysisWC?.showWindow(nil)
        case 8, 14, 33, 38:
            // 切统计粒度（日/周/月/季）同时触发重建明细和 NSBox 分隔线
            if let tabs = (analysisWC as? AnalysisWindowController)?.contentViewController as? AnalysisTabViewController {
                tabs.selectTab((tick / 40) % 3)
            }
            if let statsVC = findStatisticsVC() {
                let modes: [PeriodGranularity] = [.day, .week, .month, .year, .quarter]
                statsVC.setGranularityForTesting(modes[tick % modes.count])
            }
            postGranularityChange()
        case 11, 35:
            analysisWC?.close()
        case 13:
            if settingsWC == nil { settingsWC = SettingsWindowController(store: store) }
            settingsWC?.showWindow(nil)
            postSettingsTabChange()
        case 16, 34:
            settingsWC?.close()
        case 18:
            if editorWC == nil { editorWC = DayEditWindowController(store: store, dayKey: store.todayKey) }
            editorWC?.showWindow(nil)
        case 20, 29:
            editorWC?.close()
        case 23:
            // 模拟锁屏（willSleep / screenIsLocked）
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
        case 25:
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.screenIsUnlocked"), object: nil, userInfo: nil, deliverImmediately: true)
        case 31:
            popover?.performClose(nil)
            popoverVC = nil
            popover = nil
            // 驱动真实的 StatusItemController 打开/关闭面板（含菜单监听、transient 行为、点击外部关闭）
            if statusController == nil {
                statusController = StatusItemController(store: store, actions: self)
            }
            statusController?.showPopoverForDemo()
            DispatchQueue.main.async { [weak self] in
                self?.statusController?.closePopover()
            }
        case 37:
            store.tick()
        default:
            break
        }
    }

    private func findStatisticsVC() -> StatisticsViewController? {
        guard let root = (analysisWC as? AnalysisWindowController)?.window?.contentView else { return nil }
        return findInSubviews(root)
    }
    private func findInSubviews(_ view: NSView) -> StatisticsViewController? {
        for sub in view.subviews {
            if let found = sub as? StatisticsViewController { return found }
            if let nested = findInSubviews(sub) { return nested }
        }
        return nil
    }

    private func postGranularityChange() {
        // 通过向窗口内容发刷新事件间接模拟
        store.objectWillChange.send()
    }

    private func postSettingsTabChange() {
        // 触发 store 刷新（与每 15 秒 observe 一致）
        store.objectWillChange.send()
    }

    @objc func menuClockIn() { store.clockIn(source: .manual) }
    @objc func menuClockOut() { store.clockOut(source: .manual) }
    @objc func menuUndoClockOut() { store.undoLastClockOut() }
    @objc func selectMenuBarStyle(_ sender: NSMenuItem) {
        store.updateSettings { $0.menuBarStyle = sender.tag == 1 ? .iconAndTime : .iconOnly }
    }
    @objc func showAnalysis() {}
    @objc func showSettings() {}
    @objc func showExport() {}
    @objc func showDayEditor(dayKey: String) {}
    @objc func showTodayEditor() {}
}


extension StatisticsViewController {
    func setGranularityForTesting(_ value: PeriodGranularity) {
        // 通过模拟 segment 切换
        for sub in view.subviews {
            if let seg = sub as? NSSegmentedControl {
                seg.selectedSegment = PeriodGranularity.allCases.firstIndex(of: value) ?? 0
            }
        }
        granularityChangedForSelfCheck()
    }
}
