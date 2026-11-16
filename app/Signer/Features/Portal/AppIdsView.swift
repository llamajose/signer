import SwiftUI

struct AppIdsView: View {
    @Environment(DevPortalModel.self) private var portal
    @State private var search = ""
    @State private var adding = false
    @State private var pendingDelete: PortalAppId?

    var body: some View {
        TeamIdReader { teamId in
            List {
                let ids = (portal.snapshot?.appIds ?? [])
                    .filter { PortalFormat.matches(search, $0.identifier, $0.name) }
                    .sorted { $0.identifier < $1.identifier }
                ForEach(ids, id: \.appIdId) { appId in
                    NavigationLink { AppIdDetailView(appId: appId, teamId: teamId) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(appId.identifier).font(.system(.body, design: .monospaced)).lineLimit(1)
                                if appId.isWildcard { Badge(text: "Wildcard", color: .purple) }
                            }
                            Text(appId.name).font(.caption).foregroundStyle(.secondary)
                            if let expires = PortalFormat.date(appId.expiresAt) {
                                Text("Expires \(expires)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contextMenu {
                        Button("Copy Identifier", systemImage: "doc.on.doc") { UIPasteboard.general.string = appId.identifier }
                        Button("Copy Full ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = appId.fullIdentifier }
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = appId }
                    }
                }
                if ids.isEmpty {
                    Text(search.isEmpty ? "No App IDs" : "No matches").foregroundStyle(.secondary)
                }
            }
            .searchable(text: $search, prompt: "Bundle ID or name")
            .navigationTitle("App IDs")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
            }
            .refreshable { await portal.load(teamId: teamId) }
            .sheet(isPresented: $adding) { AddAppIdSheet(teamId: teamId) }
            .confirmationDialog(
                "Delete \(pendingDelete?.identifier ?? "")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete App ID", role: .destructive) {
                    guard let target = pendingDelete else { return }
                    Task { await portal.act(teamId: teamId) { try await portalDeleteAppId(teamId: teamId, appIdId: target.appIdId) } }
                }
            } message: {
                Text("Apps signed with this App ID keep working until their profile expires, but can't be refreshed. On free accounts, deleting doesn't give back this week's App ID quota.")
            }
            .portalErrorAlert(portal)
        }
    }
}

struct AppIdDetailView: View {
    @Environment(DevPortalModel.self) private var portal
    @Environment(\.dismiss) private var dismiss
    let appId: PortalAppId
    let teamId: String
    @State private var confirmDelete = false

    var body: some View {
        List {
            Section {
                CopyRow(title: "Identifier", value: appId.identifier)
                CopyRow(title: "Full ID (with team prefix)", value: appId.fullIdentifier)
                CopyRow(title: "Name", value: appId.name, monospaced: false)
                CopyRow(title: "App ID ID", value: appId.appIdId)
                if let expires = PortalFormat.date(appId.expiresAt) {
                    LabeledContent("Expires", value: expires)
                }
            }
            Section("Capabilities") {
                if appId.features.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
                ForEach(appId.features, id: \.key) { feature in
                    LabeledContent {
                        Text(feature.value).foregroundStyle(.secondary)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(feature.name)
                            if feature.name != feature.key {
                                Text(feature.key).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section {
                Button("Delete App ID", role: .destructive) { confirmDelete = true }
                    .disabled(portal.isActing)
            }
        }
        .navigationTitle(appId.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete \(appId.identifier)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete App ID", role: .destructive) {
                Task {
                    if await portal.act(teamId: teamId, { try await portalDeleteAppId(teamId: teamId, appIdId: appId.appIdId) }) {
                        dismiss()
                    }
                }
            }
        } message: {
            Text("Apps signed with this App ID can't be refreshed afterwards.")
        }
        .portalErrorAlert(portal)
    }
}

private struct AddAppIdSheet: View {
    @Environment(DevPortalModel.self) private var portal
    @Environment(\.dismiss) private var dismiss
    let teamId: String
    @State private var name = ""
    @State private var identifier = ""

    private var valid: Bool {
        !name.trimmed.isEmpty && identifier.trimmed.range(of: #"^[A-Za-z0-9.\-]+(\.\*)?$|^\*$"#, options: .regularExpression) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("com.example.app", text: $identifier)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(.body, design: .monospaced))
                } footer: {
                    Text("Use reverse-DNS like com.you.app. Wildcards (com.you.* or *) need a paid account. Free accounts can create 10 App IDs per week.")
                }
                if let error = portal.actionError {
                    Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            .navigationTitle("New App ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if portal.isActing {
                        ProgressView()
                    } else {
                        Button("Add") {
                            Task {
                                if await portal.act(teamId: teamId, {
                                    try await portalAddAppId(teamId: teamId, name: name.trimmed, identifier: identifier.trimmed)
                                }) { dismiss() }
                            }
                        }
                        .disabled(!valid)
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
