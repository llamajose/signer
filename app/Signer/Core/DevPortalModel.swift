import Foundation
import Observation

/// Backs the Developer Portal screens.
@MainActor
@Observable
final class DevPortalModel {
    private(set) var snapshot: PortalSnapshot?
    private(set) var isLoading = false
    private(set) var isActing = false
    /// Load failure (whole snapshot).
    private(set) var loadError: String?
    /// Last add/delete/revoke/download failure.
    var actionError: String?

    func load(teamId: String) async {
        guard !isLoading else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            snapshot = try await fetchPortal(teamId: teamId)
        } catch {
            loadError = PortalModel.message(for: error)
        }
    }

    /// Runs a portal action, then reloads so lists reflect it.
    /// Returns true on success.
    @discardableResult
    func act(teamId: String, _ action: () async throws -> Void) async -> Bool {
        guard !isActing else { return false }
        isActing = true
        actionError = nil
        defer { isActing = false }
        do {
            try await action()
        } catch {
            actionError = PortalModel.message(for: error)
            return false
        }
        await load(teamId: teamId)
        return true
    }

    func downloadProfile(teamId: String, profileId: String) async -> URL? {
        isActing = true
        actionError = nil
        defer { isActing = false }
        do {
            return URL(fileURLWithPath: try await portalDownloadProfile(teamId: teamId, profileId: profileId))
        } catch {
            actionError = PortalModel.message(for: error)
            return nil
        }
    }

    func signedOut() {
        snapshot = nil
        loadError = nil
        actionError = nil
    }
}
