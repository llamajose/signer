import SwiftUI

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account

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

                Section("Status") {
                    StatusRow(title: "Certificate", value: "None", systemImage: "checkmark.seal")
                    StatusRow(title: "Pairing file", value: "Not imported", systemImage: "link")
                    StatusRow(title: "LocalDevVPN", value: "Unknown", systemImage: "network")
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
                Task { await account.logout() }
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
