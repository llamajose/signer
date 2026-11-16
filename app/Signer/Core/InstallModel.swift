import Foundation
import Observation

/// Installs signed apps on this iPhone through LocalDevVPN.
@MainActor
@Observable
final class InstallModel {
    struct Progress: Equatable {
        var fraction: Float
        var stage: String
    }

    /// In-flight installs by app id.
    private(set) var progress: [String: Progress] = [:]
    /// Last error by app id.
    private(set) var errors: [String: String] = [:]

    func isInstalling(_ app: LibraryApp) -> Bool { progress[app.id] != nil }

    @discardableResult
    func install(_ app: LibraryApp, library: AppLibrary, portal: PortalModel) async -> Bool {
        guard progress[app.id] == nil else { return false }
        errors[app.id] = nil
        portal.refreshVPN()
        guard portal.hasPairingFile else {
            errors[app.id] = "Import a pairing file on the Account tab first."
            return false
        }
        guard portal.vpnConnected else {
            errors[app.id] = "LocalDevVPN isn't connected. Open LocalDevVPN, tap Connect, then try again."
            return false
        }
        progress[app.id] = Progress(fraction: 0, stage: "Connecting")
        defer { progress[app.id] = nil }
        do {
            let info = try await installSignedApp(
                id: app.id,
                appDirName: app.appDirName,
                pairingPath: try PortalModel.pairingFileURL.path,
                progress: InstallProgressBridge(model: self, id: app.id))
            portal.remember(info)
            library.markInstalled(app.id)
            LogStore.shared.append(level: .info, target: "app", message: "Installed \(app.name)")
            return true
        } catch {
            errors[app.id] = PortalModel.message(for: error) ?? "Install cancelled."
            return false
        }
    }

    func clearError(_ app: LibraryApp) {
        errors[app.id] = nil
    }

    fileprivate func update(_ id: String, _ fraction: Float, _ stage: String) {
        guard progress[id] != nil else { return }
        progress[id] = Progress(fraction: fraction, stage: stage)
    }
}

private final class InstallProgressBridge: SignProgress, @unchecked Sendable {
    private let model: InstallModel
    private let id: String

    init(model: InstallModel, id: String) {
        self.model = model
        self.id = id
    }

    func update(fraction: Float, stage: String) {
        Task { @MainActor in model.update(id, fraction, stage) }
    }
}
