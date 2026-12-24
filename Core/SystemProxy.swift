import Foundation

struct ProxySetting: Codable {
    var enabled: Bool
    var server: String
    var port: Int
}

struct ServiceProxySnapshot: Codable {
    let service: String
    let web: ProxySetting
    let secureWeb: ProxySetting
    let socks: ProxySetting
}

enum SystemProxy {
    private static let snapshotKey = "systemProxySnapshot"
    private static let tool = "/usr/sbin/networksetup"

    @discardableResult
    private static func run(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func listServices() -> [String] {
        let (_, out) = run(["-listallnetworkservices"])
        let lines = out.components(separatedBy: "\n")
        guard !lines.isEmpty else { return [] }
        var services: [String] = []
        for (i, raw) in lines.enumerated() {
            if i == 0 { continue } // header
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name.hasPrefix("*") { continue }
            services.append(name)
        }
        return services
    }

    private static func parseSetting(_ output: String) -> ProxySetting {
        var enabled = false
        var server = ""
        var port = 0
        for line in output.components(separatedBy: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "Enabled": enabled = parts[1].lowercased() == "yes"
            case "Server": server = parts[1]
            case "Port": port = Int(parts[1]) ?? 0
            default: break
            }
        }
        return ProxySetting(enabled: enabled, server: server, port: port)
    }

    private static func getSetting(_ command: String, service: String) -> ProxySetting {
        let (_, out) = run([command, service])
        return parseSetting(out)
    }

    private static func loadSnapshot() -> [ServiceProxySnapshot]? {
        guard let data = UserDefaults.standard.data(forKey: snapshotKey),
              let snap = try? JSONDecoder().decode([ServiceProxySnapshot].self, from: data) else { return nil }
        return snap
    }

    private static func saveSnapshot(_ snap: [ServiceProxySnapshot]) {
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: snapshotKey)
        }
    }

    private static func clearSnapshot() {
        UserDefaults.standard.removeObject(forKey: snapshotKey)
    }

    static func hasSnapshot() -> Bool {
        loadSnapshot() != nil
    }

    private static func setProxy(kind: ProxyKind, service: String, host: String, port: Int) -> Bool {
        let setResult = run([kind.setCommand, service, host, String(port)])
        let onResult = run([kind.stateCommand, service, "on"])
        let ok = setResult.status == 0 && onResult.status == 0
        if !ok {
            log("networksetup \(kind.setCommand) failed service=\(service) status=\(setResult.status)/\(onResult.status) out=\(setResult.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return ok
    }

    private static func setProxyState(kind: ProxyKind, service: String, enabled: Bool) -> Bool {
        let res = run([kind.stateCommand, service, enabled ? "on" : "off"])
        if res.status != 0 {
            log("networksetup \(kind.stateCommand) failed service=\(service) status=\(res.status)")
        }
        return res.status == 0
    }

    private static func applySnapshot(_ snap: [ServiceProxySnapshot]) -> Bool {
        var allOK = true
        for state in snap {
            let pairs: [(ProxyKind, ProxySetting)] = [
                (.web, state.web),
                (.secure, state.secureWeb),
                (.socks, state.socks),
            ]
            for (kind, setting) in pairs {
                if setting.enabled {
                    if !setProxy(kind: kind, service: state.service, host: setting.server, port: setting.port) {
                        allOK = false
                    }
                } else {
                    if !setProxyState(kind: kind, service: state.service, enabled: false) {
                        allOK = false
                    }
                }
            }
        }
        return allOK
    }

    /// 记录当前系统代理状态（如果尚未记录），然后把所有启用网络服务的 HTTP/HTTPS/SOCKS 代理指向 127.0.0.1:port。
    static func enable(host: String, port: Int) throws {
        let services = listServices()
        guard !services.isEmpty else { throw ProxyError.systemProxyFailed("未找到网络服务") }

        if var snap = loadSnapshot() {
            let existing = Set(snap.map { $0.service })
            let missing = services.filter { !existing.contains($0) }
            if !missing.isEmpty {
                for service in missing {
                    snap.append(ServiceProxySnapshot(
                        service: service,
                        web: getSetting("getwebproxy", service: service),
                        secureWeb: getSetting("getsecurewebproxy", service: service),
                        socks: getSetting("getsocksfirewallproxy", service: service)))
                }
                saveSnapshot(snap)
                log("system proxy snapshot extended services=\(missing.joined(separator: ","))")
            }
        } else {
            let snap = services.map { service in
                ServiceProxySnapshot(
                    service: service,
                    web: getSetting("getwebproxy", service: service),
                    secureWeb: getSetting("getsecurewebproxy", service: service),
                    socks: getSetting("getsocksfirewallproxy", service: service))
            }
            saveSnapshot(snap)
            log("system proxy snapshot saved services=\(services.count)")
        }

        var failed = false
        for service in services {
            for kind in ProxyKind.allCases {
                if !setProxy(kind: kind, service: service, host: host, port: port) {
                    failed = true
                }
            }
        }
        if failed {
            throw ProxyError.systemProxyFailed("部分网络服务设置代理失败")
        }
        log("system proxy enabled 127.0.0.1:\(port) services=\(services.joined(separator: ","))")
    }

    /// 恢复到开启代理前的系统代理状态；没有快照时关闭所有代理。
    static func restore() {
        if let snap = loadSnapshot() {
            _ = applySnapshot(snap)
            clearSnapshot()
            log("system proxy restored to previous state")
        } else {
            disableAll()
        }
    }

    static func disableAll() {
        for service in listServices() {
            for kind in ProxyKind.allCases {
                _ = setProxyState(kind: kind, service: service, enabled: false)
            }
        }
        log("system proxy disabled on all services")
    }

    private enum ProxyKind: CaseIterable {
        case web, secure, socks

        var setCommand: String {
            switch self {
            case .web: return "-setwebproxy"
            case .secure: return "-setsecurewebproxy"
            case .socks: return "-setsocksfirewallproxy"
            }
        }

        var stateCommand: String {
            switch self {
            case .web: return "-setwebproxystate"
            case .secure: return "-setsecurewebproxystate"
            case .socks: return "-setsocksfirewallproxystate"
            }
        }
    }
}
