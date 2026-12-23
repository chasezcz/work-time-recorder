import AppKit
import WorkTimeCore

/// 统一管理应用的激活形态（Dock 图标显隐）：
///
/// 关键设计（已在 macOS 实测验证）：
/// - 只要应用被切换到 `.regular`（带 Dock 图标）并显示过窗口，macOS 就会把它写入 Dock 的
///   “最近使用的 App”（`com.apple.dock recent-apps`）列表；之后即使切回 `.accessory`，
///   Dock 的最近使用区域依然会挂着它的图标，直到被其他应用挤掉。
/// - 而在 `.accessory` 模式下直接打开 `.titled` 主窗口并 `NSApp.activate` + `makeKeyAndOrderFront`，
///   窗口完全可以成为 key/main 窗口，顶部菜单栏与 ⌘W（通过主菜单 performClose）均正常工作，
///   且不会进入 Dock 的最近使用列表。
///
/// 因此规则非常简单且严格：
/// - Info.plist 设置 `LSUIElement = true`：保证进程在启动第 0 毫秒就是状态栏模式，绝不在启动瞬间进入 Dock「最近使用」列表；
/// - 开启「隐藏 Dock 图标」（`showDockIcon == false`）→ **任何时候**都是 `.accessory`（纯状态栏）；
/// - 关闭「隐藏 Dock 图标」（`showDockIcon == true`）→ `.regular`（常驻 Dock，显式请求 Dock 显示）。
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

        // 系统在某些场景（例如打开窗口、点击 Dock 区域）可能会临时改变激活策略，
        // 当开启「隐藏 Dock 图标」时，在下一个 RunLoop 将其纠正回纯状态栏，杜绝 Dock 图标残留。
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { notification in
            guard let window = notification.object as? NSWindow, isMainWindow(window) else { return }
            Task { @MainActor in
                guard let store = ActivationPolicy.observedStore else { return }
                ActivationPolicy.reconcile(settings: store.settings)
            }
        }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        if window is NSPanel { return false }
        guard window.styleMask.contains(.titled) else { return false }
        if String(describing: type(of: window)).contains("Popover") { return false }
        return true
    }

    static func targetPolicy(settings: Settings) -> NSApplication.ActivationPolicy {
        settings.showDockIcon ? .regular : .accessory
    }

    static func reconcile(settings: Settings) {
        let target = targetPolicy(settings: settings)
        applyPolicy(target)
        // 在启动早期（applicationDidFinishLaunching 同步段）macOS 会推迟应用策略切换，下一拍再复核一次确保生效。
        DispatchQueue.main.async { [target] in
            applyPolicy(target)
        }
    }

    private static func applyPolicy(_ target: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    /// 打开主窗口前确保策略一致（隐藏 Dock 图标模式下不切换激活策略，直接激活窗口即可）。
    static func prepareForMainWindow() {
        // no-op：保持当前激活策略，不做 .regular 临时切换。
    }
}
