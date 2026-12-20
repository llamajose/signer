import SwiftUI

/// Exports the certificate (.p12) + a wildcard provisioning profile
/// (.mobileprovision) as a zip for KSign, ESign, Feather and similar.
struct ExportSigningView: View {
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @State private var password = "signer"

    private var teamId: String? { account.account?.teams.first?.teamId }

    private var canExport: Bool {
        teamId != nil && portal.udid != nil && !password.isEmpty && !portal.isWorking
    }

    var body: some View {
        Form {
            Section {
                Label {
                    Text("**Paid Apple Developer Program account required.** Free Apple IDs can't create the wildcard App ID this uses, and free certificates expire every 7 days.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } footer: {
                Text("Creates a .zip with your certificate (.p12) and a wildcard provisioning profile (.mobileprovision) that any bundle ID can use. Import both into KSign, ESign, Feather or another sideloader.")
            }

            Section("Requirements") {
                Requirement(met: account.account != nil, title: "Signed in", detail: account.account?.email)
                Requirement(
                    met: portal.udid != nil,
                    title: "Pairing file imported",
                    detail: portal.udid.map { "This device (\($0)) gets added to the profile" }
                        ?? "Import it on the Settings tab")
            }

            Section {
                TextField("p12 password", text: $password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("p12 password")
            } footer: {
                Text("Other sideloaders ask for this when importing the certificate. It's also written to README.txt inside the zip.")
            }

            Section {
                Button {
                    guard let teamId else { return }
                    Task { await portal.exportBundle(teamId: teamId, password: password) }
                } label: {
                    HStack {
                        Text(portal.working == .export ? "Creating…" : "Create ZIP")
                        Spacer()
                        if portal.working == .export { ProgressView() }
                    }
                }
                .disabled(!canExport)
            } footer: {
                if let error = portal.lastError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            if let export = portal.lastExport {
                Section {
                    ShareLink(item: URL(fileURLWithPath: export.zipPath)) {
                        Label("Share or Save ZIP", systemImage: "square.and.arrow.up")
                    }
                    LabeledContent("Profile", value: export.profileName)
                    LabeledContent("Profile expires", value: Self.date(export.profileExpiresAt))
                    LabeledContent("Certificate expires", value: Self.date(export.certificate.expiresAt))
                } header: {
                    Text("Ready")
                } footer: {
                    Text("Keep this zip private: anyone with it can sign apps as your team. Only devices registered on your team can install apps signed with it.")
                }
            }
        }
        .navigationTitle("Export p12 + Profile")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func date(_ unix: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .abbreviated, time: .omitted)
    }
}

private struct Requirement: View {
    let met: Bool
    let title: String
    let detail: String?

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: met ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(met ? .green : .secondary)
        }
    }
}
