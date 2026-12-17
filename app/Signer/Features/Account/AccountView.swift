import SwiftUI

import UniformTypeIdentifiers

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @State private var importingPairing = false

    private var teamId: String? { account.account?.teams.first?.teamId }

    var body: some View {
        NavigationStack {
            List {
                if let info = account.account {
                    SignedInSection(info: info)
                } else {
                    SignInSection()
                }

                Section {
                    NavigationLink {
                        AnisetteSettingsView()
                    } label: {
                        LabeledContent {
                            Text(account.anisette.name(for: account.anisetteURL))
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Anisette server", systemImage: "server.rack")
                        }
                    }
                } footer: {
                    Text("Generates the device data Apple requires for sign-in.")
                }

                Section {
                    CertificateRow(teamId: teamId)
                    CertificateStatusRow(teamId: teamId)
                    Button {
                        importingPairing = true
                    } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(pairingValue).foregroundStyle(.secondary)
                                StatusDot(level: pairingLevel)
                            }
                        } label: {
                            Label("Pairing file", systemImage: "link")
                        }
                    }
                    .tint(.primary)
                    if DevicePairing.supported {
                        NavigationLink {
                            DevicePairingView()
                        } label: {
                            Label("Create Pairing File on This iPhone", systemImage: "iphone.radiowaves.left.and.right")
                        }
                    }
                    if let share = portal.pairingFileForSharing() {
                        ShareLink(item: share) {
                            Label("Share Pairing File", systemImage: "square.and.arrow.up")
                        }
                    }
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
                        DevPortalView()
                    } label: {
                        Label("Developer Portal", systemImage: "list.bullet.rectangle.portrait")
                    }
                    .disabled(account.account == nil)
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
                        ExportSigningView()
                    } label: {
                        Label("Export p12 + Profile", systemImage: "archivebox")
                    }
                    .disabled(account.account == nil)
                    NavigationLink {
                        ConnectionView()
                    } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(portal.vpnConnected ? "Connected" : "Not connected").foregroundStyle(.secondary)
                                StatusDot(level: portal.vpnConnected ? .good : .unknown)
                            }
                        } label: {
                            Label("Connection", systemImage: "network")
                        }
                    }
                    if portal.hasPairingFile {
                        Button {
                            Task { await portal.testConnection() }
                        } label: {
                            LabeledContent {
                                if portal.isTestingConnection {
                                    ProgressView()
                                } else if let device = portal.device {
                                    Text(device.transport).foregroundStyle(.green)
                                }
                            } label: {
                                Label("Test Connection", systemImage: "bolt.horizontal")
                            }
                        }
                        .disabled(portal.isTestingConnection)
                    }
                } header: {
                    Text("Signing")
                } footer: {
                    if let error = portal.lastError ?? portal.connectionError {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    } else if let device = portal.device {
                        Text("Reached \(device.name ?? "this iPhone")\(device.iosVersion.map { " (iOS \($0))" } ?? "") via \(device.transport).")
                    } else {
                        Text("Use iloader's pairing file, the RemotePairing (JIT) file from StikDebug/Madeira, or create one on this iPhone. Set up a Connection to install apps.")
                    }
                }

                AutoRefreshSection()

                Section {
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
            .fileImporter(
                isPresented: $importingPairing,
                allowedContentTypes: Self.pairingTypes
            ) { result in
                if case .success(let url) = result { portal.importPairingFile(from: url) }
            }
            .onAppear { portal.refreshVPN() }
            .task {
                // Keep the VPN status fresh while this screen is open.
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
}

extension AccountView {
    var pairingLevel: StatusLevel {
        guard portal.pairingKind != nil else { return .unknown }
        if portal.connectionError != nil { return .bad }
        return portal.udid == nil ? .warning : .good
    }

    var pairingValue: String {
        guard let kind = portal.pairingKind else { return "Import" }
        if let udid = portal.udid { return "…" + udid.suffix(6) }
        return kind == .remotePairing ? "JIT · test to read UDID" : "Imported"
    }

    static let pairingTypes: [UTType] = {
        var types: [UTType] = [.propertyList, .xml, .data]
        if let pairing = UTType(filenameExtension: "mobiledevicepairing") { types.insert(pairing, at: 0) }
        return types
    }()

    static func usageText(_ usage: AppIdUsage) -> String {
        if let max = usage.maxQuantity, let available = usage.availableQuantity {
            return "\(available) of \(max) left this week"
        }
        return "\(usage.registered) registered"
    }
}

/// Apple's answer about the certificate (OCSP): valid, revoked, expired, gone.
private struct CertificateStatusRow: View {
    @State private var checker = CertificateChecker.shared
    let teamId: String?

    var body: some View {
        Button {
            Task { await checker.check(teamId: teamId) }
        } label: {
            LabeledContent {
                if checker.isChecking {
                    ProgressView()
                } else if let status = checker.status {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(CertificateChecker.title(status.state))
                            .foregroundStyle(CertificateChecker.color(status.state))
                        if let checked = checker.lastChecked {
                            Text("Checked " + checked.formatted(.relative(presentation: .named)))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(teamId == nil ? "Sign in first" : "Check").foregroundStyle(.secondary)
                }
            } label: {
                Label("Certificate status", systemImage: "checkmark.shield")
            }
        }
        .tint(.primary)
        .disabled(teamId == nil || checker.isChecking)
        .task(id: teamId) { await checker.checkIfStale(teamId: teamId) }
    }
}

private struct CertificateRow: View {
    @Environment(PortalModel.self) private var portal
    let teamId: String?

    private var certificate: PortalModel.StoredCertificate? {
        guard let cert = portal.certificate, cert.teamId == teamId else { return nil }
        return cert
    }

    var body: some View {
        Button {
            guard let teamId else { return }
            Task { await portal.setUpCertificate(teamId: teamId) }
        } label: {
            LabeledContent {
                if portal.working == .certificate {
                    ProgressView()
                } else if let certificate {
                    HStack(spacing: 6) {
                        Text(certificate.expiresAt < .now
                             ? "Expired"
                             : "Until " + certificate.expiresAt.formatted(date: .abbreviated, time: .omitted))
                            .foregroundStyle(.secondary)
                        StatusDot(level: level(certificate.expiresAt))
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
        .disabled(teamId == nil || portal.isWorking)
    }

    private func level(_ expires: Date) -> StatusLevel {
        let days = expires.timeIntervalSinceNow / 86_400
        return days < 0 ? .bad : days < 7 ? .warning : .good
    }
}

private struct AutoRefreshSection: View {
    @State private var background = BackgroundRefresh.isEnabled
    @Environment(SourcesModel.self) private var sources

    var body: some View {
        @Bindable var sources = sources
        Section {
            Toggle(isOn: $background) {
                Label("Background refresh", systemImage: "clock.arrow.circlepath")
            }
            Toggle(isOn: $sources.autoUpdateWiFiOnly) {
                Label("Auto-update on Wi-Fi only", systemImage: "wifi")
            }
            .onChange(of: background) { _, on in
                BackgroundRefresh.isEnabled = on
                if on { Notifier.requestPermission() }
            }
        } header: {
            Text("Auto-Refresh")
        } footer: {
            Text("iOS runs background refresh when it decides to (often overnight while charging), refreshing apps that expire within 3 days and installing updates for apps set to Update Automatically (touch and hold an app on the Apps tab). Updates that can't finish there (no connection, very big apps) send a \"ready to install\" notification. For a dependable schedule, add Signer's **Refresh Apps** action to a daily Shortcuts automation (Shortcuts > Automation > Time of Day). Either way your connection has to be on (LocalDevVPN or a proxy app; the WireGuard loopback only works while Signer is running), and if Apple asks for 2FA you'll need to open Signer.")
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
                Text("Your password is stored only in this device's Keychain and sent only to Apple. A secondary Apple ID is recommended.")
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

// MARK: - Signed in

private struct SignedInSection: View {
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @Environment(DevPortalModel.self) private var devPortal
    let info: AccountInfo

    private var displayName: String {
        let name = [info.firstName, info.lastName].compactMap { $0 }.joined(separator: " ")
        return name.isEmpty ? info.email : name
    }

    var body: some View {
        Section("Apple ID") {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text(displayName).font(.headline)
                    Text(info.email).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section("Teams") {
            if info.teams.isEmpty {
                Text("No developer teams on this account")
                    .foregroundStyle(.secondary)
            }
            ForEach(info.teams, id: \.teamId) { team in
                VStack(alignment: .leading, spacing: 2) {
                    Text(team.name ?? "Unnamed team")
                    Text([team.teamId, team.kind].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                }
            }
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
