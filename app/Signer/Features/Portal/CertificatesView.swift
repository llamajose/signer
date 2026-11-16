import SwiftUI

struct CertificatesView: View {
    @Environment(DevPortalModel.self) private var portal
    @State private var search = ""

    var body: some View {
        TeamIdReader { teamId in
            List {
                let certs = (portal.snapshot?.certificates ?? [])
                    .filter { PortalFormat.matches(search, $0.machineName, $0.name, $0.serialNumber) }
                ForEach(certs, id: \.serialNumber) { cert in
                    NavigationLink { CertificateDetailView(cert: cert, teamId: teamId) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(cert.machineName ?? cert.name ?? "Unnamed")
                                if cert.isSigner { Badge(text: "Signer") }
                                if PortalFormat.isPast(cert.expiresAt) { Badge(text: "Expired", color: .red) }
                            }
                            Text(cert.serialNumber).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text([cert.typeName, PortalFormat.date(cert.expiresAt).map { "until \($0)" }]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .contextMenu {
                        Button("Copy Serial", systemImage: "doc.on.doc") { UIPasteboard.general.string = cert.serialNumber }
                    }
                }
                if certs.isEmpty { Text("No certificates").foregroundStyle(.secondary) }
            }
            .searchable(text: $search, prompt: "Name or serial")
            .navigationTitle("Certificates")
            .refreshable { await portal.load(teamId: teamId) }
        }
    }
}

struct CertificateDetailView: View {
    @Environment(DevPortalModel.self) private var portal
    @Environment(\.dismiss) private var dismiss
    let cert: PortalCertificateDetail
    let teamId: String
    @State private var confirmRevoke = false

    var body: some View {
        List {
            Section {
                CopyRow(title: "Serial number", value: cert.serialNumber)
                if let name = cert.name { CopyRow(title: "Name", value: name, monospaced: false) }
                if let machine = cert.machineName { CopyRow(title: "Machine name", value: machine, monospaced: false) }
                if let machineId = cert.machineId { CopyRow(title: "Machine ID", value: machineId) }
                if let id = cert.certificateId { CopyRow(title: "Certificate ID", value: id) }
            }
            Section {
                if let type = cert.typeName { LabeledContent("Type", value: type) }
                if let platform = cert.platform { LabeledContent("Platform", value: platform) }
                if let status = cert.status { LabeledContent("Status", value: status) }
                if let expires = PortalFormat.date(cert.expiresAt) { LabeledContent("Expires", value: expires) }
            }
            Section {
                Button("Revoke Certificate", role: .destructive) { confirmRevoke = true }
                    .disabled(portal.isActing)
            } footer: {
                Text(cert.isSigner
                     ? "This is Signer's own certificate. Revoking it breaks every app Signer has signed until you sign them again."
                     : "Revoking breaks every app signed with this certificate, on every device, including apps from Xcode or other sideloaders.")
            }
        }
        .navigationTitle(cert.machineName ?? "Certificate")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Revoke this certificate?", isPresented: $confirmRevoke, titleVisibility: .visible) {
            Button("Revoke", role: .destructive) {
                Task {
                    if await portal.act(teamId: teamId, {
                        try await portalRevokeCertificate(teamId: teamId, serialNumber: cert.serialNumber)
                    }) { dismiss() }
                }
            }
        } message: {
            Text("This can't be undone. Every app signed with it stops opening.")
        }
        .portalErrorAlert(portal)
    }
}
