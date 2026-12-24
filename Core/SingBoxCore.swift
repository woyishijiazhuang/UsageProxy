import Foundation

final class SingBoxAPI {
    private let baseURL: URL
    private let secret: String
    private let session: URLSession

    init(port: Int, secret: String) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.secret = secret
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.connectionProxyDictionary = [:] // API 只走本机，不能被系统代理接管
        self.session = URLSession(configuration: cfg)
    }

    private func request(method: String, path: String, body: [String: Any]? = nil,
                         timeout: TimeInterval = 4) -> (Int, Data)? {
        guard let url = URL(string: baseURL.absoluteString + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        if let body = body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        let task = session.dataTask(with: req) { data, response, error in
            defer { sem.signal() }
            guard error == nil, let http = response as? HTTPURLResponse else { return }
            result = (http.statusCode, data ?? Data())
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            return nil
        }
        return result
    }

    func version() -> String? {
        guard let (code, data) = request(method: "GET", path: "/version"),
              code == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["version"] as? String
    }

    func now(of group: String) -> String? {
        let encoded = group.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? group
        guard let (code, data) = request(method: "GET", path: "/proxies/\(encoded)"),
              code == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["now"] as? String
    }

    func select(_ tag: String) -> Bool {
        guard let (code, _) = request(method: "PUT", path: "/proxies/proxy", body: ["name": tag]) else { return false }
        return code == 200 || code == 204
    }

    func delay(tag: String, url: String = "https://www.gstatic.com/generate_204",
               timeout: Int = 3000) -> Int? {
        let encodedTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        var comps = URLComponents()
        comps.path = "/proxies/\(encodedTag)/delay"
        comps.queryItems = [
            URLQueryItem(name: "timeout", value: String(timeout)),
            URLQueryItem(name: "url", value: url),
        ]
        guard let query = comps.percentEncodedQuery else { return nil }
        guard let (code, data) = request(method: "GET", path: "/proxies/\(encodedTag)/delay?\(query)", timeout: 5),
              code == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let delay = obj["delay"] as? Int { return delay }
        if let number = obj["delay"] as? NSNumber { return number.intValue }
        return nil
    }
}

final class SingBoxCore {
    let binaryURL: URL
    let configURL: URL
    let logURL: URL
    var onUnexpectedExit: ((Int32) -> Void)?

    private var process: Process?
    private var logHandle: FileHandle?
    private var stopping = false

    init(binaryURL: URL, configURL: URL, logURL: URL) {
        self.binaryURL = binaryURL
        self.configURL = configURL
        self.logURL = logURL
    }

    var isRunning: Bool {
        process?.isRunning ?? false
    }

    func start() throws {
        stop()
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw ProxyError.missingResource("bin/sing-box")
        }
        killStaleProcesses()
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: logURL)
        _ = try? handle.seekToEnd()
        logHandle = handle

        let p = Process()
        p.executableURL = binaryURL
        p.arguments = ["run", "-c", configURL.path]
        p.currentDirectoryURL = configURL.deletingLastPathComponent()
        p.standardOutput = handle
        p.standardError = handle
        stopping = false
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                let unexpected = !self.stopping
                self.process = nil
                self.closeLog()
                if unexpected {
                    log("sing-box exited unexpectedly status=\(proc.terminationStatus)")
                    self.onUnexpectedExit?(proc.terminationStatus)
                }
            }
        }
        do {
            try p.run()
        } catch {
            closeLog()
            throw ProxyError.coreStartFailed(error.localizedDescription)
        }
        process = p
        log("sing-box started pid=\(p.processIdentifier)")
    }

    func stop() {
        guard let p = process else {
            closeLog()
            return
        }
        stopping = true
        process = nil
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(2.0)
        while p.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            usleep(100_000)
        }
        closeLog()
        stopping = false
        log("sing-box stopped")
    }

    func waitUntilReady(apiPort: Int, secret: String, timeout: TimeInterval = 8) -> Bool {
        let api = SingBoxAPI(port: apiPort, secret: secret)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let version = api.version() {
                log("sing-box ready version=\(version)")
                return true
            }
            if !isRunning { return false }
            usleep(150_000)
        }
        return false
    }

    func tailLog(lines: Int = 4) -> String {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return "" }
        let parts = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        return parts.suffix(lines).joined(separator: " | ")
    }

    private func closeLog() {
        try? logHandle?.close()
        logHandle = nil
    }

    /// 上次进程被强杀/崩溃时可能留下孤儿 sing-box 进程，占用本地端口；启动前按配置路径清理。
    private func killStaleProcesses() {
        func pids() -> [Int32] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-f", configURL.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            return text.components(separatedBy: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        }
        let stale = pids()
        guard !stale.isEmpty else { return }
        log("killing stale sing-box processes pid=\(stale)")
        for pid in stale { kill(pid, SIGTERM) }
        usleep(200_000)
        let remaining = pids()
        for pid in remaining { kill(pid, SIGKILL) }
        if !remaining.isEmpty {
            usleep(100_000)
            log("force killed stale sing-box pid=\(remaining)")
        }
    }
}
