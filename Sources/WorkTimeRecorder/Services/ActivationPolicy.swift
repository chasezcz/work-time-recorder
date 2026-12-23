import AppKit
import WorkTimeCore

/// 统一管理应用激活形态（Dock 图标显隐）：
/// - Info.plist 设置 `LSUIElement = true`，保证启动即为纯状态栏模式；
/// - 开启「隐藏 Dock 图标」（`showDockIcon == false`）时：**任何时候都保持 `.accessory`**，
///   打开窗口直接展示窗口本身（已实测窗口可正常显示与接收焦点、按 `⌘W` 可关闭），
///   不切 `.regular`，因此既不会在 Dock 出现运行图标，也**不会进入 Dock 的「最近使用的应用」列表**；
/// - 关闭「隐藏 Dock 图标」（`showDockIcon == true`）时：切为 `.regular` 常驻 Dock。
@MainActor
enum ActivationPolicy {
    private static var isInstalled = false
    private static weak var observedStore: AppStore?

    static func install(store: AppStore) {
        observedStore = store
        guard !isInstalled else {
            reconcile(settings: store.settings)
            return
        }
        isInstalled = true
        reconcile(settings: store.settings)
    }

    static func targetPolicy(settings: Settings) -> NSApplication.ActivationPolicy {
        settings.showDockIcon ? .regular : .accessory
    }

    static func reconcile(settings: Settings) {
        let target = targetPolicy(settings: settings)
        apply(target)
        // 启动早期 macOS 会推迟策略生效，下一轮 RunLoop 再复核一次确保一致
        DispatchQueue.main.async { apply(target) }
    }

    private static func apply(_ target: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }
}
