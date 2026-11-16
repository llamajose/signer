import SwiftUI

struct ProfilesView: View {
    @Environment(DevPortalModel.self) private var portal
    @State private var search = ""

    var body: some View {
        TeamIdReader { teamId in
            List {
                let profiles = (portal.snapshot?.profiles ?? [])
                    .filter { PortalFormat.matches(search, $0.name, $0.appIdentifier, $0.uuid) }
                Section {
                    ForEach(Array(profiles.enumerated()), id: \.offset) { _, profile in
                        NavigationLink { ProfileDetailView(profile: profile, teamId: teamId) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(profile.name).lineLimit(2)
                                    if PortalFormat.isPast(profile.expiresAt) { Badge(text: "Expired", color: .red) }
                                }
                                if let app = profile.appIdentifier {
                                    Text(app).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text([PortalFormat.date(profile.expiresAt).map { "until \($0)" },
                                      profile.deviceCount.map { "\($0) device\($0 == 1 ? "" : "s")" }]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if profiles.isEmpty { Text("No profiles").foregroundStyle(.secondary) }
                } footer: {
                    if portal.snapshot?.profilesFromApple == false {
                        Text("Apple didn't return a profile list, so these are the profiles inside apps Signer has signed.")
                    }
                }
            }
            .searchable(text: $search, prompt: "Name, App ID or UUID")
            .navigationTitle("Profiles")
            .refreshable { await portal.load(teamId: teamId) }
        }
    }
}

struct ProfileDetailView: View {
    @Environment(DevPortalModel.self) private var portal
    let profile: PortalProfile
    let teamId: String
    @State private var downloaded: URL?

    private var fileURL: URL? {
        downloaded ?? profile.localPath.map { URL(fileURLWithPath: $0) }
    }

    var body: some View {
        List {
            Section {
                CopyRow(title: "Name", value: profile.name, monospaced: false)
                if let app = profile.appIdentifier { CopyRow(title: "App ID", value: app) }
                if let uuid = profile.uuid { CopyRow(title: "UUID", value: uuid) }
                if let id = profile.profileId { CopyRow(title: "Profile ID", value: id) }
            }
            Section {
                if let type = profile.profileType { LabeledContent("Type", value: type) }
                if let status = profile.status { LabeledContent("Status", value: status) }
                if let expires = PortalFormat.date(profile.expiresAt) { LabeledContent("Expires", value: expires) }
                if let count = profile.deviceCount { LabeledContent("Devices", value: "\(count)") }
            }
            Section {
                if let fileURL {
                    ShareLink(item: fileURL) {
                        Label("Share .mobileprovision", systemImage: "square.and.arrow.up")
                    }
                } else if let id = profile.profileId {
                    Button {
                        Task { downloaded = await portal.downloadProfile(teamId: teamId, profileId: id) }
                    } label: {
                        HStack {
                            Label("Download .mobileprovision", systemImage: "arrow.down.doc")
                            if portal.isActing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(portal.isActing)
                }
            }
        }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .portalErrorAlert(portal)
    }
}
