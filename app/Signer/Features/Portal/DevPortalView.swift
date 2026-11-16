import SwiftUI

/// Entry screen: team info, section counts, and anything that failed to load.
struct DevPortalView: View {
    @Environment(AccountModel.self) private var account
    @Environment(DevPortalModel.self) private var portal

    private var team: TeamInfo? { account.account?.teams.first }

    var body: some View {
        List {
            if let team {
                Section("Team") {
                    LabeledContent("Name", value: team.name ?? "Unnamed")
                    CopyRow(title: "Team ID", value: team.teamId)
                    if let kind = team.kind { LabeledContent("Type", value: kind) }
                    if let snapshot = portal.snapshot {
                        if let max = snapshot.appIdMax, let left = snapshot.appIdAvailable {
                            LabeledContent("App IDs left this week", value: "\(left) of \(max)")
                        } else {
                            LabeledContent("App IDs", value: "\(snapshot.appIds.count) registered")
                        }
                    }
                }
            }

            if let error = portal.loadError {
                Section {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            if let snapshot = portal.snapshot {
                Section {
                    NavigationLink { AppIdsView() } label: {
                        CountLabel("App IDs", "app.badge", snapshot.appIds.count)
                    }
                    NavigationLink { CertificatesView() } label: {
                        CountLabel("Certificates", "checkmark.seal", snapshot.certificates.count)
                    }
                    NavigationLink { ProfilesView() } label: {
                        CountLabel("Provisioning Profiles", "doc.badge.gearshape", snapshot.profiles.count)
                    }
                    NavigationLink { DevicesView() } label: {
                        CountLabel("Devices", "iphone", snapshot.devices.count)
                    }
                    NavigationLink { AppGroupsView() } label: {
                        CountLabel("App Groups", "square.stack.3d.up", snapshot.appGroups.count)
                    }
                }

                if !snapshot.errors.isEmpty {
                    Section("Couldn't load everything") {
                        ForEach(snapshot.errors, id: \.self) { error in
                            Text(error).font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                }
            } else if portal.isLoading {
                Section {
                    HStack { Spacer(); ProgressView("Loading from Apple…"); Spacer() }
                        .padding(.vertical)
                }
            }
        }
        .navigationTitle("Developer Portal")
        .refreshable { await reload() }
        .task { if portal.snapshot == nil { await reload() } }
        .portalErrorAlert(portal)
    }

    private func reload() async {
        if let team { await portal.load(teamId: team.teamId) }
    }
}

private struct CountLabel: View {
    let title: String
    let icon: String
    let count: Int

    init(_ title: String, _ icon: String, _ count: Int) {
        self.title = title
        self.icon = icon
        self.count = count
    }

    var body: some View {
        LabeledContent {
            Text("\(count)").foregroundStyle(.secondary)
        } label: {
            Label(title, systemImage: icon)
        }
    }
}

/// Team ID for actions; views below are only reachable when signed in.
struct TeamIdReader<Content: View>: View {
    @Environment(AccountModel.self) private var account
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        if let teamId = account.account?.teams.first?.teamId {
            content(teamId)
        } else {
            ContentUnavailableView("Signed out", systemImage: "person.crop.circle.badge.xmark")
        }
    }
}
