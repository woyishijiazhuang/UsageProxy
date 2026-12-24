import Foundation

private let appLogQueue = DispatchQueue(label: "com.usageproxy.log")
private let appLogFormatter = ISO8601DateFormatter()

func log(_ message: String) {
    let now = Date()
    let url = AppPaths.appLog
    appLogQueue.async {
        let line = "[\(appLogFormatter.string(from: now))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: url.path) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 300_000 {
                try? data.write(to: url)
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url)
        }
    }
}
