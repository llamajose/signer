import SwiftUI

struct AccountView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                Section("Apple ID") {
                    Label("Not signed in", systemImage: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                }

                Section("Status") {
                    StatusRow(title: "Certificate", value: "None", systemImage: "checkmark.seal")
                    StatusRow(title: "Anisette server", value: "Not checked", systemImage: "server.rack")
                    StatusRow(title: "Pairing file", value: "Not imported", systemImage: "link")
                    StatusRow(title: "LocalDevVPN", value: "Unknown", systemImage: "network")
                }

                Section("About") {
                    switch model.coreState {
                    case .starting:
                        StatusRow(title: "Core", value: "Starting…", systemImage: "cpu")
                    case .ready(let version):
                        StatusRow(title: "Core", value: version, systemImage: "cpu")
                    case .failed(let message):
                        StatusRow(title: "Core", value: message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Account")
        }
    }
}

private struct StatusRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        LabeledContent {
            Text(value).foregroundStyle(.secondary)
        } label: {
            Label(title, systemImage: systemImage)
        }
    }
}
