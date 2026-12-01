import Foundation
import Observation
import SwiftUI

/// Asks Apple whether Signer's signing certificate is still good.
@MainActor
@Observable
final class CertificateChecker {
    static let shared = CertificateChecker()

    private(set) var status: CertificateStatus?
    private(set) var isChecking = false
    private(set) var lastChecked: Date?

    /// Problems worth a warning on the Apps tab.
    var needsAttention: Bool {
        guard let state = status?.state else { return false }
        return state == .revoked || state == .expired || state == .missing
    }

    func check(teamId: String?) async {
        guard let teamId, !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let result = try await appleIdCertificateStatus(teamId: teamId)
            status = result
            lastChecked = .now
            let level: LogLevel = result.state == .valid ? .info : .warn
            LogStore.shared.append(level: level, target: "certificate",
                                   message: "Certificate status: \(Self.title(result.state))\(result.detail.map { " (\($0))" } ?? "")")
        } catch {
            LogStore.shared.append(level: .warn, target: "certificate",
                                   message: "Couldn't check the certificate: \(PortalModel.message(for: error) ?? "\(error)")")
        }
    }

    /// At most every 30 minutes.
    func checkIfStale(teamId: String?) async {
        if let lastChecked, Date.now.timeIntervalSince(lastChecked) < 1800 { return }
        await check(teamId: teamId)
    }

    func signedOut() {
        status = nil
        lastChecked = nil
    }

    static func title(_ state: CertificateState) -> String {
        switch state {
        case .valid: "Valid"
        case .revoked: "Revoked"
        case .expired: "Expired"
        case .missing: "Not on your team"
        case .unknown: "Unknown"
        }
    }

    static func color(_ state: CertificateState) -> Color {
        switch state {
        case .valid: .green
        case .revoked, .expired: .red
        case .missing: .orange
        case .unknown: .secondary
        }
    }
}

/// Warning shown on the Apps tab when the certificate is revoked, expired or gone.
struct CertificateWarningCard: View {
    @Environment(RefreshModel.self) private var refresher
    @State private var checker = CertificateChecker.shared

    var body: some View {
        if checker.needsAttention, let state = checker.status?.state {
            VStack(alignment: .leading, spacing: 10) {
                Label(headline(state), systemImage: "exclamationmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(CertificateChecker.color(state))
                Text(detail(state)).font(.footnote).foregroundStyle(.secondary)
                Button {
                    Task { _ = await refresher.refreshAll(withinDays: nil) }
                } label: {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(refresher.isRefreshingAll)
            }
            .glassCard()
        }
    }

    private func headline(_ state: CertificateState) -> String {
        switch state {
        case .revoked: "Signing certificate revoked"
        case .expired: "Signing certificate expired"
        default: "Signing certificate is gone"
        }
    }

    private func detail(_ state: CertificateState) -> String {
        switch state {
        case .missing:
            "Signer's certificate isn't on your team anymore (revoked or deleted). Apps signed with it may stop opening. Refresh All re-signs them with a new certificate."
        default:
            "Apps signed with it won't open. Refresh All re-signs them with a new certificate."
        }
    }
}
