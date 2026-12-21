import SwiftUI

/// The Settings tab: Apple ID, this device, signing, apps, advanced, about.
struct AccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal

    private var teamId: String? { account.account?.teams.first?.teamId }

    var body: some View {
        NavigationStack {
            List {
                if let info = account.account {
                    Section {
                        NavigationLink {
                            AppleIDView(info: info)
                        } label: {
                            AppleIDCard(info: info)
                        }
                    }
                } else {
                    SignInSection()
                }

                deviceSection
                Section {
                    NavigationLink {
                        AppearanceView()
                    } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(AppAppearance.shared.mode.title).foregroundStyle(.secondary)
                                Circle().fill(Color.theme).frame(width: 12, height: 12)
                            }
                        } label: {
                            Label("Appearance", systemImage: "paintpalette")
                        }
                    }
                }
                signingSection
                AppsSection()
                advancedSection
                aboutSection
            }
            .navigationTitle("Settings")
            .onAppear { portal.refreshVPN() }
            .task {
                // Keep the connection status fresh while this screen is open.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    portal.refreshVPN()
                }
            }
            .task(id: teamId) {
                if let teamId { await portal.refreshUsage(teamId: teamId) }
            }
        }
    }

    // MARK: Sections

    private var deviceSection: some View {
        Section {
            NavigationLink {
                ConnectionView()
            } label: {
                LabeledContent {
                    status(portal.vpnConnected ? "Connected" : "Off", portal.vpnConnected ? .good : .unknown)
                } label: {
                    Label("Connection", systemImage: "network")
                }
            }
            NavigationLink {
                PairingFileView()
            } label: {
                LabeledContent {
                    status(PairingFileView.summary(portal), PairingFileView.level(portal))
                } label: {
                    Label("Pairing File", systemImage: "link")
                }
            }
        } header: {
            Text("This \(Device.model)")
        } footer: {
            if let error = portal.connectionError {
                Text(error).foregroundStyle(.red)
            } else {
                Text("Both are needed to install apps.")
            }
        }
    }

    private var signingSection: some View {
        Section("Signing") {
            CertificateRow(teamId: teamId)
            if let usage = portal.appIdUsage {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent {
                        Text(Self.usageText(usage)).foregroundStyle(.secondary)
                    } label: {
                        Label("App IDs", systemImage: "number")
                    }
                    if let max = usage.maxQuantity, max > 0, let left = usage.availableQuantity {
                        ProgressView(value: Double(Int64(max) - left), total: Double(max))
                            .tint(left <= 2 ? .orange : .accentColor)
                    }
                }
            }
            NavigationLink {
                P12CertificatesView()
            } label: {
                LabeledContent {
                    let count = CertificateStore.shared.certificates.count
                    Text(count == 0 ? "None" : "\(count)").foregroundStyle(.secondary)
                } label: {
                    Label("Certificates (.p12)", systemImage: "key.horizontal")
                }
            }
            NavigationLink {
                DevPortalView()
            } label: {
                Label("Developer Portal", systemImage: "list.bullet.rectangle.portrait")
            }
            .disabled(account.account == nil)
        }
    }

    private var advancedSection: some View {
        Section("Advanced") {
            NavigationLink {
                AnisetteSettingsView()
            } label: {
                LabeledContent {
                    Text(account.anisette.name(for: account.anisetteURL)).foregroundStyle(.secondary)
                } label: {
                    Label("Anisette Server", systemImage: "server.rack")
                }
            }
            NavigationLink {
                ExportSigningView()
            } label: {
                Label("Export p12 + Profile", systemImage: "archivebox")
            }
            .disabled(account.account == nil)
        }
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent {
                Text(Self.appVersion).foregroundStyle(.secondary)
            } label: {
                Label("Version", systemImage: "info.circle")
            }
            LabeledContent {
                switch model.coreState {
                case .starting: Text("Starting…").foregroundStyle(.secondary)
                case .ready(let version): Text(version).foregroundStyle(.secondary)
                case .failed(let message): Text(message).foregroundStyle(.red)
                }
            } label: {
                Label("Core", systemImage: "cpu")
            }
            NavigationLink {
                ReportProblemView()
            } label: {
                Label("Report a Problem", systemImage: "ladybug")
            }
            Link(destination: URL(string: "https://github.com/llamajose/signer")!) {
                Label("Source Code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            LabeledContent {
                Text("MIT").foregroundStyle(.secondary)
            } label: {
                Label("License", systemImage: "doc.text")
            }
        }
    }

    private func status(_ text: String, _ level: StatusLevel) -> some View {
        HStack(spacing: 6) {
            Text(text).foregroundStyle(.secondary)
            StatusDot(level: level)
        }
    }

    static func usageText(_ usage: AppIdUsage) -> String {
        if let max = usage.maxQuantity, let available = usage.availableQuantity {
            return "\(available) of \(max) left this week"
        }
        return "\(usage.registered) registered"
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

/// "iPhone" or "iPad", for text that names this device. Read from the
/// hardware model so it works off the main actor too.
enum Device {
    static let model: String = {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        return machine.hasPrefix("iPad") || simulated.hasPrefix("iPad") ? "iPad" : "iPhone"
    }()
}

// MARK: - Apple ID

private struct AppleIDCard: View {
    let info: AccountInfo

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppleIDView.displayName(info)).font(.headline)
                Text(info.email).font(.subheadline).foregroundStyle(.secondary)
                if let team = info.teams.first {
                    Text([team.name, team.kind].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AppleIDView: View {
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @Environment(DevPortalModel.self) private var devPortal
    @Environment(\.dismiss) private var dismiss
    let info: AccountInfo

    static func displayName(_ info: AccountInfo) -> String {
        let name = [info.firstName, info.lastName].compactMap { $0 }.joined(separator: " ")
        return name.isEmpty ? info.email : name
    }

    var body: some View {
        List {
            Section {
                AppleIDCard(info: info)
            }
            Section("Teams") {
                if info.teams.isEmpty {
                    Text("No developer teams on this account").foregroundStyle(.secondary)
                }
                ForEach(info.teams, id: \.teamId) { team in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(team.name ?? "Unnamed team")
                        Text([team.teamId, team.kind].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            Section {
                Button("Sign Out", role: .destructive) {
                    Task {
                        await account.logout()
                        portal.signedOut()
                        CertificateChecker.shared.signedOut()
                        devPortal.signedOut()
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Signing

/// The Apple ID certificate: when it expires and what Apple says about it.
/// Tap to create one, or to check it again.
private struct CertificateRow: View {
    @Environment(PortalModel.self) private var portal
    @State private var checker = CertificateChecker.shared
    let teamId: String?

    private var certificate: PortalModel.StoredCertificate? {
        guard let cert = portal.certificate, cert.teamId == teamId else { return nil }
        return cert
    }

    var body: some View {
        Button {
            guard let teamId else { return }
            Task {
                if certificate == nil {
                    await portal.setUpCertificate(teamId: teamId)
                }
                await checker.check(teamId: teamId)
            }
        } label: {
            LabeledContent {
                if portal.working == .certificate || checker.isChecking {
                    ProgressView()
                } else if let certificate {
                    HStack(spacing: 6) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(statusText(certificate)).foregroundStyle(.secondary)
                            if let checked = checker.lastChecked {
                                Text("Checked " + checked.formatted(.relative(presentation: .named)))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        StatusDot(level: level(certificate))
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(teamId == nil ? "Sign in first" : "Set Up").foregroundStyle(.secondary)
                        StatusDot(level: .unknown)
                    }
                }
            } label: {
                Label("Certificate", systemImage: "checkmark.seal")
            }
        }
        .tint(.primary)
        .disabled(teamId == nil || portal.isWorking || checker.isChecking)
        .task(id: teamId) { await checker.checkIfStale(teamId: teamId) }
    }

    private func statusText(_ certificate: PortalModel.StoredCertificate) -> String {
        if let state = checker.status?.state, state != .valid, state != .unknown {
            return CertificateChecker.title(state)
        }
        if certificate.expiresAt < .now { return "Expired" }
        return "Until " + certificate.expiresAt.formatted(date: .abbreviated, time: .omitted)
    }

    private func level(_ certificate: PortalModel.StoredCertificate) -> StatusLevel {
        switch checker.status?.state {
        case .revoked, .expired: return .bad
        case .missing: return .warning
        default: break
        }
        let days = certificate.expiresAt.timeIntervalSinceNow / 86_400
        return days < 0 ? .bad : days < 7 ? .warning : .good
    }
}

// MARK: - Apps

private struct AppsSection: View {
    @State private var background = BackgroundRefresh.isEnabled
    @Environment(SourcesModel.self) private var sources

    var body: some View {
        @Bindable var sources = sources
        Section {
            Toggle(isOn: $background) {
                Label("Background Refresh", systemImage: "clock.arrow.circlepath")
            }
            .onChange(of: background) { _, on in
                BackgroundRefresh.isEnabled = on
                if on { Notifier.requestPermission() }
            }
            Toggle(isOn: $sources.autoUpdateWiFiOnly) {
                Label("Auto-Update on Wi-Fi Only", systemImage: "wifi")
            }
            NavigationLink {
                StorageView()
            } label: {
                LabeledContent {
                    if let usage = StorageModel.shared.usage {
                        Text(StorageModel.format(usage.total)).foregroundStyle(.secondary)
                    }
                } label: {
                    Label("Storage", systemImage: "internaldrive")
                }
            }
        } header: {
            Text("Apps")
        } footer: {
            Text("iOS runs background refresh when it chooses, usually overnight while charging: apps expiring within 3 days are refreshed and automatic updates installed. For a set time, add Signer's **Refresh Apps** action to a Shortcuts automation. Your connection has to be on either way.")
        }
    }
}

// MARK: - Signed out

private struct SignInSection: View {
    @Environment(AccountModel.self) private var account
    @State private var email = ""
    @State private var password = ""
    @FocusState private var focus: Field?

    private enum Field { case email, password }

    private var canSubmit: Bool {
        !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty && !account.isSigningIn
    }

    var body: some View {
        Section {
            TextField("Apple ID email", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .email)
                .submitLabel(.next)
                .onSubmit { focus = .password }
            SecureField("Password", text: $password)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit(submit)
            Button(action: submit) {
                HStack {
                    Text(account.isSigningIn ? "Signing in…" : "Sign In")
                    Spacer()
                    if account.isSigningIn { ProgressView() }
                }
            }
            .disabled(!canSubmit)
        } header: {
            Text("Apple ID")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let error = account.lastError {
                    Text(error)
                        .foregroundStyle(.red)
                        .lineLimit(6)
                        .textSelection(.enabled)
                }
                Text("Your password stays in this \(Device.model)'s Keychain and is only sent to Apple. A secondary Apple ID is recommended.")
            }
        }
        .disabled(account.isSigningIn)
        .onAppear {
            if email.isEmpty, let saved = account.savedEmail { email = saved }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        focus = nil
        Task { await account.login(email: email, password: password) }
    }
}
