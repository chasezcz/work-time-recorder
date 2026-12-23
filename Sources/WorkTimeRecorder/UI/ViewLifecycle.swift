import AppKit
import Combine

extension Notification.Name {
    static let workTimeWindowDidPresent = Notification.Name("WorkTimeRecorder.windowDidPresent")
}

extension NSViewController {
    /// 只在窗口可见时响应后台状态变化；窗口重新展示时由 workTimeWindowDidPresent 触发一次刷新。
    func observeWhileVisible(store: AppStore, refresh: @escaping () -> Void) -> AnyCancellable? {
        _ = view
        return store.observe { [weak self] in
            guard let self, self.view.window?.isVisible == true, !self.view.isHidden else { return }
            refresh()
        }
    }
}
