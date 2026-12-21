import Foundation
import Observation

struct LogEntry: Identifiable, Hashable {
    let id = UUID()
    let date: Date
    let level: LogLevel
    let target: String
    let message: String
}

/// The Logs tab. Fed by Rust (via RustLogBridge) and by Swift. Every line is
/// also written to Application Support/logs/signer.log (about 2 MB at most),
/// so logs from before Signer closed or crashed are still there next launch.
@MainActor
@Observable
final class LogStore {
    static let shared = LogStore()

    private static let maxEntries = 2_000

    private(set) var entries: [LogEntry] = []
    @ObservationIgnored private let file = LogFile()

    init() {
        entries = file.previousLines(limit: 500).map {
            LogEntry(date: $0.date, level: $0.level, target: $0.target, message: $0.message)
        }
        let info = Bundle.main.infoDictionary
        append(level: .info, target: "app", message: "Signer \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")) started")
    }

    func append(level: LogLevel, target: String, message: String) {
        let entry = LogEntry(date: .now, level: level, target: target, message: message)
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        file.write(Self.line(entry))
    }

    func clear() {
        entries.removeAll()
        file.clear()
    }

    func exportText() -> String {
        entries.map(Self.line).joined(separator: "\n")
    }

    /// The whole saved log (this and earlier sessions), oldest first.
    func savedText() -> String { file.read() }

    nonisolated(unsafe) static let dateFormat: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func line(_ e: LogEntry) -> String {
        "\(dateFormat.string(from: e.date)) [\(e.level.label)] \(e.target): \(e.message.replacingOccurrences(of: "\n", with: " ⏎ "))"
    }
}

/// The log file, written off the main thread. Past 2 MB the older half is dropped.
final class LogFile: @unchecked Sendable {
    private static let maxBytes = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "com.llamajose.signer.logfile")
    let url: URL

    init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("signer.log")
    }

    func write(_ line: String) {
        queue.async { [url] in
            let data = Data((line + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                let size = (try? handle.seekToEnd()) ?? 0
                if size > UInt64(Self.maxBytes) {
                    try? handle.close()
                    Self.trim(url)
                    if let again = try? FileHandle(forWritingTo: url) {
                        _ = try? again.seekToEnd()
                        try? again.write(contentsOf: data)
                        try? again.close()
                    }
                    return
                }
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Keeps the newer half, starting at a line boundary.
    private static func trim(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        var tail = data.suffix(maxBytes / 2)
        if let newline = tail.firstIndex(of: 0x0A) { tail = tail[(newline + 1)...] }
        try? Data(tail).write(to: url, options: .atomic)
    }

    func read() -> String {
        queue.sync { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    }

    func clear() {
        queue.async { [url] in try? Data().write(to: url) }
    }

    struct Line {
        let date: Date
        let level: LogLevel
        let target: String
        let message: String
    }

    /// The last lines of earlier sessions, for the Logs tab.
    func previousLines(limit: Int) -> [Line] {
        let lines = read().split(separator: "\n").suffix(limit)
        return lines.compactMap { raw in
            // 2026-12-20T21:30:00.000Z [INFO] app: message
            let parts = raw.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, let date = LogStore.dateFormat.date(from: String(parts[0])) else { return nil }
            let level: LogLevel = switch parts[1] {
            case "[ERROR]": .error
            case "[WARN]": .warn
            case "[DEBUG]": .debug
            case "[TRACE]": .trace
            default: .info
            }
            let rest = parts[2]
            guard let colon = rest.range(of: ": ") else { return nil }
            return Line(date: date, level: level, target: String(rest[..<colon.lowerBound]),
                        message: String(rest[colon.upperBound...]))
        }
    }
}

/// Receives log lines from Rust worker threads and hops to the main actor.
final class RustLogBridge: LogSink, @unchecked Sendable {
    func log(level: LogLevel, target: String, message: String) {
        Task { @MainActor in
            LogStore.shared.append(level: level, target: target, message: message)
        }
    }
}

extension LogLevel {
    var label: String {
        switch self {
        case .trace: "TRACE"
        case .debug: "DEBUG"
        case .info: "INFO"
        case .warn: "WARN"
        case .error: "ERROR"
        }
    }

    var severity: Int {
        switch self {
        case .trace: 0
        case .debug: 1
        case .info: 2
        case .warn: 3
        case .error: 4
        }
    }
}
