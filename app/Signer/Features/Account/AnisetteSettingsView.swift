import SwiftUI

struct AnisetteSettingsView: View {
    @Environment(AccountModel.self) private var account
    @State private var customURL = ""
    @State private var addError: String?

    private var servers: AnisetteServers { account.anisette }

    var body: some View {
        @Bindable var servers = account.anisette
        List {
            Section {
                ForEach(servers.servers) { server in
                    ServerRow(server: server, selected: AnisetteServers.same(server.url, account.anisetteURL),
                              health: servers.health[server.url]) {
                        account.anisetteURL = server.url
                    }
                    .deleteDisabled(AnisetteServers.same(server.url, account.anisetteURL))
                }
                .onDelete { offsets in
                    for index in offsets { servers.remove(servers.servers[index]) }
                }
                .onMove { servers.move(from: $0, to: $1) }
            } header: {
                Text("Servers")
            } footer: {
                if let error = servers.listError {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text("Tap a server to use it. Changes take effect on the next sign-in.")
                }
            }

            Section {
                Toggle("Switch if the server is down", isOn: $servers.autoFallback)
            } footer: {
                Text("Before signing in, Signer checks the chosen server. If it doesn't answer, it uses the next working server in this list (drag to reorder) and makes it the new choice.")
            }

            Section {
                HStack {
                    TextField("https://ani.example.com", text: $customURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(addCustom)
                    Button("Add", action: addCustom)
                        .disabled(customURL.trimmed.isEmpty)
                }
            } header: {
                Text("Custom Server")
            } footer: {
                if let addError {
                    Text(addError).foregroundStyle(.red)
                } else {
                    Text("Any anisette v3 server works, including one you host yourself.")
                }
            }

            Section {
                Button {
                    Task {
                        await servers.updateList()
                        await servers.checkAll()
                    }
                } label: {
                    HStack {
                        Label("Get SideStore's Server List", systemImage: "arrow.down.circle")
                        Spacer()
                        if servers.isUpdatingList { ProgressView() }
                    }
                }
                .disabled(servers.isUpdatingList)
                Button("Use Default (iloader)") {
                    account.anisetteURL = defaultAnisetteUrl()
                }
                .disabled(AnisetteServers.same(account.anisetteURL, defaultAnisetteUrl()))
            }
        }
        .navigationTitle("Anisette Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Test All") { Task { await servers.checkAll() } }
            }
            ToolbarItem(placement: .secondaryAction) {
                EditButton()
            }
        }
        .refreshable { await servers.checkAll() }
        .task { await servers.checkAll() }
    }

    private func addCustom() {
        addError = nil
        if let url = servers.addCustom(customURL) {
            account.anisetteURL = url
            customURL = ""
        } else {
            addError = "That isn't a valid URL."
        }
    }
}

private struct ServerRow: View {
    let server: AnisetteServers.Server
    let selected: Bool
    let health: AnisetteServers.Health?
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 12) {
                status
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(server.name).foregroundStyle(.primary)
                        if server.isCustom { Badge(text: "Custom", color: .purple) }
                    }
                    Text(URL(string: server.url)?.host() ?? server.url)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                detail
                if selected {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch health {
        case .checking:
            ProgressView().controlSize(.mini).frame(width: 10)
        case .online:
            Circle().fill(.green).frame(width: 10, height: 10)
        case .offline:
            Circle().fill(.red).frame(width: 10, height: 10)
        case nil:
            Circle().fill(.secondary.opacity(0.4)).frame(width: 10, height: 10)
        }
    }

    @ViewBuilder private var detail: some View {
        switch health {
        case .online(let ms):
            Text("\(ms) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        case .offline(let reason):
            Text(reason).font(.caption).foregroundStyle(.red)
        default:
            EmptyView()
        }
    }
}
