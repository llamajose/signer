import SwiftUI

/// Shown when Apple's development-certificate limit is reached.
struct RevokeCertificatesSheet: View {
    let certificates: [PortalCertificate]
    let onAnswer: ([String]) -> Void

    @State private var selected: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(certificates, id: \.serialNumber) { cert in
                        Button {
                            toggle(cert.serialNumber)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cert.machineName ?? cert.name ?? "Unnamed certificate")
                                        .foregroundStyle(.primary)
                                    Text(detail(for: cert))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: selected.contains(cert.serialNumber) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(cert.serialNumber) ? Color.red : Color.secondary)
                                    .font(.title3)
                            }
                        }
                    }
                } footer: {
                    Text("Apple only allows a few development certificates per account. Revoking one immediately breaks every app signed with it, including apps installed from Xcode or other sideloaders on that machine.")
                }
            }
            .navigationTitle("Certificate Limit Reached")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onAnswer([]) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Revoke", role: .destructive) { onAnswer(Array(selected)) }
                        .disabled(selected.isEmpty)
                }
            }
        }
    }

    private func toggle(_ serial: String) {
        if selected.contains(serial) { selected.remove(serial) } else { selected.insert(serial) }
    }

    private func detail(for cert: PortalCertificate) -> String {
        var parts = [cert.serialNumber]
        if let expires = cert.expiresAt {
            parts.append("expires " + Date(timeIntervalSince1970: TimeInterval(expires)).formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }
}
