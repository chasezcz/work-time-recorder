import AppKit
import Combine
import WorkTimeCore

/// 状态栏图标控制器：负责图标与时间显示、左键弹出面板、右键弹出快捷菜单。
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let store: AppStore
    private weak var actions: AppActions?
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let popoverController: PopoverViewController
    private var cancellable: AnyCancellable?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var keyMonitor: Any?
    private var appResignActiveObserver: NSObjectProtocol?
    private var isTogglingPopover = false

    init(store: AppStore, actions: AppActions) {
        self.store = store
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popoverController = PopoverViewController(store: store, actions: actions)
        super.init()

        popover.contentViewController = popoverController
        popover.behavior = .transient
        // 关闭面板开关动画：菜单栏面板即开即关，避免快速连点时动画中途切换状态导致 AppKit 约束重入死循环。
        popover.animates = false
        popover.delegate = self

        popoverController.onModalStateChange = { [weak self] isModal in
            self?.popover.behavior = isModal ? .applicationDefined : .transient
        }
        popoverController.onRequestClose = { [weak self] in
            self?.closePopover()
        }

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.imageScaling = .scaleProportionallyDown
            button.font = Fonts.mono(12, .medium)
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseDown])
            button.setAccessibilityLabel("工时记录")
        }

        refresh()
        cancellable = store.observe { [weak self] in
            guard let self else { return }
            self.refresh()
            if self.popover.isShown {
                self.popoverController.refresh()
            }
        }
    }

    func refresh() {
        guard let button = statusItem.button else { return }
        button.image = MenuBarIcon.make(
            progress: store.todayProgress,
            isWorking: store.isWorking,
            hasRecord: store.hasTodayRecords || store.isWorking
        )

        let text = store.menuBarText
        if text.isEmpty {
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: "  \(text)",
                attributes: [.font: Fonts.mono(12, .medium)]
            )
        }
        button.toolTip = "工时记录 · \(store.statusTitle) · 今日已工作 \(DurationFormat.text(store.todayWorkedSeconds))\n左键打开面板，右键快捷操作"
        statusItem.length = NSStatusItem.variableLength
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true
        if isRightClick {
            closePopover()
            let target: AnyObject = NSApp.delegate ?? (actions as AnyObject?) ?? self
            let menu = QuickActionsMenu.make(store: store, target: target, includeStatusBarStyle: true)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
            return
        }
        togglePopover(sender)
    }

    func togglePopover(_ sender: Any?) {
        guard statusItem.button != nil, !isTogglingPopover else { return }
        isTogglingPopover = true
        defer { isTogglingPopover = false }
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        guard !popover.isShown, let button = statusItem.button else { return }
        popoverController.refresh()
        NSApp.activate(ignoringOtherApps: true)
        // 不使用手动 makeKey()：交给 popover.show 自己管理焦点，保持 transient 正常追踪外部点击。
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        installDismissMonitorsIfNeeded()
    }

    func closePopover() {
        popover.behavior = .transient
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    /// 全局监听鼠标点击：点到菜单栏其他图标、其他 App 或桌面任意位置，都会立刻收起面板。
    private func installDismissMonitorsIfNeeded() {
        guard globalClickMonitor == nil else { return }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.dismissIfClickedOutside(eventLocationScreen: NSEvent.mouseLocation)
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            // 若点击在我们自己的状态栏按钮上，交给 button action 自己处理开关切换，避免重复关闭后又弹出。
            if let button = self.statusItem.button, event.window != nil, event.window == button.window {
                return event
            }
            if let contentWindow = self.popover.contentViewController?.view.window,
               event.window === contentWindow {
                return event
            }
            self.dismissIfClickedOutside(eventLocationScreen: NSEvent.mouseLocation)
            return event
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            // Esc 关闭快速面板（模态弹窗打开时不拦截）
            if event.keyCode == 53, self.popover.behavior == .transient {
                self.closePopover()
                return nil
            }
            return event
        }

        appResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                self.dismissIfClickedOutside(eventLocationScreen: NSEvent.mouseLocation)
            }
        }
    }

    private func dismissIfClickedOutside(eventLocationScreen location: NSPoint) {
        guard popover.isShown, popover.behavior == .transient else { return }
        if let contentWindow = popover.contentViewController?.view.window, contentWindow.frame.contains(location) {
            return
        }
        if let button = statusItem.button, button.window?.frame.contains(location) == true {
            return
        }
        closePopover()
    }

    private func removeDismissMonitors() {
        if let monitor = globalClickMonitor { NSEvent.removeMonitor(monitor); globalClickMonitor = nil }
        if let monitor = localClickMonitor { NSEvent.removeMonitor(monitor); localClickMonitor = nil }
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor); keyMonitor = nil }
        if let observer = appResignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appResignActiveObserver = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeDismissMonitors()
        popover.behavior = .transient
    }

    /// 演示/截图模式：主动展开面板。
    func showPopoverForDemo() {
        if !popover.isShown {
            openPopover()
        }
    }
}
