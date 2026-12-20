import SwiftUI

/// SideStore and LiveContainer, from their official GitHub releases. Signing
/// gives SideStore its certificate (isideload's special-app handling) and the
/// install sends the pairing file (PairingApps), so they work on first launch.
enum StarterApp: String, CaseIterable, Identifiable {
    case liveContainerSideStore, sideStore, liveContainer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liveContainerSideStore: "LiveContainer + SideStore"
        case .sideStore: "SideStore"
        case .liveContainer: "LiveContainer"
        }
    }

    var detail: String {
        switch self {
        case .liveContainerSideStore: "Runs many apps in one app slot, with SideStore inside to refresh it."
        case .sideStore: "Sideloads and refreshes apps on its own."
        case .liveContainer: "Runs many apps in one app slot. Refresh it with Signer."
        }
    }

    var icon: String {
        switch self {
        case .liveContainerSideStore: "square.stack.3d.up.fill"
        case .sideStore: "bag.fill"
        case .liveContainer: "square.stack.3d.up"
        }
    }

    /// LiveContainer's maintainers recommend the nightly build over the last
    /// tagged release; SideStore's "latest" release is the current one.
    private var release: (api: String, asset: String) {
        switch self {
        case .liveContainerSideStore:
            ("https://api.github.com/repos/LiveContainer/LiveContainer/releases/tags/nightly", "LiveContainer+SideStore.ipa")
        case .sideStore:
            ("https://api.github.com/repos/SideStore/SideStore/releases/latest", "SideStore.ipa")
        case .liveContainer:
            ("https://api.github.com/repos/LiveContainer/LiveContainer/releases/tags/nightly", "LiveContainer.ipa")
        }
    }

    struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let assets: [Asset]
    }

    /// The IPA's download link in the current release.
    func downloadURL() async throws -> URL {
        var request = URLRequest(url: URL(string: release.api)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw StarterError("GitHub answered \(http.statusCode). Try again in a minute.")
        }
        let info = try JSONDecoder().decode(Release.self, from: data)
        guard let asset = info.assets.first(where: { $0.name == release.asset }) else {
            throw StarterError("The current \(title) release has no \(release.asset).")
        }
        return asset.browser_download_url
    }
}

struct StarterError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Import tab card: one tap to download SideStore or LiveContainer.
struct StarterAppsCard: View {
    @Environment(SourcesModel.self) private var sources
    @State private var fetching: StarterApp?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Get SideStore or LiveContainer").font(.headline)
            ForEach(StarterApp.allCases) { app in
                Button {
                    get(app)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: app.icon)
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 36, height: 36)
                            .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text(app.detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 6)
                        if fetching == app {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(fetching != nil)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Text("Downloads the latest official release, then signs it with your Apple ID and puts in your certificate and pairing file, so it works on first launch.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .glassCard()
    }

    private func get(_ app: StarterApp) {
        fetching = app
        error = nil
        Task {
            defer { fetching = nil }
            do {
                let url = try await app.downloadURL()
                try sources.download(link: url.absoluteString)
                LogStore.shared.append(level: .info, target: "app", message: "Downloading \(app.title) from \(url.absoluteString)")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
