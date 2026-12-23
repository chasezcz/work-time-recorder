import AppKit

/// Dock 右键菜单：复用统一快捷动作菜单。
@MainActor
enum DockMenu {
    static func make(store: AppStore, target: AnyObject) -> NSMenu {
        QuickActionsMenu.make(store: store, target: target, includeStatusBarStyle: false)
    }
}
