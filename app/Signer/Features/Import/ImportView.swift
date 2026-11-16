import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    @Environment(SignModel.self) private var signer
    @State private var picking = false

    static let ipaType = UTType(filenameExtension: "ipa") ?? .data

    var body: some View {
        NavigationStack {
            Group {
                switch signer.state {
                case .idle:
                    ContentUnavailableView {
                        Label("Import an IPA", systemImage: "square.and.arrow.down")
                    } description: {
                        Text("Pick an IPA from Files, or share one to Signer from any app.")
                    } actions: {
                        Button("Choose IPA") { picking = true }
                            .buttonStyle(.borderedProminent)
                    }
                case .inspecting:
                    ProgressView("Reading IPA…")
                case .ready(let info, let file):
                    SignOptionsForm(info: info, file: file, progress: nil)
                case .signing(let info, let fraction, let stage):
                    SignOptionsForm(info: info, file: nil, progress: (fraction, stage))
                case .done(let app):
                    SignedResultView(app: app)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Couldn't Sign", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message).textSelection(.enabled)
                    } actions: {
                        Button("Start Over") { signer.reset() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Import")
            .toolbar {
                if case .ready = signer.state {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { signer.reset() }
                    }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [Self.ipaType]) { result in
                if case .success(let url) = result {
                    Task { await signer.load(url) }
                }
            }
        }
    }
}

// MARK: - Options + progress

private struct SignOptionsForm: View {
    @Environment(SignModel.self) private var signer
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @Environment(AppLibrary.self) private var library
    @Environment(InstallModel.self) private var installer

    let info: IpaInfo
    let file: URL?
    let progress: (Float, String)?

    @State private var customBundleId = ""
    @State private var customName = ""
    @State private var removeExtensions = false
    @State private var increasedMemory = false

    private var teamId: String? { account.account?.teams.first?.teamId }
    private var isSigning: Bool { progress != nil }

    var body: some View {
        Form {
            Section {
                AppHeader(info: info)
            }

            Section {
                TextField(info.bundleId, text: $customBundleId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField(info.name, text: $customName)
            } header: {
                Text("Bundle ID and name")
            } footer: {
                Text("Leave blank to keep the originals. Your team ID is added to the bundle ID automatically.")
            }

            Section {
                if info.extensionCount > 0 {
                    Toggle("Remove extensions", isOn: $removeExtensions)
                }
                Toggle("Increased memory limit", isOn: $increasedMemory)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if info.extensionCount > 0 {
                        Text("This app has \(info.extensionCount) extension\(info.extensionCount == 1 ? "" : "s") (widgets, share sheets, Watch app). Each one uses an extra App ID; free accounts get 10 per week.")
                    }
                    Text("Increased memory limit helps emulators and games. Needs a paid developer account.")
                }
            }

            Section {
                if let (fraction, stage) = progress {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: Double(fraction))
                        Text(stage + "…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    Button(portal.hasPairingFile ? "Sign & Install" : "Sign") { sign() }
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                        .disabled(teamId == nil)
                }
            } footer: {
                if teamId == nil {
                    Text("Sign in on the Account tab first.")
                } else if !portal.hasPairingFile {
                    Text("Import a pairing file on the Account tab to install straight to this iPhone.")
                } else if !portal.vpnConnected {
                    Text("Connect LocalDevVPN before installing.")
                }
            }
        }
        .disabled(isSigning)
    }

    private func sign() {
        guard let teamId, let file else { return }
        let options = SignOptions(
            customBundleId: customBundleId.trimmed.nilIfEmpty,
            customName: customName.trimmed.nilIfEmpty,
            removeExtensions: removeExtensions,
            increasedMemoryLimit: increasedMemory,
            deviceUdid: portal.udid,
            deviceName: portal.deviceName)
        Task {
            await signer.sign(
                info: info, file: file, teamId: teamId, options: options,
                portal: portal, library: library)
            if case .done(let app) = signer.state, portal.hasPairingFile {
                await installer.install(app, library: library, portal: portal)
            }
        }
    }
}

private struct AppHeader: View {
    let info: IpaInfo

    var body: some View {
        HStack(spacing: 14) {
            AppIconView(image: info.iconPng.flatMap { UIImage(data: $0) }, size: 60)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.name).font(.headline)
                Text(info.bundleId).font(.caption).foregroundStyle(.secondary)
                Text([info.version.map { "v\($0)" },
                      ByteCountFormatter.string(fromByteCount: Int64(info.sizeBytes), countStyle: .file),
                      info.minimumOs.map { "iOS \($0)+" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Result

private struct SignedResultView: View {
    @Environment(SignModel.self) private var signer
    @Environment(AppLibrary.self) private var library
    @Environment(AppModel.self) private var model
    let app: LibraryApp

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    AppIconView(image: library.iconURL(for: app).flatMap { UIImage(contentsOfFile: $0.path) }, size: 60)
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Signed", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.subheadline.weight(.semibold))
                        Text(app.name).font(.headline)
                        Text(app.bundleId).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                LabeledContent("Expires", value: app.expiresAt.formatted(date: .abbreviated, time: .omitted))
            }

            InstallSection(app: app)

            Section {
                ShareLink(item: library.signedIPAURL(for: app)) {
                    Label("Share Signed IPA", systemImage: "square.and.arrow.up")
                }
            }

            Section {
                Button("Sign Another") { signer.reset() }
                Button("View in Apps") {
                    signer.reset()
                    model.selectedTab = .apps
                }
            }
        }
    }
}

/// Install button + progress + errors for one library app. Used on the
/// result screen; the Apps list has its own compact version.
struct InstallSection: View {
    @Environment(AppLibrary.self) private var library
    @Environment(PortalModel.self) private var portal
    @Environment(InstallModel.self) private var installer
    let app: LibraryApp

    private var current: LibraryApp { library.apps.first { $0.id == app.id } ?? app }

    var body: some View {
        Section {
            if let progress = installer.progress[app.id] {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(progress.fraction))
                    Text(progress.stage + "…").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if current.installed {
                Label("Installed on this iPhone", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Reinstall") { install() }
            } else {
                Button { install() } label: {
                    Label("Install", systemImage: "arrow.down.app")
                }
                .disabled(!portal.hasPairingFile)
            }
        } footer: {
            if let error = installer.errors[app.id] {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if !portal.hasPairingFile {
                Text("Import a pairing file on the Account tab to install on this iPhone.")
            }
        }
    }

    private func install() {
        Task { await installer.install(current, library: library, portal: portal) }
    }
}

// MARK: - Shared bits

struct AppIconView: View {
    let image: UIImage?
    var size: CGFloat = 48

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.2)
                    .foregroundStyle(.secondary)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
