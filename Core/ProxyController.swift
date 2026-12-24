import Foundation

final class ProxyController {
    static let mixedPort = 17890
    static let apiPort = 17891

    let defaults = UserDefaults.standard
    private let workQueue = DispatchQueue(label: "com.usageproxy.work", qos: .userInitiated)
    private let core: SingBoxCore
    private let binaryURL: URL
    private let ruleSetDir: URL
    private var apiSecret: String
    private var api: SingBoxAPI?

    private(set) var nodes: [ProxyNode] = []
    private(set) var selectedTag: String = "auto"
    private(set) var enabled = false
    private(set) var busy = false
    private(set) var statusMessage: String?
    private(set) var lastDelay: Int?
    private(set) var lastDelayNode: String?

    var onStateChange: (() -> Void)?

    init() {
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        self.binaryURL = resources.appendingPathComponent("bin/sing-box")
        self.ruleSetDir = resources.appendingPathComponent("rule-sets")
        if let saved = UserDefaults.standard.string(forKey: "apiSecret"), !saved.isEmpty {
            self.apiSecret = saved
        } else {
            let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            self.apiSecret = secret
            UserDefaults.standard.set(secret, forKey: "apiSecret")
        }
        self.core = SingBoxCore(binaryURL: binaryURL, configURL: AppPaths.configFile, logURL: AppPaths.coreLog)
        self.selectedTag = UserDefaults.standard.string(forKey: "selectedTag") ?? "auto"
        loadCachedNodes()

        core.onUnexpectedExit = { [weak self] status in
            self?.handleUnexpectedCoreExit(status: status)
        }
    }

    var selectedNodeName: String {
        if selectedTag == "auto" { return "自动选择（最快）" }
        return nodes.first(where: { $0.tag == selectedTag })?.name ?? selectedTag
    }

    private func loadCachedNodes() {
        guard let yaml = ProxySubscription.loadCachedYAML(),
              let specs = try? SubscriptionYAML.parseNodes(yaml), !specs.isEmpty else {
            nodes = []
            selectedTag = "auto"
            return
        }
        nodes = specs.map { $0.node }
        validateSelection()
    }

    private func validateSelection() {
        if selectedTag != "auto" && !nodes.contains(where: { $0.tag == selectedTag }) {
            selectedTag = "auto"
        }
    }

    // MARK: Launch

    func prepareOnLaunch() {
        let desiredEnabled = defaults.bool(forKey: "proxyEnabled")
        onStateChange?()

        workQueue.async { [weak self] in
            guard let self else { return }
            if !desiredEnabled && SystemProxy.hasSnapshot() {
                // 上次异常退出但状态是关闭：恢复系统代理快照
                SystemProxy.restore()
            }
            if self.nodes.isEmpty {
                do {
                    let yaml = try ProxySubscription.fetchAndCache()
                    let specs = try SubscriptionYAML.parseNodes(yaml)
                    let list = specs.map { $0.node }
                    DispatchQueue.main.async {
                        self.nodes = list
                        self.validateSelection()
                        self.onStateChange?()
                    }
                } catch {
                    log("initial subscription fetch failed: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        self.statusMessage = error.localizedDescription
                        self.onStateChange?()
                    }
                }
            }
        }

        if desiredEnabled {
            enable(completion: nil)
        }
    }

    // MARK: Enable / disable

    func enable(completion: ((Error?) -> Void)?) {
        guard !busy else { completion?(nil); return }
        if enabled { completion?(nil); return }
        let selected = selectedTag
        let secret = apiSecret
        busy = true
        statusMessage = nil
        lastDelay = nil
        lastDelayNode = nil
        onStateChange?()

        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let specs = try self.loadOrFetchSpecs()
                let newNodes = specs.map { $0.node }
                let sel = (selected == "auto" || newNodes.contains(where: { $0.tag == selected })) ? selected : "auto"
                try self.writeConfig(specs: specs, selectedTag: sel)
                try self.core.start()
                guard self.core.waitUntilReady(apiPort: Self.apiPort, secret: secret) else {
                    let tail = self.core.tailLog()
                    self.core.stop()
                    throw ProxyError.coreStartFailed(tail.isEmpty ? "等待 API 超时" : tail)
                }
                do {
                    try SystemProxy.enable(host: "127.0.0.1", port: Self.mixedPort)
                } catch {
                    self.core.stop()
                    throw error
                }
                let newAPI = SingBoxAPI(port: Self.apiPort, secret: secret)
                if sel != "auto" {
                    _ = newAPI.select(sel)
                }
                DispatchQueue.main.async {
                    self.api = newAPI
                    self.nodes = newNodes
                    self.selectedTag = sel
                    self.enabled = true
                    self.busy = false
                    self.statusMessage = nil
                    self.defaults.set(true, forKey: "proxyEnabled")
                    self.defaults.set(sel, forKey: "selectedTag")
                    self.onStateChange?()
                    completion?(nil)
                }
                log("proxy enabled node=\(sel) mixed=\(Self.mixedPort) api=\(Self.apiPort)")
            } catch {
                self.core.stop()
                if SystemProxy.hasSnapshot() {
                    SystemProxy.restore()
                }
                DispatchQueue.main.async {
                    self.api = nil
                    self.enabled = false
                    self.busy = false
                    self.defaults.set(false, forKey: "proxyEnabled")
                    self.statusMessage = error.localizedDescription
                    self.onStateChange?()
                    completion?(error)
                }
                log("enable failed: \(error.localizedDescription)")
            }
        }
    }

    func disable(completion: ((Error?) -> Void)?) {
        guard !busy else { completion?(nil); return }
        busy = true
        onStateChange?()
        workQueue.async { [weak self] in
            guard let self else { return }
            if SystemProxy.hasSnapshot() || self.enabled {
                SystemProxy.restore()
            }
            self.core.stop()
            DispatchQueue.main.async {
                self.api = nil
                self.enabled = false
                self.busy = false
                self.lastDelay = nil
                self.lastDelayNode = nil
                self.statusMessage = nil
                self.defaults.set(false, forKey: "proxyEnabled")
                self.onStateChange?()
                completion?(nil)
            }
            log("proxy disabled")
        }
    }

    /// 退出应用时同步关闭核心并恢复系统代理
    func shutdownSync() {
        log("shutting down proxy controller")
        if SystemProxy.hasSnapshot() || enabled {
            SystemProxy.restore()
        }
        core.stop()
        defaults.set(false, forKey: "proxyEnabled")
    }

    /// 被新实例接管时只停止核心，保留系统代理状态/快照/开启标记，由新实例继续接管
    func shutdownForTakeover() {
        log("shutting down for takeover")
        core.stop()
    }

    // MARK: Subscription / config

    private func loadOrFetchSpecs() throws -> [ProxyOutboundSpec] {
        if let yaml = ProxySubscription.loadCachedYAML(),
           let specs = try? SubscriptionYAML.parseNodes(yaml), !specs.isEmpty {
            return specs
        }
        let yaml = try ProxySubscription.fetchAndCache()
        let specs = try SubscriptionYAML.parseNodes(yaml)
        guard !specs.isEmpty else { throw ProxyError.noSupportedNodes }
        return specs
    }

    private func writeConfig(specs: [ProxyOutboundSpec], selectedTag: String) throws {
        let data = try ProxySubscription.buildConfigData(
            specs: specs, selectedTag: selectedTag, ruleSetDir: ruleSetDir,
            mixedPort: Self.mixedPort, apiPort: Self.apiPort, secret: apiSecret)
        try FileManager.default.createDirectory(at: AppPaths.appSupport, withIntermediateDirectories: true)
        try data.write(to: AppPaths.configFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: AppPaths.configFile.path)
    }

    func refreshSubscription(completion: ((Error?) -> Void)?) {
        guard !busy else { completion?(nil); return }
        busy = true
        statusMessage = nil
        onStateChange?()

        let wasEnabled = enabled
        let selected = selectedTag
        let secret = apiSecret
        let oldYAML = ProxySubscription.loadCachedYAML()

        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let yaml = try ProxySubscription.fetchAndCache()
                let specs = try SubscriptionYAML.parseNodes(yaml)
                guard !specs.isEmpty else { throw ProxyError.noSupportedNodes }
                let newNodes = specs.map { $0.node }
                let sel = (selected == "auto" || newNodes.contains(where: { $0.tag == selected })) ? selected : "auto"

                if wasEnabled {
                    self.core.stop()
                }
                try self.writeConfig(specs: specs, selectedTag: sel)

                var newAPI: SingBoxAPI?
                if wasEnabled {
                    do {
                        try self.core.start()
                        guard self.core.waitUntilReady(apiPort: Self.apiPort, secret: secret) else {
                            throw ProxyError.coreNotReady
                        }
                        let api = SingBoxAPI(port: Self.apiPort, secret: secret)
                        if sel != "auto" { _ = api.select(sel) }
                        newAPI = api
                    } catch {
                        // 回滚旧配置
                        if let oldYAML = oldYAML,
                           let oldSpecs = try? SubscriptionYAML.parseNodes(oldYAML) {
                            let previousTag = self.nodes.contains(where: { $0.tag == sel }) ? sel : "auto"
                            if (try? self.writeConfig(specs: oldSpecs, selectedTag: previousTag)) != nil {
                                try? self.core.start()
                                if self.core.waitUntilReady(apiPort: Self.apiPort, secret: secret) {
                                    newAPI = SingBoxAPI(port: Self.apiPort, secret: secret)
                                    throw ProxyError.coreStartFailed("新配置启动失败，已回滚旧配置")
                                }
                            }
                        }
                        self.core.stop()
                        throw error
                    }
                }

                DispatchQueue.main.async {
                    self.nodes = newNodes
                    self.selectedTag = sel
                    self.defaults.set(sel, forKey: "selectedTag")
                    self.api = newAPI ?? self.api
                    self.busy = false
                    self.statusMessage = nil
                    self.lastDelay = nil
                    self.lastDelayNode = nil
                    if !wasEnabled {
                        self.defaults.set(false, forKey: "proxyEnabled")
                    }
                    self.onStateChange?()
                    completion?(nil)
                }
                log("subscription refreshed nodes=\(newNodes.count)")
            } catch {
                if wasEnabled && !self.core.isRunning {
                    self.core.stop()
                    if SystemProxy.hasSnapshot() { SystemProxy.restore() }
                    DispatchQueue.main.async {
                        self.api = nil
                        self.enabled = false
                        self.busy = false
                        self.defaults.set(false, forKey: "proxyEnabled")
                        self.statusMessage = error.localizedDescription
                        self.onStateChange?()
                        completion?(error)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.busy = false
                        self.statusMessage = error.localizedDescription
                        self.onStateChange?()
                        completion?(error)
                    }
                }
                log("refresh subscription failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Node switching / latency

    func selectNode(_ tag: String, completion: ((Error?) -> Void)?) {
        guard !busy else { completion?(nil); return }
        guard tag == "auto" || nodes.contains(where: { $0.tag == tag }) else {
            completion?(ProxyError.apiFailed("未知节点"))
            return
        }
        if !enabled {
            selectedTag = tag
            defaults.set(tag, forKey: "selectedTag")
            lastDelay = nil
            lastDelayNode = nil
            onStateChange?()
            completion?(nil)
            return
        }
        guard let api = api else {
            completion?(ProxyError.apiFailed("核心未运行"))
            return
        }
        busy = true
        statusMessage = nil
        onStateChange?()
        workQueue.async { [weak self] in
            let ok = api.select(tag)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if ok {
                    self.selectedTag = tag
                    self.defaults.set(tag, forKey: "selectedTag")
                    self.lastDelay = nil
                    self.lastDelayNode = nil
                    self.statusMessage = nil
                    self.onStateChange?()
                    completion?(nil)
                    log("selected node=\(tag)")
                } else {
                    self.statusMessage = ProxyError.apiFailed("切换节点失败").localizedDescription
                    self.onStateChange?()
                    completion?(ProxyError.apiFailed("切换节点失败"))
                }
            }
        }
    }

    func testLatency(completion: ((Int?) -> Void)?) {
        guard !busy else { completion?(nil); return }
        guard enabled, let api = api else { completion?(nil); return }
        let selected = selectedTag
        busy = true
        statusMessage = nil
        onStateChange?()

        workQueue.async { [weak self] in
            guard let self else { return }
            var target = selected
            if target == "auto" {
                target = api.now(of: "auto") ?? api.now(of: "proxy") ?? "auto"
            }
            var delay = api.delay(tag: target)
            if delay == nil, selected == "auto" {
                delay = api.delay(tag: "auto")
            }
            DispatchQueue.main.async {
                self.busy = false
                if let delay = delay {
                    self.lastDelay = delay
                    self.lastDelayNode = self.selectedNodeName
                } else {
                    self.statusMessage = "测速失败"
                }
                self.onStateChange?()
                completion?(delay)
            }
        }
    }

    // MARK: Unexpected core exit

    private func handleUnexpectedCoreExit(status: Int32) {
        guard enabled, !busy else { return }
        log("core exited unexpectedly status=\(status), restarting")
        busy = true
        statusMessage = "核心意外退出，正在重启…"
        onStateChange?()
        let selected = selectedTag
        let secret = apiSecret
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.core.start()
                guard self.core.waitUntilReady(apiPort: Self.apiPort, secret: secret) else {
                    throw ProxyError.coreNotReady
                }
                let newAPI = SingBoxAPI(port: Self.apiPort, secret: secret)
                if selected != "auto" { _ = newAPI.select(selected) }
                DispatchQueue.main.async {
                    self.api = newAPI
                    self.busy = false
                    self.statusMessage = nil
                    self.onStateChange?()
                }
            } catch {
                self.core.stop()
                if SystemProxy.hasSnapshot() { SystemProxy.restore() }
                DispatchQueue.main.async {
                    self.api = nil
                    self.enabled = false
                    self.busy = false
                    self.defaults.set(false, forKey: "proxyEnabled")
                    self.statusMessage = "核心重启失败：\(error.localizedDescription)"
                    self.onStateChange?()
                }
            }
        }
    }
}
