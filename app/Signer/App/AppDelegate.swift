import UIKit
import UserNotifications

/// Background download events and notification taps.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        CrashReports.shared.start()
        return true
    }

    /// iOS woke Signer because background downloads finished.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == DownloadQueue.sessionIdentifier else {
            completionHandler()
            return
        }
        MainActor.assumeIsolated {
            AppServices.shared.sources.queue.setBackgroundCompletion(completionHandler)
        }
    }

    /// "Ready to sign" notification tapped: continue that download.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let jobID = response.notification.request.content.userInfo["downloadJob"] as? String
        completionHandler()
        guard let jobID else { return }
        Task { @MainActor in
            await AppServices.shared.sources.process(jobID: jobID)
        }
    }

    /// Keep the old behavior: no banners while Signer is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([])
    }
}
