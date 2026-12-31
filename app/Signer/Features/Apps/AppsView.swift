import SwiftUI

struct AppsView: View {
    @Environment(AppLibrary.self) private var library
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @Environment(InstallModel.self) private var installer
    @Environment(RefreshModel.self) private var refresher
    @Environment(SourcesModel.self) private var sources
    @Environment(SignModel.self) private var signer
    @State private var network = NetworkStatus.shared
    @State private var stikDebugMissing = false

    private var isReady: Bool {
        account.account != nil && portal.hasPairingFile && portal.udid != nil && portal.vpnConnected
    }

    var body: some View {
        NavigationStack {
            List {
                if !isReady {
                    Section {
                        SetupChecklist()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if CertificateChecker.shared.needsAttention {
                    Section {
                        CertificateWarningCard()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if library.apps.isEmpty {
                    Section {
                        EmptyLibrary()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        SummaryCard()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                    Section {
                        ForEach(library.apps) { app in
                            AppRow(app: app)
                                .swipeActions {
                                    Button("Remove", systemImage: "trash", role: .destructive) {
                                        library.remove(app)
                                    }
                                    Button(app.installed ? "Reinstall" : "Install", systemImage: "arrow.down.app") {
                                        install(app)
                                    }
                                    .tint(.blue)
                                    .disabled(busy(app))
                                }
                                .swipeActions(edge: .leading) {
                                    Button("Refresh", systemImage: "arrow.clockwise") { refresh(app) }
                                        .tint(.green)
                                        .disabled(busy(app))
                                    Button("Edit", systemImage: "slider.horizontal.3") { edit(app) }
                                        .tint(.orange)
                                        .disabled(busy(app) || signer.isBusy)
                                    if sources.pendingUpdate(for: app) != nil {
                                        Button("Update", systemImage: "arrow.down.circle") { update(app) }
                                            .tint(.indigo)
                                            .disabled(busy(app))
                                    }
                                }
                                .contextMenu {
                                    Button("Launch with JIT", systemImage: "bolt.fill") { launchWithJIT(app) }
                                    if !sources.offers(for: app).isEmpty || app.link != nil {
                                        UpdateSourceMenu(app: app)
                                    }
                                    if sources.sourceApp(for: app) != nil || sources.updatesFromLink(app) {
                                        Toggle(isOn: Binding(
                                            get: { app.autoUpdate == true },
                                            set: { on in library.update(app.id) { $0.autoUpdate = on } }
                                        )) {
                                            Label("Update Automatically", systemImage: "arrow.triangle.2.circlepath")
                                        }
                                    }
                                    if let source = sources.sourceApp(for: app), sources.githubRepo(for: source) != nil {
                                        Toggle(isOn: Binding(
                                            get: { app.includePrereleases == true },
                                            set: { sources.setIncludePrereleases(app, $0) }
                                        )) {
                                            Label("Include Pre-releases", systemImage: "flask")
                                        }
                                    }
                                    Button("Edit & Re-sign", systemImage: "slider.horizontal.3") { edit(app) }
                                        .disabled(busy(app) || signer.isBusy)
                                    if let update = sources.pendingUpdate(for: app) {
                                        Button(update.label == "New Build" ? "Update to New Build" : "Update to \(update.label)",
                                               systemImage: "arrow.down.circle") {
                                            self.update(app)
                                        }
                                        .disabled(busy(app))
                                    }
                                    Button("Refresh", systemImage: "arrow.clockwise") { refresh(app) }
                                        .disabled(busy(app))
                                    Button(app.installed ? "Reinstall" : "Install", systemImage: "arrow.down.app") {
                                        install(app)
                                    }
                                    .disabled(busy(app))
                                    ShareLink(item: library.signedIPAURL(for: app)) {
                                        Label("Share Signed IPA", systemImage: "square.and.arrow.up")
                                    }
                                    if LiveContainer.isLiveContainer(app) {
                                        Button("Send Certificate to LiveContainer", systemImage: "key.fill") {
                                            Task { try? await LiveContainer.sendCertificate(for: app, account: account, portal: portal) }
                                        }
                                    } else if LiveContainer.isInstalled {
                                        ShareLink(item: library.folder(for: app).appendingPathComponent("original.ipa")) {
                                            Label("Open in LiveContainer", systemImage: "square.stack.3d.up")
                                        }
                                    }
                                    Button("Remove", systemImage: "trash", role: .destructive) {
                                        library.remove(app)
                                    }
                                }
                        }
                    } footer: {
                        Text("Swipe right to refresh or edit, left to reinstall or remove. Touch and hold for more.")
                    }
                    if !network.onWiFi, portal.hasPairingFile {
                        Section {
                            CellularInstallHelp()
                        } footer: {
                            Text("Refreshing re-signs, then installs. Without Wi-Fi the install step fails until Cellular Data is off; then tap Install on the app.")
                        }
                    }
                }
            }
            .listSectionSpacing(14)
            .navigationTitle("Apps")
            .safeAreaInset(edge: .bottom) {
                if let summary = refresher.lastSummary, !refresher.isRefreshingAll {
                    Text(summary)
                        .font(.footnote)
                        .glassCard(cornerRadius: 16, padding: 12)
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                        .onTapGesture { refresher.dismissSummary() }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: refresher.lastSummary)
            .alert("StikDebug isn't installed", isPresented: $stikDebugMissing) {
                Button("Get StikDebug") { sources.showStikDebug() }
                Button("OK", role: .cancel) {}
            } message: {
                Text("Signer enables JIT through StikDebug. Install it, import your pairing file in it once, then try again.")
            }
            .onAppear { portal.refreshVPN() }
            .task(id: account.account?.teams.first?.teamId) {
                await CertificateChecker.shared.checkIfStale(teamId: account.account?.teams.first?.teamId)
            }
            .task {
                await sources.refreshAll(force: false)
                sources.startAutoUpdates()
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    portal.refreshVPN()
                }
            }
        }
    }

    private func install(_ app: LibraryApp) {
        Task { await refresher.install(app) }
    }

    private func refresh(_ app: LibraryApp) {
        Task { await refresher.refresh(app) }
    }

    private func launchWithJIT(_ app: LibraryApp) {
        Task {
            if await JITLauncher.launch(app) == .stikDebugMissing { stikDebugMissing = true }
        }
    }

    private func edit(_ app: LibraryApp) {
        model.selectedTab = .import
        Task { await signer.loadForEdit(app, library: library) }
    }

    private func update(_ app: LibraryApp) {
        Task { await sources.update(app) }
    }

    private func busy(_ app: LibraryApp) -> Bool {
        installer.isInstalling(app) || refresher.isRefreshing(app) || sources.isUpdating(app)
    }
}

// MARK: - Setup checklist

private struct SetupChecklist: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Get set up").font(.headline)
            Step(done: account.account != nil, title: "Sign in with your Apple ID",
                 detail: account.isSigningIn ? "Signing in…" : nil, action: "Sign In") {
                model.selectedTab = .account
            }
            Step(done: portal.hasPairingFile && portal.udid != nil, title: "Import a pairing file",
                 detail: portal.hasPairingFile && portal.udid == nil ? "Tap Test Connection to finish" : "From iloader or StikDebug, or create one",
                 action: "Import") {
                model.selectedTab = .account
            }
            Step(done: portal.vpnConnected, title: ConnectionModel.shared.setupStep.title,
                 detail: ConnectionModel.shared.setupStep.detail, action: "Set Up") {
                model.selectedTab = .account
            }
        }
        .glassCard()
    }

    static let localDevVPN = URL(string: "https://apps.apple.com/app/id6755608044")!

    private struct Step: View {
        let done: Bool
        let title: String
        var detail: String?
        let action: String?
        var link: URL? = nil
        let perform: () -> Void

        var body: some View {
            HStack(spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(done ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).strikethrough(done, color: .secondary).foregroundStyle(done ? .secondary : .primary)
                    if let detail, !done {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !done {
                    if let action {
                        Button(action, action: perform).buttonStyle(.bordered).controlSize(.small)
                    } else if let link {
                        Link("Get App", destination: link).buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
        }
    }
}

// MARK: - Summary + empty state

private struct SummaryCard: View {
    @Environment(AppLibrary.self) private var library
    @Environment(RefreshModel.self) private var refresher

    private var next: LibraryApp? { library.apps.min { $0.expiresAt < $1.expiresAt } }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(library.apps.count) app\(library.apps.count == 1 ? "" : "s")")
                    .font(.title2.weight(.semibold))
                if let next {
                    Text(next.daysLeft < 1
                         ? "\(next.name) has expired"
                         : "\(next.name) expires next, in \(next.daysLeft) day\(next.daysLeft == 1 ? "" : "s")")
                        .font(.footnote)
                        .foregroundStyle(next.daysLeft <= 3 ? .orange : .secondary)
                }
            }
            Spacer()
            if refresher.isRefreshingAll {
                ProgressView()
            } else {
                Button {
                    Notifier.requestPermission()
                    Task { _ = await refresher.refreshAll(withinDays: nil) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise").fontWeight(.semibold)
                        Text("Refresh All")
                    }
                    .foregroundStyle(.white)
                }
                .prominentGlassButton()
            }
        }
        .glassCard()
    }
}

private struct EmptyLibrary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.dashed.inset.filled")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("No apps yet").font(.title3.weight(.semibold))
            Text("Sign an IPA and it shows up here with its days left, ready to refresh.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Import an IPA") { model.selectedTab = .import }
                .prominentGlassButton()
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .glassCard()
    }
}

// MARK: - Row

private struct AppRow: View {
    @Environment(AppLibrary.self) private var library
    @Environment(InstallModel.self) private var installer
    @Environment(RefreshModel.self) private var refresher
    @Environment(SourcesModel.self) private var sources
    let app: LibraryApp

    private var activity: (Float, String)? {
        if sources.isDownloading(app.id), let fraction = sources.downloadFraction(app.id) {
            return (Float(fraction), "Downloading update")
        }
        if let p = refresher.progress[app.id] { return (p.fraction, "Refreshing: " + p.stage) }
        if let p = installer.progress[app.id] { return (p.fraction, p.stage) }
        return nil
    }

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(image: library.iconURL(for: app).flatMap { UIImage(contentsOfFile: $0.path) }, size: 52)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.name).font(.headline).lineLimit(1)
                    if let version = app.version {
                        Text(version).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let update = sources.pendingUpdate(for: app) {
                        Badge(text: update.label == "New Build" ? "New Build" : "Update \(update.label)",
                              color: .accentColor)
                            .lineLimit(1)
                            .layoutPriority(1)
                    } else if sources.needsUpdateSourceChoice(app) {
                        Badge(text: "Pick Update Source", color: .orange)
                    }
                }
                Text(app.bundleId).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let (fraction, stage) = activity {
                    ProgressView(value: Double(fraction)) {
                        Text(stage + "…").font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 6) {
                        DaysLeftPill(days: app.daysLeft)
                        if app.installed {
                            HStack(spacing: 3) {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Installed")
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        } else {
                            Text("Not installed").font(.caption2).foregroundStyle(.orange)
                        }
                        if app.autoUpdate == true {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption2)
                                .foregroundStyle(.tint)
                                .accessibilityLabel("Updates automatically")
                        }
                        if !(app.customization?.tweaks.isEmpty ?? true) {
                            Image(systemName: "puzzlepiece.extension.fill")
                                .font(.caption2)
                                .foregroundStyle(.tint)
                                .accessibilityLabel("Has tweaks")
                        }
                    }
                    if let error = refresher.errors[app.id] ?? installer.errors[app.id] ?? sources.downloadErrors[app.id] {
                        Text(error).font(.caption2).foregroundStyle(.red).lineLimit(3)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct DaysLeftPill: View {
    let days: Int

    private var color: Color {
        switch days {
        case ..<1: .red
        case 1...3: .orange
        default: .green
        }
    }

    private var text: String {
        switch days {
        case ..<1: "Expired"
        case 1: "1 day left"
        case 2...60: "\(days) days left"
        default: "\(days / 30) months left"
        }
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}

/// Picks the one source an app gets updates from.
private struct UpdateSourceMenu: View {
    @Environment(SourcesModel.self) private var sources
    let app: LibraryApp

    var body: some View {
        let choice = app.updateChoice ?? .automatic
        Menu {
            Picker("Update From", selection: Binding(
                get: { choice },
                set: { sources.setUpdateSource(app, to: $0) }
            )) {
                Text(automaticTitle).tag(LibraryApp.UpdateChoice.automatic)
                ForEach(groups, id: \.url) { group in
                    if group.apps.count == 1, let offer = group.apps.first {
                        Text("\(offer.sourceName) · \(offer.latest?.version ?? "?")")
                            .tag(LibraryApp.UpdateChoice.source(group.url))
                    } else {
                        // One source with several apps under this bundle ID: list them by name.
                        Section(group.apps.first?.sourceName ?? "Source") {
                            ForEach(group.apps) { offer in
                                Text("\(offer.name) · \(offer.latest?.version ?? "?")")
                                    .tag(LibraryApp.UpdateChoice.variant(group.url, offer.name))
                            }
                        }
                    }
                }
                if let link = app.link {
                    Text("This Link · \(link.url.host() ?? "link")").tag(LibraryApp.UpdateChoice.link)
                }
                Text("Don't Update").tag(LibraryApp.UpdateChoice.never)
            }
        } label: {
            Label("Update From: " + currentTitle, systemImage: "tray.full")
        }
    }

    /// Offers grouped by source, in source order.
    private var groups: [(url: URL, apps: [SourceApp])] {
        var order: [URL] = []
        var byURL: [URL: [SourceApp]] = [:]
        for offer in sources.offers(for: app) {
            if byURL[offer.sourceURL] == nil { order.append(offer.sourceURL) }
            byURL[offer.sourceURL, default: []].append(offer)
        }
        return order.map { ($0, byURL[$0] ?? []) }
    }

    private var automaticTitle: String {
        var auto = app
        auto.updateChoice = nil
        if let resolved = sources.sourceApp(for: auto) { return "Automatic (\(resolved.sourceName))" }
        if sources.updatesFromLink(auto) { return "Automatic (Link)" }
        return sources.offers(for: auto).isEmpty ? "Automatic (none)" : "Automatic (pick a source)"
    }

    private var currentTitle: String {
        switch app.updateChoice ?? .automatic {
        case .never: return "None"
        case .link: return "Link"
        case .variant(let url, let name):
            let sourceName = sources.offers(for: app).first { $0.sourceURL == url }?.sourceName
            return sourceName.map { "\(name) (\($0))" } ?? "Removed Source"
        case .source(let url):
            return sources.offers(for: app).first { $0.sourceURL == url }?.sourceName ?? "Removed Source"
        case .automatic:
            if let source = sources.sourceApp(for: app) { return source.sourceName }
            return sources.updatesFromLink(app) ? "Link" : "Pick a Source"
        }
    }
}
