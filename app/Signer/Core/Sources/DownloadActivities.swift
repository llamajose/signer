import ActivityKit
import Foundation

/// Starts, updates and ends the download Live Activities.
@MainActor
final class DownloadActivities {
    private typealias Attributes = DownloadActivityAttributes
    private var lastUpdate: [String: Date] = [:]

    private func activity(_ id: String) -> Activity<Attributes>? {
        Activity<Attributes>.activities.first { $0.attributes.jobID == id }
    }

    func start(_ job: DownloadJob) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = Attributes.ContentState(
            phase: .downloading, written: 0, total: job.expectedBytes ?? 0, bytesPerSecond: 0)
        if let existing = activity(job.id) {
            Task { await existing.update(ActivityContent(state: state, staleDate: nil)) }
            return
        }
        let attributes = Attributes(
            jobID: job.id, appName: job.appName,
            version: job.kind == .link ? "" : job.version, isUpdate: job.kind == .update)
        _ = try? Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil))
    }

    /// Throttled; `force` skips the throttle (used right before Signer is suspended).
    func progress(_ job: DownloadJob, written: Int64, total: Int64, speed: Double?, force: Bool = false) {
        guard let activity = activity(job.id) else { return }
        let now = Date()
        if !force, let last = lastUpdate[job.id], now.timeIntervalSince(last) < 1.5 { return }
        lastUpdate[job.id] = now
        var state = Attributes.ContentState(
            phase: .downloading, written: written, total: total, bytesPerSecond: speed ?? 0)
        if let speed, speed > 1, total > written, total > 0 {
            // A time range the bar can animate through by itself: at `now` it
            // shows the real fraction and reaches 100% at the estimated end.
            let remaining = Double(total - written) / speed
            let fraction = Double(written) / Double(total)
            let duration = remaining / max(0.001, 1 - fraction)
            state.estimateStart = now.addingTimeInterval(-fraction * duration)
            state.estimateEnd = now.addingTimeInterval(remaining)
        }
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    func ready(_ job: DownloadJob) {
        guard let activity = activity(job.id) else { return }
        let total = job.expectedBytes ?? 0
        let state = Attributes.ContentState(phase: .ready, written: total, total: total, bytesPerSecond: 0)
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    func failed(_ job: DownloadJob, message: String) {
        guard let activity = activity(job.id) else { return }
        let state = Attributes.ContentState(
            phase: .failed, written: 0, total: 0, bytesPerSecond: 0, message: message)
        Task {
            await activity.end(ActivityContent(state: state, staleDate: nil),
                               dismissalPolicy: .after(.now.addingTimeInterval(15 * 60)))
        }
    }

    func end(_ id: String) {
        lastUpdate[id] = nil
        guard let activity = activity(id) else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
