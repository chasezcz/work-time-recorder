import AppKit

/// 工时分析窗口：统计 / 节假日 / 导出。
@MainActor
final class AnalysisWindowController: NSWindowController {
    init(store: AppStore) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "工时分析"
        window.minSize = NSSize(width: 920, height: 620)
        // 常规窗口行为：支持全屏，并按台前调度分组管理。
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentViewController = AnalysisTabViewController(store: store)
        window.setContentSize(NSSize(width: 980, height: 700))
        window.isReleasedWhenClosed = false
        super.init(window: window)
        // 不设置 setFrameAutosaveName：默认每次在当前屏幕可视区域正中间展开。
        WindowPlacement.centerOnCurrentScreen(window, force: true)
    }

    func presentOnCurrentScreen() {
        guard let window else { return }
        if let currentScreen = WindowPlacement.currentScreen(), window.screen != currentScreen {
            WindowPlacement.centerOnCurrentScreen(window, force: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .workTimeWindowDidPresent, object: window)
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NotificationCenter.default.post(name: .workTimeWindowDidPresent, object: window)
    }

    func selectTab(_ index: Int) {
        (contentViewController as? AnalysisTabViewController)?.selectTab(index)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// 顶部标签 + 内容容器。
@MainActor
final class AnalysisTabViewController: NSViewController {
    private let store: AppStore
    private lazy var segmented: NSSegmentedControl = {
        let control = NSSegmentedControl(
            labels: ["统计", "节假日", "导出"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(segmentChanged(_:))
        )
        control.selectedSegment = 0
        control.translatesAutoresizingMaskIntoConstraints = false
        return control
    }()

    private lazy var pages: [NSViewController] = [
        StatisticsViewController(store: store),
        HolidayViewController(store: store),
        ExportViewController(store: store)
    ]

    private let container = NSView()
    private var currentIndex = -1

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(segmented)
        root.addSubview(container)
        NSLayoutConstraint.activate([
            segmented.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            segmented.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 12),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        view = root
        show(index: 0)
    }

    func selectTab(_ index: Int) {
        guard index >= 0, index < pages.count else { return }
        _ = view
        segmented.selectedSegment = index
        show(index: index)
    }

    @objc private func segmentChanged(_ sender: NSSegmentedControl) {
        show(index: sender.selectedSegment)
    }

    private var pageViews: [NSView] = []

    private func show(index: Int) {
        guard index >= 0, index < pages.count, index != currentIndex else { return }
        if pageViews.isEmpty {
            // 三个页面只创建一次，切标签只切显隐：保留各自滚动位置和选择状态，也不会触发窗口尺寸抖动。
            preferredContentSize = NSSize(width: 980, height: 700)
            for page in pages {
                addChild(page)
                let pageView = page.view
                pageView.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(pageView)
                NSLayoutConstraint.activate([
                    pageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    pageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    pageView.topAnchor.constraint(equalTo: container.topAnchor),
                    pageView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
                ])
                pageViews.append(pageView)
            }
        }
        currentIndex = index
        for (idx, view) in pageViews.enumerated() {
            view.isHidden = (idx != index)
        }
        // 切到某个标签时再刷新该页数据（隐藏标签不做重绘），并通知页面自适应一次布局。
        if let stats = pages[index] as? StatisticsViewController { stats.refreshFromShow() }
        (pages[index] as? ExportViewController)?.refreshIfNeeded()
    }
}
