import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var controller: ProxyController!
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private let launchAgentLabel = "com.usageproxy.app"
    private var launchAgentURL: URL { AppPaths.launchAgent }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controller = ProxyController()
        controller.onStateChange = { [weak self] in
            self?.refreshStatusItem()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        self.menu = menu
        statusItem.menu = menu
        refreshStatusItem()
        populateMenu(menu)
        controller.prepareOnLaunch()

        log("app launched bundle=\(Bundle.main.bundleIdentifier ?? "?")")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "takeoverPending") {
            controller?.shutdownForTakeover()
            defaults.set(false, forKey: "takeoverPending")
            defaults.synchronize()
        } else {
            controller?.shutdownSync()
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // shutdownSync 已在 applicationShouldTerminate 中调用
    }

    // MARK: Status item & menu

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let symbol = controller.enabled ? "network" : "network.slash"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "UsageProxy") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = controller.enabled ? "P" : "p"
        }
        button.toolTip = controller.busy
            ? "UsageProxy：处理中…"
            : "UsageProxy：\(controller.enabled ? "已开启（\(controller.selectedNodeName)）" : "已关闭")"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusTitle: String
        if controller.busy {
            statusTitle = "处理中…"
        } else {
            statusTitle = controller.enabled ? "已开启" : "已关闭"
        }
        menu.addItem(disabledItem("代理：\(statusTitle)"))
        if controller.enabled || !controller.nodes.isEmpty {
            menu.addItem(disabledItem("节点：\(controller.selectedNodeName)"))
        }
        if let msg = controller.statusMessage, !msg.isEmpty {
            let short = msg.count > 60 ? String(msg.prefix(60)) + "…" : msg
            menu.addItem(disabledItem("提示：\(short)"))
        }
        menu.addItem(.separator())

        let toggleTitle: String
        if controller.busy {
            toggleTitle = "处理中…"
        } else {
            toggleTitle = controller.enabled ? "关闭系统代理" : "开启系统代理"
        }
        let toggle = NSMenuItem(title: toggleTitle, action: #selector(toggleProxy), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !controller.busy
        menu.addItem(toggle)

        // 节点子菜单
        let nodeParent = NSMenuItem(title: "选择节点", action: nil, keyEquivalent: "")
        let nodeMenu = NSMenu()
        nodeMenu.autoenablesItems = false

        let autoItem = NSMenuItem(title: "自动选择（最快）", action: #selector(selectNode(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.representedObject = "auto"
        autoItem.state = controller.selectedTag == "auto" ? .on : .off
        autoItem.isEnabled = !controller.busy
        nodeMenu.addItem(autoItem)

        if !controller.nodes.isEmpty {
            nodeMenu.addItem(.separator())
            for node in controller.nodes {
                let item = NSMenuItem(title: node.name, action: #selector(selectNode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = node.tag
                item.state = controller.selectedTag == node.tag ? .on : .off
                item.isEnabled = !controller.busy
                nodeMenu.addItem(item)
            }
        } else {
            nodeMenu.addItem(disabledItem("尚未加载订阅，请先更新订阅"))
        }
        nodeParent.submenu = nodeMenu
        menu.addItem(nodeParent)

        let latencyTitle: String
        if controller.busy {
            latencyTitle = "测速中…"
        } else if let delay = controller.lastDelay {
            latencyTitle = "当前节点延迟：\(delay) ms"
        } else {
            latencyTitle = "测试当前节点延迟"
        }
        let latency = NSMenuItem(title: latencyTitle, action: #selector(testLatency), keyEquivalent: "")
        latency.target = self
        latency.isEnabled = controller.enabled && !controller.busy
        menu.addItem(latency)

        let settings = NSMenuItem(title: "订阅设置…", action: #selector(showSubscriptionSettings), keyEquivalent: "")
        settings.target = self
        settings.isEnabled = !controller.busy
        menu.addItem(settings)

        let refresh = NSMenuItem(title: "更新订阅", action: #selector(refreshSubscription), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !controller.busy
        menu.addItem(refresh)

        menu.addItem(.separator())

        let autostart = NSMenuItem(title: "开机启动", action: #selector(toggleAutostart), keyEquivalent: "")
        autostart.target = self
        autostart.state = FileManager.default.fileExists(atPath: launchAgentURL.path) ? .on : .off
        menu.addItem(autostart)

        let openLog = NSMenuItem(title: "打开日志", action: #selector(openLog), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 UsageProxy", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: Actions

    @objc private func toggleProxy() {
        if controller.enabled {
            controller.disable(completion: nil)
        } else {
            controller.enable(completion: nil)
        }
    }

    @objc private func selectNode(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String else { return }
        controller.selectNode(tag, completion: nil)
    }

    @objc private func testLatency() {
        controller.testLatency { [weak self] _ in
            guard let self else { return }
            // NSMenu 选择菜单项后必然关闭；测速完成后自动重新弹出菜单显示结果
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.statusItem.button?.performClick(nil)
            }
        }
    }

    @objc private func refreshSubscription() {
        if !ProxySubscription.hasOwnConfig() {
            showSubscriptionSettings()
            return
        }
        controller.refreshSubscription(completion: nil)
    }

    @objc private func showSubscriptionSettings() {
        let current = ProxySubscription.currentSubscriptionURLString() ?? ""
        let alert = NSAlert()
        alert.messageText = "UsageProxy 订阅设置"
        alert.informativeText = "粘贴 Clash 格式订阅链接（需包含 format=clash）。配置保存在 UsageProxy 自己的 ~/.config/usage-proxy/config.json。"
        alert.alertStyle = .informational

        let width: CGFloat = 440
        let acc = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 112))
        let statusText: String
        if current.isEmpty {
            statusText = controller.nodes.isEmpty
                ? "当前状态：未配置订阅链接"
                : "当前状态：未配置订阅链接（当前显示的是缓存节点，请粘贴并保存新的订阅链接）"
        } else {
            statusText = "当前状态：已配置（可在下方查看或修改）"
        }
        let statusLabel = NSTextField(labelWithString: statusText)
        statusLabel.frame = NSRect(x: 0, y: 92, width: width, height: 18)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 11)
        acc.addSubview(statusLabel)

        let label = NSTextField(labelWithString: "订阅链接")
        label.frame = NSRect(x: 0, y: 68, width: width, height: 18)
        acc.addSubview(label)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 62))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 62))
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = current
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        scroll.documentView = textView
        acc.addSubview(scroll)
        alert.accessoryView = acc

        alert.addButton(withTitle: "保存并更新")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            _ = try ProxySubscription.saveSubscriptionURL(textView.string)
            log("subscription url updated")
            controller.refreshSubscription { error in
                guard let error = error else { return }
                DispatchQueue.main.async {
                    let warn = NSAlert()
                    warn.messageText = "已保存订阅地址，但更新失败"
                    warn.informativeText = error.localizedDescription
                    warn.runModal()
                }
            }
        } catch {
            let warn = NSAlert()
            warn.messageText = "订阅地址无效"
            warn.informativeText = error.localizedDescription
            warn.runModal()
        }
    }

    @objc private func openLog() {
        let url = FileManager.default.fileExists(atPath: AppPaths.appLog.path) ? AppPaths.appLog : AppPaths.appSupport
        NSWorkspace.shared.open(url)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: Autostart

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func runLaunchctl(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    @objc private func toggleAutostart() {
        let fm = FileManager.default
        let uid = getuid()
        if fm.fileExists(atPath: launchAgentURL.path) {
            try? fm.removeItem(at: launchAgentURL)
            // 不要 bootout 正在运行的当前实例；disable 阻止 launchd 再拉起，当前会话继续运行
            runLaunchctl(["disable", "gui/\(uid)/\(launchAgentLabel)"])
            log("autostart disabled")
        } else {
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(launchAgentLabel)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>\(xmlEscape(exe))</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <dict>
                    <key>SuccessfulExit</key>
                    <false/>
                </dict>
                <key>ProcessType</key>
                <string>Interactive</string>
                <key>LimitLoadToSessionType</key>
                <string>Aqua</string>
            </dict>
            </plist>
            """
            do {
                try fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try plist.write(to: launchAgentURL, atomically: true, encoding: .utf8)
                runLaunchctl(["enable", "gui/\(uid)/\(launchAgentLabel)"])
                runLaunchctl(["bootstrap", "gui/\(uid)", launchAgentURL.path])
                log("autostart enabled exe=\(exe)")
            } catch {
                log("autostart write failed: \(error.localizedDescription)")
            }
        }
        refreshStatusItem()
    }
}
