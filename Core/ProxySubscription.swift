import Foundation
import CFNetwork

// MARK: - Minimal YAML parser for Clash subscription proxies section

enum SubscriptionYAML {
    private struct Line {
        let indent: Int
        let text: String
    }

    static func parseProxies(_ yaml: String) -> [[String: Any]] {
        let rawLines = yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var lines: [Line] = []
        for raw in rawLines {
            let expanded = raw.replacingOccurrences(of: "\t", with: "  ")
            let trimmed = expanded.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = expanded.prefix { $0 == " " }.count
            lines.append(Line(indent: indent, text: trimmed))
        }

        var items: [[String: Any]] = []
        var inProxies = false
        var current: [String: Any]?
        var itemKeyIndent = 0
        var nestedKey: String?

        func flush() {
            if let cur = current { items.append(cur) }
            current = nil
            nestedKey = nil
        }

        for line in lines {
            if !inProxies {
                if line.indent == 0 && line.text.hasPrefix("proxies:") {
                    inProxies = true
                }
                continue
            }
            if line.indent == 0 {
                flush()
                break
            }
            if line.text.hasPrefix("- ") || line.text == "-" {
                flush()
                current = [:]
                itemKeyIndent = line.indent + 2
                let rest = String(line.text.dropFirst(line.text == "-" ? 1 : 2))
                    .trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    parsePair(rest, into: &current!, nestedKey: &nestedKey)
                }
                continue
            }
            guard current != nil else { continue }
            if line.indent == itemKeyIndent {
                parsePair(line.text, into: &current!, nestedKey: &nestedKey)
            } else if line.indent > itemKeyIndent, let key = nestedKey {
                var nested = (current?[key] as? [String: Any]) ?? [:]
                var ignored: String?
                parsePair(line.text, into: &nested, nestedKey: &ignored)
                current?[key] = nested
            }
        }
        flush()
        return items
    }

    private static func parsePair(_ text: String, into dict: inout [String: Any], nestedKey: inout String?) {
        guard let colon = text.firstIndex(of: ":") else { return }
        let key = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
        let value = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        if key.isEmpty { return }
        if value.isEmpty {
            dict[key] = [String: Any]()
            nestedKey = key
        } else {
            dict[key] = parseScalar(value)
            nestedKey = nil
        }
    }

    private static func parseScalar(_ raw: String) -> Any {
        if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
            let inner = String(raw.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.count >= 2, raw.hasPrefix("'"), raw.hasSuffix("'") {
            let inner = String(raw.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        if raw == "true" || raw == "True" { return true }
        if raw == "false" || raw == "False" { return false }
        if raw == "null" || raw == "~" { return NSNull() }
        if let int = Int(raw) { return int }
        return raw
    }

    static func parseNodes(_ yaml: String) throws -> [ProxyOutboundSpec] {
        let items = parseProxies(yaml)
        var result: [ProxyOutboundSpec] = []

        for (index, item) in items.enumerated() {
            let name = string(item["name"]) ?? "节点 \(index + 1)"
            let type = (string(item["type"]) ?? "").lowercased()
            guard let server = string(item["server"]), let port = integer(item["port"]) else { continue }
            let tag = "node\(result.count + 1)"

            switch type {
            case "ss":
                guard let cipher = string(item["cipher"]), let password = string(item["password"]) else {
                    log("skip ss node without cipher/password")
                    continue
                }
                result.append(ProxyOutboundSpec(
                    tag: tag, name: name, type: "ss", server: server, port: port,
                    cipher: cipher, password: password, uuid: nil, flow: nil,
                    servername: nil, fingerprint: nil,
                    realityPublicKey: nil, realityShortID: nil))

            case "vless":
                let network = (string(item["network"]) ?? "tcp").lowercased()
                if network != "tcp" || item["ws-opts"] != nil || item["grpc-opts"] != nil {
                    log("skip unsupported vless transport network=\(network)")
                    continue
                }
                guard let uuid = string(item["uuid"]), let tls = item["tls"] as? Bool, tls else {
                    log("skip vless node without TLS/uuid")
                    continue
                }
                let reality = item["reality-opts"] as? [String: Any]
                result.append(ProxyOutboundSpec(
                    tag: tag, name: name, type: "vless", server: server, port: port,
                    cipher: nil, password: nil, uuid: uuid,
                    flow: string(item["flow"]),
                    servername: string(item["servername"]),
                    fingerprint: string(item["client-fingerprint"]),
                    realityPublicKey: reality.flatMap { string($0["public-key"]) },
                    realityShortID: reality.flatMap { string($0["short-id"]) }))

            default:
                log("skip unsupported proxy type=\(type)")
            }
        }
        return result
    }

    private static func string(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let i = value as? Int { return String(i) }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let s = value as? String { return Int(s) }
        return nil
    }
}

// MARK: - Subscription fetch, cache and sing-box config generation

enum ProxySubscription {
    struct SystemProxyInfo {
        let host: String
        let port: Int
    }

    static func hasOwnConfig() -> Bool {
        FileManager.default.fileExists(atPath: AppPaths.subscriptionConfig.path)
    }

    static func currentSubscriptionURLString() -> String? {
        guard let data = try? Data(contentsOf: AppPaths.subscriptionConfig),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = obj["url"] as? String,
              !urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func saveSubscriptionURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw ProxyError.invalidSubscriptionURL
        }
        let fm = FileManager.default
        let dir = AppPaths.subscriptionConfig.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let data = try JSONSerialization.data(withJSONObject: ["url": trimmed],
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: AppPaths.subscriptionConfig, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: AppPaths.subscriptionConfig.path)
        return url
    }

    static func subscriptionURL() throws -> URL {
        guard let urlString = currentSubscriptionURLString() else {
            throw ProxyError.missingSubscriptionConfig
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw ProxyError.invalidSubscriptionURL
        }
        return url
    }

    static func loadCachedYAML() -> String? {
        guard let data = try? Data(contentsOf: AppPaths.subscriptionCache),
              let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func saveCachedYAML(_ data: Data) throws {
        try data.write(to: AppPaths.subscriptionCache, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: AppPaths.subscriptionCache.path)
    }

    static func fetchAndCache() throws -> String {
        let url = try subscriptionURL()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        if let sys = systemHTTPProxy() {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: sys.host,
                kCFNetworkProxiesHTTPPort as String: sys.port,
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: sys.host,
                kCFNetworkProxiesHTTPSPort as String: sys.port,
            ]
        }
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let sem = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultCode: Int?
        var resultError: Error?
        session.dataTask(with: req) { data, response, error in
            if let error = error { resultError = error }
            let http = response as? HTTPURLResponse
            resultCode = http?.statusCode
            if let data = data, http?.statusCode == 200 { resultData = data }
            sem.signal()
        }.resume()
        let waited = sem.wait(timeout: .now() + 35)
        session.finishTasksAndInvalidate()
        if waited == .timedOut {
            throw ProxyError.subscriptionHTTP(-1)
        }
        if let error = resultError {
            throw ProxyError.subscriptionParse(error.localizedDescription)
        }
        if let code = resultCode, code != 200 {
            throw ProxyError.subscriptionHTTP(code)
        }
        guard let data = resultData, !data.isEmpty else {
            throw ProxyError.subscriptionEmpty
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ProxyError.subscriptionEmpty
        }
        try saveCachedYAML(data)
        return text
    }

    private static func systemHTTPProxy() -> SystemProxyInfo? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        p.arguments = ["--proxy"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard let data = pipe.fileHandleForReading.readDataToEndOfFile() as Data?,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        guard values["HTTPEnable"] == "1",
              let host = values["HTTPProxy"], !host.isEmpty,
              let portString = values["HTTPPort"], let port = Int(portString), port > 0 else { return nil }
        return SystemProxyInfo(host: host, port: port)
    }

    // MARK: Config generation

    static func buildConfigData(specs: [ProxyOutboundSpec], selectedTag: String,
                                ruleSetDir: URL, mixedPort: Int, apiPort: Int,
                                secret: String) throws -> Data {
        let geositePath = ruleSetDir.appendingPathComponent("geosite-cn.srs").path
        let geoipPath = ruleSetDir.appendingPathComponent("geoip-cn.srs").path
        guard FileManager.default.fileExists(atPath: geositePath) else {
            throw ProxyError.missingResource("rule-sets/geosite-cn.srs")
        }
        guard FileManager.default.fileExists(atPath: geoipPath) else {
            throw ProxyError.missingResource("rule-sets/geoip-cn.srs")
        }

        var outbounds: [[String: Any]] = []
        var nodeOutbounds: [[String: Any]] = []
        var tags: [String] = []
        for spec in specs {
            guard let out = spec.outboundDictionary() else { continue }
            nodeOutbounds.append(out)
            tags.append(spec.tag)
        }
        guard !nodeOutbounds.isEmpty else { throw ProxyError.noSupportedNodes }

        let defaultTag = (selectedTag == "auto" || tags.contains(selectedTag)) ? selectedTag : "auto"
        outbounds.append([
            "type": "selector",
            "tag": "proxy",
            "outbounds": ["auto"] + tags,
            "default": defaultTag,
        ])
        outbounds.append([
            "type": "urltest",
            "tag": "auto",
            "outbounds": tags,
            "url": "https://www.gstatic.com/generate_204",
            "interval": "3m",
            "tolerance": 50,
        ])
        outbounds.append(contentsOf: nodeOutbounds)
        outbounds.append(["type": "direct", "tag": "direct"])

        let config: [String: Any] = [
            "log": [
                "level": "warn",
                "timestamp": true,
            ],
            "dns": [
                "servers": [
                    [
                        "type": "https",
                        "tag": "dns_proxy",
                        "server": "1.1.1.1",
                        "detour": "proxy",
                    ],
                    [
                        "type": "https",
                        "tag": "dns_direct",
                        "server": "223.5.5.5",
                    ],
                ],
                "rules": [
                    ["rule_set": ["geosite-cn"], "server": "dns_direct"],
                    ["domain_suffix": [".local", "localhost"], "server": "dns_direct"],
                ],
                "final": "dns_proxy",
                "strategy": "prefer_ipv4",
            ],
            "inbounds": [
                [
                    "type": "mixed",
                    "tag": "mixed-in",
                    "listen": "127.0.0.1",
                    "listen_port": mixedPort,
                ],
            ],
            "outbounds": outbounds,
            "route": [
                "auto_detect_interface": true,
                "default_domain_resolver": "dns_direct",
                "rules": [
                    ["action": "sniff"],
                    ["ip_is_private": true, "outbound": "direct"],
                    ["rule_set": ["geosite-cn"], "outbound": "direct"],
                    ["action": "resolve"],
                    ["rule_set": ["geoip-cn"], "outbound": "direct"],
                ],
                "final": "proxy",
                "rule_set": [
                    [
                        "type": "local",
                        "tag": "geosite-cn",
                        "format": "binary",
                        "path": geositePath,
                    ],
                    [
                        "type": "local",
                        "tag": "geoip-cn",
                        "format": "binary",
                        "path": geoipPath,
                    ],
                ],
            ],
            "experimental": [
                "clash_api": [
                    "external_controller": "127.0.0.1:\(apiPort)",
                    "secret": secret,
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
    }
}
