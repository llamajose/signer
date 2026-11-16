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
                            Text(URL(string: account.anisetteURL)?.host() ?? account.anisetteURL)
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
                    Button {
                        importingPairing = true
                    } label: {
                        LabeledContent {
                            Text(portal.udid.map { "…" + $0.suffix(6) } ?? "Import")
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Pairing file", systemImage: "link")
                        }
                    }
                    .tint(.primary)
                    if let usage = portal.appIdUsage {
                        LabeledContent {
                            Text(Self.usageText(usage)).foregroundStyle(.secondary)
                        } label: {
                            Label("App IDs", systemImage: "number")
                        }
                    }
                    NavigationLink {
                        ExportSigningView()
                    } label: {
                        Label("Export p12 + Profile", systemImage: "archivebox")
                    }
                    .disabled(account.account == nil)
                    LabeledContent {
                        Text("Unknown").foregroundStyle(.secondary)
                    } label: {
                        Label("LocalDevVPN", systemImage: "network")
                    }
                } header: {
                    Text("Signing")
                } footer: {
                    if let error = portal.lastError {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    } else {
                        Text("The pairing file comes from iloader or idevice_pair on a computer. It identifies this device to Apple and is used later to install apps.")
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
            .task(id: teamId) {
                if let teamId { await portal.refreshUsage(teamId: teamId) }
            }
            .background {
                Color.clear.sheet(isPresented: Binding(
                    get: { portal.revokeCandidates != nil },
                    set: { presented in if !presented { portal.answerRevoke([]) } }
                )) {
                    if let candidates = portal.revokeCandidates {
                        RevokeCertificatesSheet(certificates: candidates) { portal.answerRevoke($0) }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { account.pendingPrompt != nil },
                set: { presented in if !presented { account.answerPrompt(.cancel) } }
            )) {
                if let prompt = account.pendingPrompt {
                    TwoFactorSheet(prompt: prompt) { account.answerPrompt($0) }
                }
            }
        }
    }
}

extension AccountView {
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
                    Text(certificate.expiresAt < .now
                         ? "Expired"
                         : "Until " + certificate.expiresAt.formatted(date: .abbreviated, time: .omitted))
                        .foregroundStyle(certificate.expiresAt < .now ? .red : .secondary)
                } else {
                    Text(teamId == nil ? "Sign in first" : "Set Up").foregroundStyle(.secondary)
                }
            } label: {
                Label("Certificate", systemImage: "checkmark.seal")
            }
        }
        .tint(.primary)
        .disabled(teamId == nil || portal.isWorking)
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
