import AppKit

let myPID = ProcessInfo.processInfo.processIdentifier
let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.usageproxy.app")
    .filter { $0.processIdentifier != myPID }

if !others.isEmpty {
    if getppid() == 1 {
        // 由 launchd 拉起时接管旧实例，保证后续能由 launchd 管理。
        // 先写 takeover 标记，让旧实例只停核心、不要恢复系统代理/清除开启状态。
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "takeoverPending")
        defaults.synchronize()
        for app in others { app.terminate() }
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            usleep(50_000)
        }
        for app in others where !app.isTerminated {
            kill(app.processIdentifier, SIGTERM)
        }
        usleep(300_000)
        defaults.set(false, forKey: "takeoverPending")
        defaults.synchronize()
    } else {
        exit(0)
    }
} else {
    // 清理上次异常退出可能残留的 takeover 标记
    let defaults = UserDefaults.standard
    if defaults.bool(forKey: "takeoverPending") {
        defaults.set(false, forKey: "takeoverPending")
        defaults.synchronize()
    }
}

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.run()
