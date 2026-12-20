import SwiftUI

/// The bundle ID (and mode) to sign with so a new IPA replaces an app you
/// already have, e.g. after the developer changed the app's bundle ID.
struct AppIdChoice: Equatable {
    var bundleId: String
    var mode: Customization.BundleIdMode
    var name: String
    /// Set when the installed app can't be replaced as-is.
    var warning: String?

    /// From a Signer library app: sign it exactly the way that app was signed.
    init(library app: LibraryApp) {
        bundleId = app.bundleId
        let saved = app.customization ?? Customization(legacy: app.options)
        mode = saved.bundleIdMode == .exactTeamAppId ? .exactTeamAppId : .exact
        name = app.name
        warning = nil
    }

    /// From an app installed on this iPhone, using its App ID to pick the mode.
    init(installed app: InstalledApp, team: String?) {
        bundleId = app.bundleId
        name = app.name
        warning = nil
        mode = .exact
        guard let identifier = app.appIdentifier, let dot = identifier.firstIndex(of: ".") else { return }
        let appTeam = String(identifier[..<dot])
        let appId = String(identifier[identifier.index(after: dot)...])
        if let team, appTeam != team {
            warning = "\(app.name) was signed by another developer team, so iOS won't let your team replace it. Delete it first (its data goes with it), or sign it as a separate app."
        } else if appId == app.bundleId + "." + appTeam {
            mode = .exactTeamAppId
        }
    }
}

struct AppIdPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppLibrary.self) private var library
    @Environment(PortalModel.self) private var portal
    let team: String?
    let onPick: (AppIdChoice) -> Void

    @State private var installed: [InstalledApp] = []
    @State private var loading = false
    @State private var loadError: String?
    @State private var search = ""

    private var query: String { search.trimmingCharacters(in: .whitespaces).lowercased() }

    private func matches(_ name: String, _ id: String) -> Bool {
        query.isEmpty || name.lowercased().contains(query) || id.lowercased().contains(query)
    }

    var body: some View {
        NavigationStack {
            List {
                let libraryApps = library.apps.filter { matches($0.name, $0.bundleId) }
                if !libraryApps.isEmpty {
                    Section {
                        ForEach(libraryApps) { app in
                            Button { pick(AppIdChoice(library: app)) } label: {
                                row(app.name, app.bundleId, detail: app.version)
                            }
                        }
                    } header: {
                        Text("In Signer")
                    }
                }

                Section {
                    if loading {
                        HStack { ProgressView(); Text("Reading apps on this \(Device.model)…").foregroundStyle(.secondary) }
                    } else if let loadError {
                        Text(loadError).font(.footnote).foregroundStyle(.red)
                        Button("Try Again") { Task { await load() } }
                    }
                    let own = Bundle.main.bundleIdentifier
                    ForEach(installed.filter { $0.sideloaded && $0.bundleId != own && matches($0.name, $0.bundleId) },
                            id: \.bundleId) { app in
                        let choice = AppIdChoice(installed: app, team: team)
                        Button { pick(choice) } label: {
                            row(app.name, app.bundleId, detail: app.version,
                                warning: choice.warning == nil ? nil : "Another team")
                        }
                    }
                } header: {
                    Text("Sideloaded on This \(Device.model)")
                } footer: {
                    Text("Picking an app signs this IPA with its bundle ID, so it installs over that app as an update and keeps its data.")
                }
            }
            .searchable(text: $search, prompt: "Search apps")
            .navigationTitle("Use an App's ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task { await load() }
        }
    }

    private func load() async {
        guard portal.hasPairingFile, let path = try? PortalModel.pairingFileURL.path else {
            loadError = "Import or create a pairing file to see the apps on this \(Device.model)."
            return
        }
        guard await ConnectionModel.shared.check() else {
            loadError = ConnectionModel.shared.notReadyMessage
            return
        }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            installed = try await listInstalledApps(pairingPath: path)
        } catch {
            loadError = PortalModel.message(for: error) ?? error.localizedDescription
        }
    }

    private func pick(_ choice: AppIdChoice) {
        onPick(choice)
        dismiss()
    }

    private func row(_ name: String, _ id: String, detail: String?, warning: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.primary)
                Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            } else if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
