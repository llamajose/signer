import SwiftUI

struct SourceAppDetailView: View {
    @Environment(SourcesModel.self) private var sources
    @Environment(SignModel.self) private var signer
    @Environment(RefreshModel.self) private var refresher
    @Environment(InstallModel.self) private var installer
    let appID: String

    @State private var showFullDescription = false

    var body: some View {
        if let app = sources.app(withID: appID) {
            content(app)
        } else {
            ContentUnavailableView("App Not Found", systemImage: "questionmark.app",
                                   description: Text("The source no longer lists this app."))
        }
    }

    private func content(_ app: SourceApp) -> some View {
        let installed = sources.libraryApp(for: app)
        return List {
            Section {
                header(app, installed: installed)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            if let latest = app.latest, !latest.supportsThisDevice {
                Section {
                    Label("Version \(latest.version) needs iOS \(latest.minOSVersion ?? "?")\(latest.maxOSVersion.map { "–\($0)" } ?? ""). This \(Device.model) runs \(UIDeviceVersion.current).",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }

            releases(app, installed: installed)

            if !app.automaticOptions.isEmpty || !app.entitlements.isEmpty {
                Section {
                    ForEach(app.automaticOptions, id: \.self) { option in
                        Label(option, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.primary)
                            .symbolRenderingMode(.multicolor)
                    }
                    let other = app.entitlements.filter {
                        $0 != SourceApp.increasedMemory && $0 != SourceApp.extendedVA
                    }
                    if !other.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Also requests").font(.caption).foregroundStyle(.secondary)
                            ForEach(other, id: \.self) { Text($0).font(.caption.monospaced()) }
                        }
                    }
                } header: {
                    Text("Capabilities")
                } footer: {
                    if !app.automaticOptions.isEmpty {
                        Text("Signer turns these on automatically when you get or update this app. They need a paid developer account.")
                    }
                }
            }

            if let description = app.description {
                Section("About") {
                    Text(description)
                        .font(.subheadline)
                        .lineLimit(showFullDescription ? nil : 6)
                    if description.count > 300 {
                        Button(showFullDescription ? "Less" : "More") { showFullDescription.toggle() }
                            .font(.subheadline)
                    }
                }
            }

            if !app.screenshots.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(app.screenshots, id: \.self) { url in
                                AsyncImage(url: url) { image in
                                    image.resizable().scaledToFit()
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: 14).fill(.quaternary).frame(width: 180)
                                }
                                .frame(height: 360)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                } header: {
                    Text("Screenshots")
                }
            }

            Section("Information") {
                if let latest = app.latest {
                    LabeledContent("Version", value: latest.version + (latest.buildVersion.map { " (\($0))" } ?? ""))
                    if let size = latest.size, size > 0 {
                        LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                    if let date = latest.date {
                        LabeledContent("Updated", value: date.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let min = latest.minOSVersion {
                        LabeledContent("Requires", value: "iOS \(min) or later")
                    }
                }
                if let installed {
                    LabeledContent("In library", value: installed.version ?? "—")
                }
                LabeledContent("Bundle ID") {
                    Text(app.bundleIdentifier).textSelection(.enabled)
                }
                LabeledContent("Source", value: app.sourceName)
            }

            if !app.privacy.isEmpty {
                Section("Privacy") {
                    DisclosureGroup("\(app.privacy.count) permission\(app.privacy.count == 1 ? "" : "s")") {
                        ForEach(app.privacy.keys.sorted(), id: \.self) { key in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(SourceApp.privacyName(key)).font(.subheadline.weight(.medium))
                                if let reason = app.privacy[key], !reason.isEmpty {
                                    Text(reason).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                ForEach(app.versions) { version in
                    VersionRow(app: app, version: version, isLatest: version == app.latest)
                }
            } header: {
                Text("Versions")
            } footer: {
                Text("Tap Get on any version to sign that one instead. Downloads continue in the background.")
            }
        }
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.id) { await sources.loadReleases(for: app) }
    }

    // MARK: Releases

    /// Latest and Pre-release side by side, for apps hosted on GitHub.
    @ViewBuilder
    private func releases(_ app: SourceApp, installed: LibraryApp?) -> some View {
        if let repo = sources.githubRepo(for: app) {
            let pair = sources.releases(for: app)
            let updatesFromHere = installed.flatMap { sources.sourceApp(for: $0)?.id } == app.id
            if pair?.prerelease != nil || updatesFromHere {
                Section {
                    if let latest = pair?.latest { ReleaseRow(app: app, build: latest) }
                    if let prerelease = pair?.prerelease { ReleaseRow(app: app, build: prerelease) }
                    if let installed, updatesFromHere {
                        Toggle("Include Pre-releases", isOn: Binding(
                            get: { installed.includePrereleases == true },
                            set: { sources.setIncludePrereleases(installed, $0) }))
                    }
                } header: {
                    Text("Releases")
                } footer: {
                    if let error = sources.github.error(repo) {
                        Text("Couldn't check GitHub for pre-releases. \(error)")
                    } else if installed != nil, updatesFromHere {
                        Text("Pre-releases are early versions and can be broken. With this on, Signer offers them as updates too. When a newer stable version comes out, you get that one.")
                    } else {
                        Text("Pre-releases are early versions and can be broken.")
                    }
                }
            }
        }
    }

    // MARK: Header

    private func header(_ app: SourceApp, installed: LibraryApp?) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                RemoteIcon(url: app.iconURL, size: 88)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.title2.weight(.semibold)).lineLimit(2)
                    if let developer = app.developerName {
                        Text(developer).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let subtitle = app.subtitle {
                        Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 6)
                    action(app, installed: installed)
                }
                Spacer(minLength: 0)
            }
            if let error = sources.downloadErrors[app.id] ?? installed.flatMap({ sources.downloadErrors[$0.id] })
                ?? installed.flatMap({ refresher.errors[$0.id] }) {
                Text(error).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let latest = app.latest, LiveContainer.isInstalled {
                Button {
                    LiveContainer.install(from: latest.downloadURL)
                } label: {
                    Label("Install in LiveContainer", systemImage: "square.stack.3d.up")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .glassCard()
    }

    /// The newer version this page's Update button installs.
    private func update(_ app: SourceApp, for installed: LibraryApp) -> SourceVersion? {
        if sources.sourceApp(for: installed)?.id == app.id { return sources.availableUpdate(for: installed)?.version }
        return app.latest.flatMap { $0.isNewer(than: installed) ? $0 : nil }
    }

    @ViewBuilder
    private func action(_ app: SourceApp, installed: LibraryApp?) -> some View {
        let progressKey = installed.map(\.id) ?? app.id
        if let fraction = sources.downloads[app.id] ?? sources.downloads[progressKey] {
            ProgressView(value: fraction) {
                Text("Downloading… \(Int(fraction * 100))%").font(.caption).foregroundStyle(.secondary)
            }
        } else if let ready = sources.readyJob(forKey: app.id) ?? installed.flatMap({ sources.readyJob(forKey: $0.id) }) {
            Button {
                Task { await sources.process(jobID: ready.id) }
            } label: {
                Text(ready.kind == .get ? "Sign \(ready.version)" : "Install \(ready.version)").foregroundStyle(.white)
            }
            .prominentGlassButton()
            .disabled(signer.isBusy)
        } else if let installed, let progress = refresher.progress[installed.id] {
            ProgressView(value: Double(progress.fraction)) {
                Text(progress.stage + "…").font(.caption).foregroundStyle(.secondary)
            }
        } else if let installed, let latest = update(app, for: installed) {
            // Updates only come from one source; updating from another one switches to it.
            let fromHere = sources.sourceApp(for: installed)?.id == app.id
            VStack(spacing: 6) {
                Button {
                    if !fromHere {
                        sources.setUpdateSource(installed, to: .variant(app.sourceURL, app.name))
                    }
                    Task {
                        if let current = sources.libraryApp(for: app) { await sources.update(current) }
                    }
                } label: {
                    Text(fromHere ? "Update to \(latest.version)" : "Update from This Source (\(latest.version))")
                        .foregroundStyle(.white)
                }
                .prominentGlassButton()
                .disabled(installer.isInstalling(installed))
                if !fromHere {
                    Text(sources.sourceApp(for: installed).map { "Updates now come from \($0.sourceName)." }
                         ?? "Several sources have this app. Updating here makes this its update source.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        } else if installed != nil {
            Label("In your library", systemImage: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.green)
        } else if let latest = app.latest {
            Button {
                Task { await sources.get(app, version: latest) }
            } label: {
                Text("Get").frame(minWidth: 60).foregroundStyle(.white)
            }
            .prominentGlassButton()
        }
    }
}

private struct ReleaseRow: View {
    @Environment(SourcesModel.self) private var sources
    let app: SourceApp
    let build: ReleaseBuild

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(build.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Badge(text: build.prerelease ? "Pre-release" : "Latest", color: build.prerelease ? .orange : .green)
                }
                Text(build.date.formatted(date: .abbreviated, time: .omitted) + " · "
                     + ByteCountFormatter.string(fromByteCount: build.size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Get") { Task { await sources.get(app, version: sources.sourceVersion(build, of: app)) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(sources.isDownloading(app.id))
                .accessibilityLabel("Get \(build.title), \(build.prerelease ? "pre-release" : "latest")")
        }
        .padding(.vertical, 2)
    }
}

private struct VersionRow: View {
    @Environment(SourcesModel.self) private var sources
    @Environment(SignModel.self) private var signer
    let app: SourceApp
    let version: SourceVersion
    let isLatest: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(version.version).font(.subheadline.weight(.semibold))
                if sources.isPrerelease(version) {
                    Badge(text: "Pre-release", color: .orange)
                } else if isLatest {
                    Badge(text: "Latest", color: .green)
                }
                Spacer()
                if let date = version.date {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Get") { Task { await sources.get(app, version: version) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(sources.isDownloading(app.id))
            }
            if let notes = version.notes {
                Text(notes).font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
        }
        .padding(.vertical, 2)
    }
}
