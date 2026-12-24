import AppKit

let myPID = ProcessInfo.processInfo.processIdentifier
let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.usageproxy.app")
    .filter { $0.processIdentifier != myPID }

if !others.isEmpty {
    if getppid() == 1 {
        // 由 launchd 拉起时接管旧实例，保证后续能由 launchd 管理
        for app in others { app.terminate() }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            usleep(50_000)
        }
        for app in others where !app.isTerminated {
            kill(app.processIdentifier, SIGTERM)
        }
        usleep(200_000)
    } else {
        exit(0)
    }
}

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.run()
