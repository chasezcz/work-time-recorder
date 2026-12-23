import AppKit
import Combine
import WorkTimeCore

/// 状态栏图标控制器：负责图标与时间显示、左键弹出面板、右键弹出快捷菜单。
@MainActor
final class StatusItemController: NSObject {
    private let store: AppStore
    private weak var actions: AppActions?
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let popoverController: PopoverViewController
    private var cancellable: AnyCancellable?

    init(store: AppStore, actions: AppActions) {
        self.store = store
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popoverController = PopoverViewController(store: store, actions: actions)
        super.init()

        popover.contentViewController = popoverController
        popover.behavior = .transient
        popover.animates = true
        popoverController.onModalStateChange = { [weak self] isModal in
            self?.popover.behavior = isModal ? .applicationDefined : .transient
        }
        popoverController.onRequestClose = { [weak self] in
            self?.popover.performClose(nil)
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
            // 不指定前景色，让系统在菜单栏高亮/深色模式下自动切换文字颜色。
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
            popover.performClose(nil)
            let target: AnyObject = NSApp.delegate ?? (actions as AnyObject?) ?? self
            let menu = QuickActionsMenu.make(store: store, target: target, includeStatusBarStyle: true)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
            return
        }
        togglePopover(sender)
    }

    func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popoverController.refresh()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// 演示/截图模式：主动展开面板。
    func showPopoverForDemo() {
        if !popover.isShown {
            togglePopover(nil)
        }
    }
}
