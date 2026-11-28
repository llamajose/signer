import ActivityKit
import Foundation

/// Live Activity for an IPA download (Dynamic Island + Lock Screen).
/// Compiled into both the app and the widget extension.
struct DownloadActivityAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable {
        case downloading, ready, failed
    }

    struct ContentState: Codable, Hashable {
        var phase: Phase
        var written: Int64
        var total: Int64
        var bytesPerSecond: Double
        /// When set, the bar animates on its own from `estimateStart` to
        /// `estimateEnd` (the app can't push updates while it's suspended).
        var estimateStart: Date?
        var estimateEnd: Date?
        var message: String?

        var fraction: Double {
            total > 0 ? min(1, Double(written) / Double(total)) : 0
        }
    }

    var jobID: String
    var appName: String
    /// Empty for links.
    var version: String
    var isUpdate: Bool
}
