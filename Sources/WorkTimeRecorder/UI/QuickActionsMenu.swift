import AppKit
import WorkTimeCore

/// 状态栏右键与 Dock 右键共用的快捷菜单构建器。
/// 同一个菜单同时服务两个入口，保证“隐藏 Dock 图标”后所有能力仍然触手可及。
@MainActor
enum QuickActionsMenu {
    static func make(
        store: AppStore,
        target: AnyObject,
        includeStatusBarStyle: Bool = true
    ) -> NSMenu {
        let menu = NSMenu(title: "工时记录快捷菜单")
        menu.autoenablesItems = false

        let summary = NSMenuItem(title: summaryTitle(store: store), action: nil, keyEquivalent: "")
        summary.isEnabled = false
        summary.image = UI.symbolImage(store.isWorking ? "clock.fill" : "clock", size: 12, weight: .medium)
        menu.addItem(summary)
        menu.addItem(.separator())

        if store.isWorking {
            add(
                to: menu,
                title: "下班打卡",
                symbol: "moon.stars.fill",
                selector: #selector(AppDelegate.menuClockOut),
                key: "d",
                target: target
            )
        } else {
            add(
                to: menu,
                title: "上班打卡",
                symbol: "sun.max.fill",
                selector: #selector(AppDelegate.menuClockIn),
                key: "b",
                target: target
            )
        }
        if store.canUndoClockOut {
            add(
                to: menu,
                title: "撤销下班（回来加班）",
                symbol: "arrow.uturn.backward",
                selector: #selector(AppDelegate.menuUndoClockOut),
                target: target
            )
        }

        menu.addItem(.separator())
        add(
            to: menu,
            title: store.hasTodayRecords ? "编辑今日打卡记录…" : "补录今日打卡记录…",
            symbol: "pencil.and.list.clipboard",
            selector: #selector(AppDelegate.showTodayEditor),
            key: "e",
            target: target
        )

        if includeStatusBarStyle {
            let styleItem = NSMenuItem(title: "状态栏显示方式", action: nil, keyEquivalent: "")
            styleItem.image = UI.symbolImage("menubar.rectangle", size: 13, weight: .medium)
            let submenu = NSMenu(title: "状态栏显示方式")
            submenu.autoenablesItems = false
            for style in MenuBarStyle.allCases {
                let item = NSMenuItem(
                    title: style.title,
                    action: #selector(AppDelegate.selectMenuBarStyle(_:)),
                    keyEquivalent: ""
                )
                item.target = target
                item.tag = style == .iconAndTime ? 1 : 0
                item.state = store.settings.menuBarStyle == style ? .on : .off
                submenu.addItem(item)
            }
            styleItem.submenu = submenu
            menu.addItem(styleItem)
        }

        menu.addItem(.separator())
        add(to: menu, title: "工时统计与分析…", symbol: "chart.bar.xaxis", selector: #selector(AppDelegate.showAnalysis), key: "a", target: target)
        add(to: menu, title: "导出 CSV…", symbol: "square.and.arrow.up", selector: #selector(AppDelegate.showExport), target: target)
        add(to: menu, title: "设置…", symbol: "gearshape", selector: #selector(AppDelegate.showSettings), key: ",", target: target)

        menu.addItem(.separator())
        add(to: menu, title: "退出工时记录", symbol: "power", selector: #selector(NSApplication.terminate(_:)), key: "q", target: nil)
        return menu
    }

    private static func summaryTitle(store: AppStore) -> String {
        if store.isWorking {
            return "上班中 · 今日已工作 \(DurationFormat.text(store.todayWorkedSeconds))"
        }
        if store.hasTodayRecords {
            return "已下班 · 今日共工作 \(DurationFormat.text(store.todayWorkedSeconds))"
        }
        return "\(store.statusTitle) · \(store.todayIsOffDay ? "今天休息" : "尚未打卡")"
    }

    private static func add(
        to menu: NSMenu,
        title: String,
        symbol: String,
        selector: Selector,
        key: String = "",
        target: AnyObject?
    ) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = target
        item.image = UI.symbolImage(symbol, size: 13, weight: .medium)
        menu.addItem(item)
    }
}
