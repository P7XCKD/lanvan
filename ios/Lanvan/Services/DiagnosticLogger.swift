import Foundation

/// Thread-safe, disk-persisted ring-buffer logger so iOS diagnostic reports include
/// real server, network, upload, and previous-session crash context.
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    private let lock = NSLock()
    private var ringBuffer: [String] = []
    private let maxMemoryLines = 150
    private let maxLogBytes: Int64 = 256 * 1024
    private var logFileURL: URL?
    private let formatter: ISO8601DateFormatter

    private init() {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        self.formatter = fmt
    }

    public func configure(dataRoot: URL) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let url = dataRoot.appendingPathComponent("lanvan_ios.log")
        self.logFileURL = url
        if ringBuffer.isEmpty, let existing = try? String(contentsOf: url, encoding: .utf8) {
            let lines = existing.components(separatedBy: .newlines).filter { !$0.isEmpty }
            ringBuffer = Array(lines.suffix(maxMemoryLines))
        }
    }

    public func log(_ category: String, _ message: String) {
        let line = "[\(formatter.string(from: Date()))] [\(category)] \(message)"
        lock.lock()
        ringBuffer.append(line)
        if ringBuffer.count > maxMemoryLines {
            ringBuffer.removeFirst(ringBuffer.count - maxMemoryLines)
        }
        let url = logFileURL
        lock.unlock()

        if let url {
            appendToDisk(line: line + "\n", url: url)
        }
    }

    public func recentLines(limit: Int = 60) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if !ringBuffer.isEmpty {
            return Array(ringBuffer.suffix(limit))
        }
        if let url = logFileURL, let text = try? String(contentsOf: url, encoding: .utf8) {
            let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
            return Array(lines.suffix(limit))
        }
        return []
    }

    private func appendToDisk(line: String, url: URL) {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > maxLogBytes {
            // Keep the newest half of the log on rotation
            if let existing = try? String(contentsOf: url, encoding: .utf8) {
                let lines = existing.components(separatedBy: .newlines).filter { !$0.isEmpty }
                let kept = lines.suffix(maxMemoryLines / 2).joined(separator: "\n") + "\n"
                try? kept.data(using: .utf8)?.write(to: url, options: .atomic)
            }
        }

        guard let data = line.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
