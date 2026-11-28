import Foundation

/// One set of models for the whole process, shared by the UI, the Shortcuts
/// action and background refresh.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let model = AppModel()
    let account = AccountModel()
    let portal = PortalModel()
    let library = AppLibrary()
    let signer = SignModel()
    let devPortal = DevPortalModel()
    let installer = InstallModel()
    let refresher: RefreshModel
    let sources: SourcesModel

    private init() {
        refresher = RefreshModel(account: account, portal: portal, library: library, installer: installer)
        sources = SourcesModel(model: model, library: library, signer: signer, refresher: refresher)
        _ = NetworkStatus.shared // start watching Wi-Fi vs cellular
    }

    /// Starts the core and restores the saved session if needed.
    /// `interactive: false` never shows the 2FA sheet.
    func ensureSignedIn(interactive: Bool) async -> Bool {
        model.startCore()
        guard model.isCoreReady else { return false }
        await account.waitUntilSettled()
        if account.account == nil {
            await account.restoreSession(interactive: interactive)
        }
        return account.account != nil
    }
}
