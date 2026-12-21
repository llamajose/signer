import Foundation
import MetricKit

/// Signer's own crash reports from iOS (MetricKit), usually delivered on the
/// next launch. The latest one is kept for Report a Problem.
final class CrashReports: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = CrashReports()

    private var fileURL: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("logs/last-crash.json")
    }

    func start() {
        MXMetricManager.shared.add(self)
        save(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads)
    }

    private func save(_ payloads: [MXDiagnosticPayload]) {
        guard let payload = payloads.filter({ !($0.crashDiagnostics ?? []).isEmpty })
            .max(by: { $0.timeStampEnd < $1.timeStampEnd }),
              let crash = payload.crashDiagnostics?.last else { return }
        let data = crash.jsonRepresentation()
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        let summary = Self.summary(of: crash, at: payload.timeStampEnd)
        Task { @MainActor in
            LogStore.shared.append(level: .error, target: "crash", message: summary)
        }
    }

    static func summary(of crash: MXCrashDiagnostic, at date: Date) -> String {
        var parts = ["Signer \(crash.metaData.applicationBuildVersion) crashed around \(date.formatted(date: .abbreviated, time: .shortened))"]
        if let type = crash.exceptionType { parts.append("exception \(type)") }
        if let signal = crash.signal { parts.append("signal \(signal)") }
        if let reason = crash.terminationReason, !reason.isEmpty { parts.append(reason) }
        return parts.joined(separator: ", ")
    }

    /// The saved report as readable JSON, or nil if Signer hasn't crashed.
    func latest() -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: pretty, encoding: .utf8)
    }
}
