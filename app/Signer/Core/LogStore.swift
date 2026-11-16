import Foundation
import Observation

struct LogEntry: Identifiable, Hashable {
    let id = UUID()
    let date: Date
    let level: LogLevel
    let target: String
    let message: String
}

/// In-memory log shown in the Logs tab. Fed by Rust (via RustLogBridge) and by Swift.
@MainActor
@Observable
final class LogStore {
    static let shared = LogStore()

    private static let maxEntries = 2_000

    private(set) var entries: [LogEntry] = []

    func append(level: LogLevel, target: String, message: String) {
        entries.append(LogEntry(date: .now, level: level, target: target, message: message))
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportText() -> String {
        let formatter = ISO8601DateFormatter()
        return entries.map { e in
            "\(formatter.string(from: e.date)) [\(e.level.label)] \(e.target): \(e.message)"
        }.joined(separator: "\n")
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
