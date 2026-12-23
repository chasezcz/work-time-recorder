import AppKit
import WorkTimeCore

/// 离屏渲染各界面预览图（用于 UI 回归检查，不弹窗、不写真实数据、不碰用户文件）。
@MainActor
enum UIPreviewRenderer {
    static func run(directory: String) -> Int32 {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("work-time-recorder-ui-preview-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = AppStore(fileStore: StateFileStore(directoryURL: tempDir))
        var demo = DemoMode.makeState(calendar: store.calendar)
        let cal = store.calendar
        let todayStart = cal.startOfDay(for: Date())
        var ledger = WorkTimeLedger(days: demo.ledger.days)
        ledger.removeDay(store.todayKey)
        let morningStart = cal.date(bySettingHour: 9, minute: 30, second: 0, of: todayStart) ?? todayStart
        let morningEnd = cal.date(bySettingHour: 12, minute: 0, second: 0, of: todayStart) ?? todayStart
        let afternoonStart = cal.date(bySettingHour: 13, minute: 30, second: 0, of: todayStart) ?? todayStart
        _ = try? ledger.clockIn(at: morningStart, source: .autoUnlock, calendar: cal)
        _ = try? ledger.clockOut(at: morningEnd, source: .manual, calendar: cal)
        _ = try? ledger.clockIn(at: afternoonStart, source: .manual, calendar: cal)
        demo.ledger = ledger
        store.applyDemoState(demo)

        let actions = PreviewActions()

        // 1. 快速面板（上班中 / 已下班）
        let popover = PopoverViewController(store: store, actions: actions)
        renderFreeView(popover.view, to: dir.appendingPathComponent("popover-working.png"))

        var closedState = store.state
        var closedDays = closedState.ledger.days
        for key in closedDays.keys {
            var itemDay = closedDays[key]!
            for idx in itemDay.sessions.indices where itemDay.sessions[idx].isActive {
                itemDay.sessions[idx].end = itemDay.sessions[idx].start.addingTimeInterval(9 * 3600)
                itemDay.sessions[idx].endSource = .autoLock
            }
            closedDays[key] = itemDay
        }
        closedState.ledger = WorkTimeLedger(days: closedDays)
        store.applyDemoState(closedState)
        popover.refresh()
        renderFreeView(popover.view, to: dir.appendingPathComponent("popover-closed.png"))

        // 2. 编辑/补录窗口（放一段跨午夜加班记录以便查看“次日”效果）
        var editDemo = demo
        var editLedger = WorkTimeLedger(days: demo.ledger.days)
        editLedger.removeDay(store.todayKey)
        _ = try? editLedger.clockIn(at: morningStart, source: .autoUnlock, calendar: cal)
        _ = try? editLedger.clockOut(at: morningEnd, source: .manual, calendar: cal)
        _ = try? editLedger.clockIn(at: afternoonStart, source: .manual, calendar: cal)
        editDemo.ledger = editLedger
        store.applyDemoState(editDemo)
        let editorController = DayEditWindowController(store: store, dayKey: store.todayKey)
        if let content = editorController.window?.contentView {
            renderView(content, size: NSSize(width: 640, height: 500), to: dir.appendingPathComponent("day-editor.png"))
        }
        editorController.window?.close()

        // 3. 设置三个分页
        for (tab, name) in [(0, "settings-general.png"), (1, "settings-clock.png"), (2, "settings-data.png")] {
            let vc = SettingsViewController(store: store)
            _ = vc.view
            vc.selectTab(tab)
            renderView(vc.view, size: NSSize(width: 640, height: 700), to: dir.appendingPathComponent(name))
        }

        // 4. 分析三个分页
        renderView(StatisticsViewController(store: store).view, size: NSSize(width: 980, height: 680), to: dir.appendingPathComponent("statistics-week.png"))
        let exportVC = ExportViewController(store: store)
        renderView(exportVC.view, size: NSSize(width: 980, height: 560), to: dir.appendingPathComponent("export.png"))

        // 5. 分析整窗在切到“导出”标签时窗口尺寸必须保持稳定
        let analysis = AnalysisWindowController(store: store)
        if let win = analysis.window {
            win.setContentSize(NSSize(width: 980, height: 700))
            let before = win.frame.size
            analysis.selectTab(2)
            let after = win.frame.size
            print("切换标签窗口尺寸稳定性：\(Int(before.width))x\(Int(before.height)) -> \(Int(after.width))x\(Int(after.height))")
            win.close()
        }

        renderMenuBarModes(to: dir.appendingPathComponent("menubar-modes.png"))
        print("UI 预览图已输出到：\(dir.path)")
        return 0
    }

    private static func renderFreeView(_ view: NSView, to url: URL) {
        let container = NSView()
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = NSRect(x: 0, y: 0, width: 348, height: 600)
        view.layoutSubtreeIfNeeded()
        let fittedHeight = max(view.fittingSize.height, view.bounds.height)
        view.frame = NSRect(x: 0, y: 0, width: 348, height: fittedHeight)
        view.layoutSubtreeIfNeeded()
        let size = NSSize(width: 348, height: fittedHeight)
        snapshot(content: view, size: size, to: url)
    }

    private static func renderView(_ view: NSView, size: NSSize, to url: URL) {
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        snapshot(content: view, size: size, to: url)
    }

    private static func snapshot(content: NSView, size: NSSize, to url: URL) {
        content.layoutSubtreeIfNeeded()
        guard let layerRep = content.bitmapImageRepForCachingDisplay(in: NSRect(origin: .zero, size: size)) else { return }
        content.cacheDisplay(in: NSRect(origin: .zero, size: size), to: layerRep)
        // 合成一层不透明浅灰底，方便查看半透明卡片底色
        let composed = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: layerRep.pixelsWide,
            pixelsHigh: layerRep.pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        composed.size = size
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: composed) {
            NSGraphicsContext.current = ctx
            NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            if let cg = layerRep.cgImage {
                ctx.cgContext.draw(cg, in: CGRect(origin: .zero, size: size))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = composed.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    private static func renderMenuBarModes(to url: URL) {
        let width = 760
        let height = 220
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1).setFill()
            NSRect(x: 0, y: 110, width: width, height: 110).fill()
            NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: width, height: 110).fill()

            let icon = MenuBarIcon.make(progress: 0.82, isWorking: true, hasRecord: true, size: 22)
            let lightFontAttrs: [NSAttributedString.Key: Any] = [.font: Fonts.mono(14, .medium), .foregroundColor: NSColor.black]
            let darkFontAttrs: [NSAttributedString.Key: Any] = [.font: Fonts.mono(14, .medium), .foregroundColor: NSColor.white]
            let labelAttrsLight: [NSAttributedString.Key: Any] = [.font: Fonts.system(12), .foregroundColor: NSColor.darkGray]
            let labelAttrsDark: [NSAttributedString.Key: Any] = [.font: Fonts.system(12), .foregroundColor: NSColor.lightGray]

            let labels = [("图标 + 时间", " 7h42m"), ("仅图标", "")]
            for (index, item) in labels.enumerated() {
                let baseX = 80 + index * 330
                draw(icon: icon, text: item.1, at: CGPoint(x: baseX, y: 140), attrs: lightFontAttrs)
                (item.0 as NSString).draw(at: NSPoint(x: baseX, y: 175), withAttributes: labelAttrsLight)
                draw(icon: icon, text: item.1, at: CGPoint(x: baseX, y: 30), attrs: darkFontAttrs, tintWhite: true)
                (item.0 as NSString).draw(at: NSPoint(x: baseX, y: 65), withAttributes: labelAttrsDark)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
    }

    private static func draw(icon: NSImage, text: String, at point: CGPoint, attrs: [NSAttributedString.Key: Any], tintWhite: Bool = false) {
        if !text.isEmpty {
            (text as NSString).draw(at: NSPoint(x: point.x + 24, y: point.y - 2), withAttributes: attrs)
        }
        let rect = NSRect(x: point.x, y: point.y - 2, width: 22, height: 22)
        if tintWhite {
            NSGraphicsContext.saveGraphicsState()
            icon.draw(in: rect)
            NSColor.white.setFill()
            rect.fill(using: .sourceAtop)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            icon.draw(in: rect)
        }
    }

    private final class PreviewActions: AppActions {
        func showAnalysis() {}
        func showSettings() {}
        func showExport() {}
        func showDayEditor(dayKey: String) {}
        func showTodayEditor() {}
    }
}

