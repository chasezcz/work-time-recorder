import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// 打包脚本用：生成应用图标与状态栏图标预览后直接退出。
if let index = CommandLine.arguments.firstIndex(of: "--render-icons"),
   index + 1 < CommandLine.arguments.count {
    exit(IconExport.run(directory: CommandLine.arguments[index + 1]))
}

if let index = CommandLine.arguments.firstIndex(of: "--render-ui-previews"),
   index + 1 < CommandLine.arguments.count {
    exit(MainActor.assumeIsolated {
        UIPreviewRenderer.run(directory: CommandLine.arguments[index + 1])
    })
}

if CommandLine.arguments.contains("--stress-check") {
    exit(MainActor.assumeIsolated { StressCheck.run() })
}

let appDelegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = appDelegate
app.run()
