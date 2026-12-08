import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - 主入口
// ============================================================================

setbuf(stdout, nil)
setbuf(stderr, nil)
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.8)

let initialConfig = loadMergedConfig()

if initialConfig.listAppsMode {
    runListApps()
    exit(0)
}

if initialConfig.inspectMode {
    runInspectCLI(config: initialConfig)
    exit(0)
}

if initialConfig.cliMode {
    let nsApp = NSApplication.shared
    nsApp.setActivationPolicy(.prohibited)

    guard AXHelper.checkAccessibilityPermission(prompt: true) else {
        Logger.log("ERROR", "尚未获得 macOS「辅助功能」权限！请授权后重新运行。")
        exit(1)
    }

    let monitor = ProcessMonitor(config: initialConfig)
    monitor.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigIntSource.setEventHandler {
        Logger.log("EXIT", "收到 SIGINT，正在安全释放 AXObserver 并退出...")
        monitor.stopAll()
        exit(0)
    }
    sigIntSource.resume()

    let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigTermSource.setEventHandler {
        Logger.log("EXIT", "收到 SIGTERM，正在安全释放 AXObserver 并退出...")
        monitor.stopAll()
        exit(0)
    }
    sigTermSource.resume()

    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = MenuBarController(config: initialConfig)
    app.delegate = controller
    app.run()
}
