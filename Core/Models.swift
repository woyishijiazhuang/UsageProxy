import Foundation

struct ProxyNode: Codable, Equatable {
    let tag: String
    let name: String
    let type: String
}

struct ProxyOutboundSpec {
    let tag: String
    let name: String
    let type: String
    let server: String
    let port: Int
    let cipher: String?
    let password: String?
    let uuid: String?
    let flow: String?
    let servername: String?
    let fingerprint: String?
    let realityPublicKey: String?
    let realityShortID: String?

    var node: ProxyNode { ProxyNode(tag: tag, name: name, type: type) }

    func outboundDictionary() -> [String: Any]? {
        if type == "ss" {
            guard let cipher = cipher, let password = password else { return nil }
            return [
                "type": "shadowsocks",
                "tag": tag,
                "server": server,
                "server_port": port,
                "method": cipher,
                "password": password,
            ]
        }
        if type == "vless" {
            guard let uuid = uuid else { return nil }
            var tls: [String: Any] = [
                "enabled": true,
                "server_name": servername ?? server,
                "utls": [
                    "enabled": true,
                    "fingerprint": fingerprint ?? "chrome",
                ],
            ]
            if let pub = realityPublicKey, !pub.isEmpty {
                tls["reality"] = [
                    "enabled": true,
                    "public_key": pub,
                    "short_id": realityShortID ?? "",
                ]
            }
            var out: [String: Any] = [
                "type": "vless",
                "tag": tag,
                "server": server,
                "server_port": port,
                "uuid": uuid,
                "tls": tls,
                "packet_encoding": "xudp",
            ]
            if let flow = flow, !flow.isEmpty { out["flow"] = flow }
            return out
        }
        return nil
    }
}

enum ProxyError: LocalizedError {
    case missingSubscriptionConfig
    case invalidSubscriptionURL
    case subscriptionHTTP(Int)
    case subscriptionEmpty
    case subscriptionParse(String)
    case noSupportedNodes
    case missingResource(String)
    case coreStartFailed(String)
    case coreNotReady
    case apiFailed(String)
    case systemProxyFailed(String)
    case operationInProgress

    var errorDescription: String? {
        switch self {
        case .missingSubscriptionConfig:
            return "尚未配置订阅地址，请在菜单「订阅设置…」中填写"
        case .invalidSubscriptionURL:
            return "订阅地址无效，请填写 http(s) 订阅链接"
        case .subscriptionHTTP(let code):
            return "订阅请求失败（HTTP \(code)）"
        case .subscriptionEmpty:
            return "订阅内容为空"
        case .subscriptionParse(let detail):
            return "订阅解析失败：\(detail)"
        case .noSupportedNodes:
            return "订阅里没有可用的 Shadowsocks / VLESS 节点"
        case .missingResource(let name):
            return "缺少资源文件：\(name)"
        case .coreStartFailed(let detail):
            return "sing-box 启动失败：\(detail)"
        case .coreNotReady:
            return "sing-box 启动超时，请查看日志"
        case .apiFailed(let detail):
            return "核心 API 调用失败：\(detail)"
        case .systemProxyFailed(let detail):
            return "系统代理设置失败：\(detail)"
        case .operationInProgress:
            return "正在处理其他操作，请稍后重试"
        }
    }
}

struct AppPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static let appSupport: URL = {
        let url = home.appendingPathComponent("Library/Application Support/UsageProxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }()

    static let configFile = appSupport.appendingPathComponent("singbox.json")
    static let subscriptionCache = appSupport.appendingPathComponent("subscription.yaml")
    static let coreLog = appSupport.appendingPathComponent("singbox.log")
    static let appLog = home.appendingPathComponent("Library/Logs/UsageProxy.log")
    static let subscriptionConfig = home.appendingPathComponent(".config/usage-proxy/config.json")
    static let launchAgent = home.appendingPathComponent("Library/LaunchAgents/com.usageproxy.app.plist")
}
