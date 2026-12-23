import AppKit

/// 窗口定位工具：每次打开窗口时默认居中在“当前屏幕”（鼠标所在的屏幕）可视区域正中间，
/// 不依赖系统历史窗口位置记忆（避免恢复到旧屏幕左下角或其他屏幕坐标系）。
enum WindowPlacement {
    /// 纯函数：在给定可视区域内居中一个指定尺寸的窗口（排除菜单栏、Dock 占用的区域）。
    static func centeredFrame(contentSize: NSSize, in visibleFrame: NSRect) -> NSRect {
        let width = min(contentSize.width, max(200, visibleFrame.width))
        let height = min(contentSize.height, max(200, visibleFrame.height))
        let originX = visibleFrame.midX - width / 2
        let originY = visibleFrame.midY - height / 2
        return NSRect(
            x: originX.rounded(.down),
            y: originY.rounded(.down),
            width: width,
            height: height
        )
    }

    /// 当前用户正在看的屏幕：优先取鼠标指针所在的屏幕（从状态栏或 Dock 打开时就是点击所在的那块屏），
    /// 其次取主屏。
    static func currentScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    static func centerOnCurrentScreen(_ window: NSWindow, force: Bool = false) {
        // 已经可见且没被要求强制移动时，保持用户摆放的位置，只把窗口提到前台。
        guard force || !window.isVisible else { return }
        guard let screen = currentScreen() ?? window.screen ?? NSScreen.main else {
            window.center()
            return
        }
        let rawContent = window.contentView?.bounds.size ?? window.contentLayoutRect.size
        let contentSize = rawContent.width > 100 && rawContent.height > 100 ? rawContent : window.frame.size
        let contentOrigin = NSPoint(x: 0, y: 0)
        let contentRect = NSRect(origin: contentOrigin, size: contentSize)
        let frameSize = window.frameRect(forContentRect: contentRect).size
        let frameRect = centeredFrame(contentSize: frameSize, in: screen.visibleFrame)
        window.setFrame(frameRect, display: true)
    }

    /// 清理旧版本保存在 defaults 里的窗口坐标（左下角偏移、跨屏坐标等）。
    static func clearLegacySavedFrames() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame WorkTime") {
            defaults.removeObject(forKey: key)
        }
    }
}
