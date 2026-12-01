import BackgroundTasks
import Foundation

/// Asks iOS to run a refresh of apps expiring within 3 days now and then.
/// iOS decides when (often overnight while charging); not guaranteed.
enum BackgroundRefresh {
    static let identifier = "com.llamajose.signer.refresh"
    private static let enabledKey = "backgroundRefreshEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            if newValue { schedule() } else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        }
    }

    /// Must run before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            schedule() // queue the next one first
            let work = Task { @MainActor in
                let started = Date()
                let summary = await AppServices.shared.refresher.runUnattended(withinDays: 3)
                // Leave a margin before iOS's limit (a few minutes for processing tasks).
                let auto = await AppServices.shared.sources.runAutoUpdates(deadline: started.addingTimeInterval(8 * 60))
                if !auto.updated.isEmpty {
                    Notifier.post(title: "Apps updated", body: auto.updated.joined(separator: ", "))
                }
                await AppServices.shared.sources.checkForUpdates(notify: true)
                task.setTaskCompleted(success: summary.failed == 0)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        guard isEnabled else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 3600)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            let message = "Couldn't schedule background refresh: \(error.localizedDescription)"
            Task { @MainActor in LogStore.shared.append(level: .warn, target: "refresh", message: message) }
        }
    }
}
