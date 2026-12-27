import Foundation
import Observation
import UserNotifications

/// Re-signs apps from their kept original IPA + saved settings, then
/// reinstalls them through LocalDevVPN.
@MainActor
@Observable
final class RefreshModel {
    struct Progress: Equatable {
        var fraction: Float
        var stage: String
    }

    struct Summary {
        var message: String
        var refreshed = 0
        var failed = 0
    }

    private(set) var progress: [String: Progress] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var isRefreshingAll = false
    private(set) var lastSummary: String?

    @ObservationIgnored private let account: AccountModel
    @ObservationIgnored private let portal: PortalModel
    @ObservationIgnored private let library: AppLibrary
    @ObservationIgnored private let installer: InstallModel

    init(account: AccountModel, portal: PortalModel, library: AppLibrary, installer: InstallModel) {
        self.account = account
        self.portal = portal
        self.library = library
        self.installer = installer
    }

    func isRefreshing(_ app: LibraryApp) -> Bool { progress[app.id] != nil }

    func dismissSummary() { lastSummary = nil }

    // MARK: One app

    @discardableResult
    func refresh(_ app: LibraryApp, interactive: Bool = true) async -> Bool {
        guard progress[app.id] == nil, !installer.isInstalling(app) else { return false }
        errors[app.id] = nil
        installer.clearError(app)
        let custom = app.customization ?? Customization(legacy: app.options)
        var certificate: CertificateSigning?
        if let certId = custom.certificateId {
            guard let signing = CertificateStore.shared.signing(for: certId) else {
                errors[app.id] = "The certificate this app was signed with was removed. Edit the app and pick another."
                return false
            }
            certificate = signing
        }
        let teamId = account.account?.teams.first?.teamId
        guard certificate != nil || teamId != nil else {
            errors[app.id] = "Sign in to your Apple ID on the Settings tab first."
            return false
        }
        progress[app.id] = Progress(fraction: 0, stage: "Preparing")
        let options = custom.signOptions(icons: [], deviceUdid: portal.udid, deviceName: portal.deviceName,
                                         certificate: certificate)
        do {
            let signed = try await refreshApp(
                id: app.id, teamId: teamId ?? "", options: options,
                progress: RefreshProgressBridge(model: self, id: app.id),
                certHandler: interactive ? portal.certificateLimitHandler : portal.unattendedCertificateLimitHandler)
            library.refreshed(app.id, with: signed)
            progress[app.id] = nil
        } catch {
            progress[app.id] = nil
            let message = PortalModel.message(for: error) ?? "Refresh cancelled."
            errors[app.id] = message
            LastFailure.record(LastFailure(
                stage: "refresh", appName: app.name, bundleId: app.bundleId, sizeBytes: nil, extensions: nil,
                signing: certificate == nil ? "Apple ID" : ".p12", error: message, date: .now))
            return false
        }

        guard let updated = library.apps.first(where: { $0.id == app.id }) else { return false }
        if await installer.install(updated, library: library, portal: portal) {
            LogStore.shared.append(level: .info, target: "app", message: "Refreshed \(updated.name)")
            return true
        }
        errors[app.id] = "Re-signed, but not reinstalled: " + (installer.errors[app.id] ?? "install failed.")
        installer.clearError(updated)
        return false
    }

    /// Installs the signed copy Signer kept. If iOS says that copy's signature is
    /// broken, installing it again can't work, so sign it again and install that.
    @discardableResult
    func install(_ app: LibraryApp) async -> Bool {
        guard progress[app.id] == nil else { return false }
        errors[app.id] = nil
        if await installer.install(app, library: library, portal: portal) { return true }
        guard let error = installer.errors[app.id],
              error.contains("0xe8008017") || error.contains("Failed to verify code signature") else { return false }
        LogStore.shared.append(level: .warn, target: "app",
                               message: "iOS rejected the saved copy of \(app.name); signing it again")
        return await refresh(library.apps.first { $0.id == app.id } ?? app)
    }

    /// Signed in, pairing file imported and LocalDevVPN connected, without
    /// asking the user for anything.
    func readyForUnattendedInstall() async -> Bool {
        guard await AppServices.shared.ensureSignedIn(interactive: false) else { return false }
        guard portal.hasPairingFile else { return false }
        return await ConnectionModel.shared.check()
    }

    // MARK: Many apps

    /// `withinDays: nil` refreshes every app.
    func refreshAll(withinDays: Int?, interactive: Bool = true) async -> Summary {
        guard !isRefreshingAll else { return Summary(message: "A refresh is already running.") }
        isRefreshingAll = true
        defer { isRefreshingAll = false }

        let targets = library.apps.filter { withinDays == nil || $0.daysLeft <= withinDays! }
        guard !targets.isEmpty else {
            let summary = Summary(message: withinDays.map { "Nothing expires within \($0) days." } ?? "No apps to refresh.")
            lastSummary = summary.message
            return summary
        }
        var summary = Summary(message: "")
        for app in targets {
            if Task.isCancelled { break }
            if await refresh(app, interactive: interactive) { summary.refreshed += 1 } else { summary.failed += 1 }
        }
        let names = targets.filter { errors[$0.id] != nil }.map(\.name)
        summary.message = summary.failed == 0
            ? "Refreshed \(summary.refreshed) app\(summary.refreshed == 1 ? "" : "s")."
            : "Refreshed \(summary.refreshed) of \(targets.count). Failed: \(names.joined(separator: ", "))."
        lastSummary = summary.message
        return summary
    }

    /// For Shortcuts and background refresh: no prompts, a notification at the end.
    func runUnattended(withinDays: Int?, notify: Bool = true) async -> Summary {
        guard await AppServices.shared.ensureSignedIn(interactive: false) else {
            return finish(Summary(message: "Couldn't sign in to Apple without you. Open Signer and sign in.", failed: 1), notify)
        }
        portal.refreshVPN()
        guard portal.hasPairingFile else {
            return finish(Summary(message: "Import a pairing file in Signer first.", failed: 1), notify)
        }
        guard await ConnectionModel.shared.check() else {
            return finish(Summary(message: "Nothing was refreshed. " + ConnectionModel.shared.notReadyMessage, failed: 1), notify)
        }
        let summary = await refreshAll(withinDays: withinDays, interactive: false)
        let worthTelling = summary.refreshed > 0 || summary.failed > 0
        return finish(summary, notify && worthTelling)
    }

    private func finish(_ summary: Summary, _ notify: Bool) -> Summary {
        LogStore.shared.append(level: summary.failed > 0 ? .warn : .info, target: "refresh", message: summary.message)
        if notify { Notifier.post(title: "Signer", body: summary.message) }
        return summary
    }

    fileprivate func update(_ id: String, _ fraction: Float, _ stage: String) {
        guard progress[id] != nil else { return }
        progress[id] = Progress(fraction: fraction, stage: stage)
    }
}

private final class RefreshProgressBridge: SignProgress, @unchecked Sendable {
    private let model: RefreshModel
    private let id: String

    init(model: RefreshModel, id: String) {
        self.model = model
        self.id = id
    }

    func update(fraction: Float, stage: String) {
        Task { @MainActor in model.update(id, fraction, stage) }
    }
}

extension Customization {
    /// Settings for apps signed before Customization was stored.
    init(legacy options: LibraryApp.Options) {
        self.init()
        customBundleId = options.customBundleId ?? ""
        customName = options.customName ?? ""
        removeExtensions = options.removeExtensions
        increasedMemoryLimit = options.increasedMemoryLimit
    }
}

enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
