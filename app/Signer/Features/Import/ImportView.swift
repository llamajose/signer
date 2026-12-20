import PhotosUI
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
                    ImportDropZone { picking = true }
                case .inspecting:
                    ProgressView("Reading IPA…")
                case .ready(let info, let file):
                    SignOptionsForm(info: info, file: file, progress: nil)
                case .signing(let info, let fraction, let stage):
                    SigningProgressView(info: info, fraction: fraction, stage: stage)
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

// MARK: - Idle

private struct ImportDropZone: View {
    @Environment(SignModel.self) private var signer
    @Environment(SourcesModel.self) private var sources
    let choose: () -> Void
    @State private var targeted = false
    @State private var askingLink = false
    @State private var link = ""
    @State private var linkError: String?

    private var linkJobs: [DownloadJob] { sources.queue.jobs.filter { $0.kind == .link } }

    private func startDownload() {
        do {
            try sources.download(link: link)
            link = ""
        } catch {
            linkError = error.localizedDescription
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 14) {
                    Image(systemName: "shippingbox.and.arrow.backward")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.tint)
                        .symbolEffect(.bounce, value: targeted)
                    Text("Import an IPA").font(.title2.weight(.semibold))
                    Text("Customize it, add tweaks, then sign and install it on this \(Device.model).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(action: choose) {
                        Label("Choose from Files", systemImage: "folder")
                            .frame(maxWidth: 260)
                    }
                    .prominentGlassButton()
                    .controlSize(.large)
                    Button {
                        let pasted = UIPasteboard.general.hasURLs ? UIPasteboard.general.url?.absoluteString : nil
                        link = pasted ?? ""
                        askingLink = true
                    } label: {
                        Label("Download from Link", systemImage: "link")
                            .frame(maxWidth: 260)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .padding(.vertical, 28)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                        .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.4))
                }
                .glassCard(padding: 0)
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first(where: { $0.pathExtension.lowercased() == "ipa" }) else { return false }
                    Task { await signer.load(url) }
                    return true
                } isTargeted: { targeted = $0 }

                if !linkJobs.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Downloads").font(.headline)
                        ForEach(linkJobs) { job in
                            HStack(alignment: .top) {
                                DownloadRow(job: job)
                                Button {
                                    sources.queue.remove(job.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(job.state == .downloading ? "Cancel download" : "Remove")
                            }
                        }
                        Text("Keeps downloading if you leave Signer.").font(.caption).foregroundStyle(.secondary)
                    }
                    .glassCard()
                }

                StarterAppsCard()

                VStack(alignment: .leading, spacing: 10) {
                    Tip(icon: "link", text: "Paste a direct .ipa link, or open signer://install?url=… links.")
                    Tip(icon: "square.and.arrow.up", text: "Share an .ipa or an .ipa link to Signer from Safari, Files, AirDrop or any app.")
                    Tip(icon: "puzzlepiece.extension", text: "Add .dylib or .deb tweaks on the next screen.")
                    Tip(icon: "arrow.clockwise", text: "Signed apps keep their settings for one-tap refresh.")
                }
                .glassCard()
            }
            .padding()
        }
        .alert("Download from Link", isPresented: $askingLink) {
            TextField("https://example.com/App.ipa", text: $link)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Download") { startDownload() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paste a direct link to an .ipa file. It downloads in the background, then opens here.")
        }
        .alert("Couldn't Download", isPresented: Binding(
            get: { linkError != nil || sources.linkError != nil },
            set: { if !$0 { linkError = nil; sources.linkError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(linkError ?? sources.linkError ?? "")
        }
    }

    private struct Tip: View {
        let icon: String
        let text: String

        var body: some View {
            Label {
                Text(text).font(.footnote).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: icon).foregroundStyle(.tint)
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

    @State private var custom = Customization()
    @State private var iconImage: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var pickingIconFile = false
    @State private var pickingTweaks = false
    @State private var tweakError: String?
    @State private var browsingRepos = false
    @State private var tweakNotes: [String] = []
    @State private var pickingAppId = false
    /// The app whose ID was picked, and why it may not work.
    @State private var appIdChoice: AppIdChoice?
    @State private var appliedDefaults = false
    @State private var certificates = CertificateStore.shared
    @State private var network = NetworkStatus.shared
    /// Options turned on because the app's own entitlements ask for them.
    @State private var detected: [String] = []

    private var teamId: String? { account.account?.teams.first?.teamId }
    private var isSigning: Bool { progress != nil }

    var body: some View {
        Form {
            Section {
                AppHeader(info: info, customIcon: iconImage, customName: custom.customName.trimmed.nilIfEmpty)
            }

            if let editing = signer.editing {
                Section {
                    Label("Editing \(editing.name)", systemImage: "pencil")
                } footer: {
                    Text("Your saved settings, tweaks and icon are loaded. Re-signing replaces this app in your library and reinstalls it.")
                }
            }

            if signer.pendingSource != nil || !detected.isEmpty {
                Section {
                    if let source = signer.pendingSource {
                        Label("From \(source.sourceName)", systemImage: "tray.full")
                    }
                    if !detected.isEmpty {
                        Label("Detected in the app's entitlements", systemImage: "wand.and.stars")
                    }
                } footer: {
                    let turnedOn = signer.presetTurnedOn + detected
                    if !turnedOn.isEmpty {
                        Text("Turned on automatically: \(turnedOn.joined(separator: ", ")). You can switch them off below.")
                    }
                }
            }

            signingSection
            iconSection
            identitySection
            compatibilitySection
            appearanceSection
            performanceSection
            tweaksSection

            Section {
                NavigationLink {
                    PlistEditorView(edits: $custom.plistEdits)
                } label: {
                    LabeledContent("Info.plist editor") {
                        Text(custom.plistEdits.isEmpty ? "None" : "\(custom.plistEdits.count) change\(custom.plistEdits.count == 1 ? "" : "s")")
                    }
                }
            } header: {
                Text("Advanced")
            }

            signSection
        }
        .disabled(isSigning)
        .onAppear {
            // Runs once per imported IPA (onAppear fires again when coming back
            // from the plist editor).
            guard file != nil, !appliedDefaults else { return }
            appliedDefaults = true
            if let preset = signer.preset {
                custom = preset
                signer.preset = nil
            }
            if let icon = signer.presetIcon {
                iconImage = icon
                signer.presetIcon = nil
            }
            let requested = Set(info.requestedEntitlements)
            if requested.contains(SourceApp.increasedMemory), !custom.increasedMemoryLimit {
                custom.increasedMemoryLimit = true
                detected.append("Increased memory limit")
            }
            if requested.contains(SourceApp.extendedVA), !custom.extendedVirtualAddressing {
                custom.extendedVirtualAddressing = true
                detected.append("Extended virtual addressing")
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    setIcon(image)
                }
            }
        }
        .fileImporter(isPresented: $pickingIconFile, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url), let image = UIImage(data: data) { setIcon(image) }
        }
        .sheet(isPresented: $pickingAppId) {
            AppIdPicker(team: teamId) { use($0) }
        }
        .sheet(isPresented: $browsingRepos) {
            TweakRepoBrowser(bundleId: info.bundleId) { result in
                tweakError = nil
                let existing = Set(custom.tweaks.map(\.name))
                custom.tweaks.append(contentsOf: result.tweaks.filter { !existing.contains($0.name) })
                tweakNotes = result.notes
            }
        }
        .fileImporter(isPresented: $pickingTweaks, allowedContentTypes: TweakFile.types,
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            tweakError = nil
            for url in urls {
                do {
                    custom.tweaks.append(try TweakFile.importing(url))
                } catch {
                    tweakError = "Couldn't add \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: Sections

    private var iconSection: some View {
        Section {
            HStack(spacing: 14) {
                AppIconView(image: iconImage ?? info.iconPng.flatMap { UIImage(data: $0) }, size: 56)
                VStack(alignment: .leading, spacing: 8) {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo")
                    }
                    Button { pickingIconFile = true } label: {
                        Label("Choose from Files", systemImage: "folder")
                    }
                    if iconImage != nil {
                        Button("Use Original Icon", role: .destructive) {
                            iconImage = nil
                            custom.hasCustomIcon = false
                        }
                    }
                }
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Icon")
        } footer: {
            Text("Square images look best. Transparent areas turn black, like every iOS icon.")
        }
    }

    private var signingSection: some View {
        Section {
            Picker("Sign with", selection: $custom.certificateId) {
                Text("Apple ID").tag(String?.none)
                ForEach(certificates.certificates) { cert in
                    Text(cert.name).tag(Optional(cert.id))
                }
            }
            .pickerStyle(.menu)
        } footer: {
            if let cert = certificates.certificate(custom.certificateId) {
                if cert.profiles.isEmpty {
                    Text("This certificate has no profiles yet. Add them on Account → Certificates.").foregroundStyle(.red)
                } else {
                    Text("Signs on this \(Device.model) with \(cert.name) and its \(cert.profiles.count) profile\(cert.profiles.count == 1 ? "" : "s"). Capabilities come from the profile.")
                }
            } else if certificates.certificates.isEmpty {
                Text("To sign with a .p12 and .mobileprovision instead, import them on Account → Certificates.")
            }
        }
    }

    private var identitySection: some View {
        Section {
            LabeledField("Name", text: $custom.customName, placeholder: info.name)
            LabeledField("Name prefix", text: $custom.prefix, placeholder: "e.g. ✦ ")
            LabeledField("Name suffix", text: $custom.suffix, placeholder: "e.g. +")
            LabeledField("Bundle ID", text: $custom.customBundleId, placeholder: info.bundleId, monospaced: true)
            if let suggestion = renamedLibraryApp, appIdChoice == nil {
                Button {
                    use(AppIdChoice(library: suggestion))
                } label: {
                    Label("Update your \(suggestion.name) (\(suggestion.bundleId))", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            Button {
                pickingAppId = true
            } label: {
                Label("Use the ID of an App You Have…", systemImage: "square.on.square")
            }
            LabeledField("Version", text: $custom.customVersion, placeholder: info.version ?? "1.0", keyboard: .decimalPad)
            LabeledField("Build", text: $custom.customBuild, placeholder: "Original", keyboard: .numbersAndPunctuation)
            if custom.certificateId == nil {
                Picker("Bundle ID mode", selection: $custom.bundleIdMode) {
                    ForEach(Customization.BundleIdMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
        } header: {
            Text("Identity")
        } footer: {
            if let choice = appIdChoice, custom.customBundleId.trimmed == choice.bundleId {
                if let warning = choice.warning {
                    Text(warning).foregroundStyle(.orange)
                } else {
                    Text("Signs with \(choice.name)'s ID (\(choice.bundleId)), so it installs over it as an update and keeps its data.")
                }
            } else if custom.certificateId != nil {
                Text("With a certificate the app keeps \(exactPreview), unless its profile is for one specific App ID; then it takes that ID.")
            } else {
            switch custom.bundleIdMode {
            case .addTeamId:
                Text("Leave blank to keep the originals. Signs as \(exactPreview).\(teamSuffix), so it never clashes with other copies; extensions follow the new ID.")
            case .exact:
                Text("Bundle ID and App ID are both \(exactPreview), so it replaces an app installed with that ID (for example one built in Xcode) and keeps its data. Fails if another developer team owns the ID.")
            case .exactTeamAppId:
                Text("The app keeps \(exactPreview) but its App ID is \(exactPreview).\(teamSuffix). Use this to update an app another tool installed this way, keeping its data.")
            }
            }
        }
    }

    /// A library app with this app's name but a different original bundle ID:
    /// probably the same app after its developer changed the ID.
    private var renamedLibraryApp: LibraryApp? {
        guard custom.customBundleId.trimmed.isEmpty else { return nil }
        return library.apps.first {
            $0.name.caseInsensitiveCompare(info.name) == .orderedSame
                && $0.originalBundleId.caseInsensitiveCompare(info.bundleId) != .orderedSame
                && $0.bundleId.caseInsensitiveCompare(info.bundleId) != .orderedSame
        }
    }

    private func use(_ choice: AppIdChoice) {
        custom.customBundleId = choice.bundleId
        if custom.certificateId == nil { custom.bundleIdMode = choice.mode }
        appIdChoice = choice
    }

    private var exactPreview: String {
        custom.customBundleId.trimmed.nilIfEmpty ?? info.bundleId
    }

    private var teamSuffix: String { teamId ?? "TEAMID" }

    private var compatibilitySection: some View {
        Section {
            if info.extensionCount > 0 {
                Picker("App extensions", selection: $custom.extensionMode) {
                    ForEach(Customization.ExtensionMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
            if !otherExtensions.isEmpty && custom.extensionMode != .remove {
                NavigationLink {
                    ExtensionPicker(extensions: otherExtensions, custom: $custom)
                } label: {
                    LabeledContent("Choose extensions") {
                        Text("\(otherExtensions.filter(custom.keeps).count) of \(otherExtensions.count) kept")
                    }
                }
            }
            if hasWatchApp && custom.extensionMode != .remove {
                Toggle("Remove Watch app", isOn: $custom.removeWatch)
            }
            Toggle("No App Groups or iCloud", isOn: $custom.stripGroups)
            Toggle("Show in Files app", isOn: $custom.fileSharing)
            Toggle("Allow all devices", isOn: $custom.allowAllDevices)
            LabeledField("Minimum iOS", text: $custom.minimumOS, placeholder: info.minimumOs ?? "—", keyboard: .decimalPad)
        } header: {
            Text("Compatibility")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if info.extensionCount > 0 {
                    Text(extensionFooter)
                }
                Text("No App Groups or iCloud signs without them: fixes apps that fail over those, and saves a free account's App Groups; features that share data between the app and its widgets stop working. Show in Files exposes the app's Documents folder. Allow all devices removes iPhone/iPad-only and hardware requirements (the \"required device capabilities\" list). Lowering the minimum iOS only helps if the app doesn't really need newer APIs.")
            }
        }
    }

    private var extensionFooter: String {
        let count = "\(info.extensionCount) extension\(info.extensionCount == 1 ? "" : "s") (widgets, share sheets, Watch app)."
        switch custom.extensionMode {
        case .keep:
            return count + " Each gets its own App ID, so everything works; free accounts get 10 App IDs a week."
        case .keepSharedAppId:
            return count + " Kept, but signed with the main app's App ID, so no extra App IDs are used. Extensions that need their own entitlements (some widgets, notification or share extensions) may not work."
        case .remove:
            return count + " Removed. The app itself still works; its widgets and extensions won't."
        }
    }

    private var otherExtensions: [ExtensionInfo] { info.extensions.filter { $0.kind != "Watch app" } }
    private var hasWatchApp: Bool { info.extensions.contains { $0.kind == "Watch app" } }

    private var appearanceSection: some View {
        Section {
            Toggle("All orientations", isOn: $custom.allOrientations)
            Picker("Appearance", selection: $custom.appearanceMode) {
                Text("System").tag("")
                Text("Always Light").tag("Light")
                Text("Always Dark").tag("Dark")
            }
            Toggle("Classic look (no Liquid Glass)", isOn: $custom.classicLook)
        } header: {
            Text("Appearance")
        } footer: {
            Text("All orientations lets portrait-only apps rotate and removes the iPad full-screen lock. Classic look keeps the pre-iOS 26 design for apps that look broken with Liquid Glass.")
        }
    }

    private var performanceSection: some View {
        Section {
            Toggle("120 Hz ProMotion", isOn: $custom.promotion)
            Toggle("Game Mode", isOn: $custom.gameMode)
            Toggle("Increased memory limit", isOn: $custom.increasedMemoryLimit)
            Toggle("Extended virtual addressing", isOn: $custom.extendedVirtualAddressing)
        } header: {
            Text("Performance")
        } footer: {
            Text("Increased memory and extended virtual addressing help emulators and big games. Both need a paid developer account.")
        }
    }

    private var tweaksSection: some View {
        Section {
            ForEach(custom.tweaks) { tweak in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tweak.name).lineLimit(1)
                    Text(tweak.kind).font(.caption).foregroundStyle(.secondary)
                }
            }
            .onDelete { custom.tweaks.remove(atOffsets: $0) }
            Button { pickingTweaks = true } label: {
                Label("Add Tweak", systemImage: "plus.circle")
            }
            Button { browsingRepos = true } label: {
                Label("Browse Repos", systemImage: "shippingbox")
            }
        } header: {
            Text("Tweaks")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let tweakError { Text(tweakError).foregroundStyle(.red) }
                ForEach(tweakNotes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").foregroundStyle(.orange)
                }
                Text(".dylib, .deb, .framework or .zip. CydiaSubstrate is replaced with the bundled ElleKit. Objective-C hooks work without a jailbreak; tweaks that patch C functions usually need JIT. App Store apps must be decrypted first.")
            }
        }
    }

    private var signSection: some View {
        Section {
            if let (fraction, stage) = progress {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(fraction))
                    Text(stage + "…").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                Button(signButtonTitle) { sign() }
                    .frame(maxWidth: .infinity)
                    .fontWeight(.semibold)
                    .disabled(teamId == nil && custom.certificateId == nil)
                if let file, LiveContainer.isInstalled, signer.editing == nil {
                    ShareLink(item: file) {
                        Label("Open in LiveContainer Instead", systemImage: "square.stack.3d.up")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        } footer: {
            if teamId == nil && custom.certificateId == nil {
                Text("Sign in to your Apple ID on the Settings tab first.")
            } else if !portal.hasPairingFile {
                Text("Import a pairing file on the Settings tab to install straight to this \(Device.model).")
            } else if !portal.vpnConnected {
                Text(ConnectionModel.shared.notReadyMessage)
            } else if custom.changedCount > 0 {
                Text("\(custom.changedCount) customization\(custom.changedCount == 1 ? "" : "s") will be applied.")
            }
        }
    }

    private var signButtonTitle: String {
        let verb = signer.editing == nil ? "Sign" : "Re-sign"
        guard portal.hasPairingFile else { return verb }
        return network.onWiFi ? "\(verb) & Install" : verb
    }

    // MARK: Actions

    private func setIcon(_ image: UIImage) {
        iconImage = image
        custom.hasCustomIcon = true
    }

    private func sign() {
        guard let file else { return }
        var certificate: CertificateSigning?
        if let certId = custom.certificateId {
            guard let signing = certificates.signing(for: certId) else { return }
            certificate = signing
        } else if teamId == nil {
            return
        }
        let icons = iconImage.map(IconRenderer.images(from:)) ?? []
        let options = custom.signOptions(icons: icons, deviceUdid: portal.udid, deviceName: portal.deviceName,
                                         certificate: certificate)
        let saved = custom
        Task {
            await signer.sign(
                info: info, file: file, teamId: teamId ?? "", options: options,
                customization: saved, portal: portal, library: library)
            // Without Wi-Fi the install has to wait until Cellular Data is off.
            if case .done(let app) = signer.state, portal.hasPairingFile, NetworkStatus.shared.onWiFi {
                let installed = await installer.install(app, library: library, portal: portal)
                // LiveContainer signs the apps it runs: give it the certificate right away.
                if installed, LiveContainer.isLiveContainer(app) {
                    try? await LiveContainer.sendCertificate(for: app, account: account, portal: portal)
                }
            }
        }
    }
}

/// Label on the left, text field on the right.
private struct LabeledField: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    var monospaced = false
    var keyboard: UIKeyboardType = .default

    init(_ title: String, text: Binding<String>, placeholder: String, monospaced: Bool = false,
         keyboard: UIKeyboardType = .default) {
        self.title = title
        self._text = text
        self.placeholder = placeholder
        self.monospaced = monospaced
        self.keyboard = keyboard
    }

    var body: some View {
        LabeledContent(title) {
            TextField(placeholder, text: $text)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
        }
    }
}

/// Raw Info.plist key editor.
private struct PlistEditorView: View {
    @Binding var edits: [PlistEditDraft]

    var body: some View {
        Form {
            ForEach($edits) { $edit in
                Section {
                    TextField("Key, e.g. UIStatusBarHidden", text: $edit.key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Picker("Type", selection: $edit.kind) {
                        ForEach(PlistEditDraft.Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    switch edit.kind {
                    case .text:
                        TextField("Value", text: $edit.text)
                    case .number:
                        TextField("Number", text: $edit.text).keyboardType(.numbersAndPunctuation)
                    case .boolean:
                        Toggle("Value", isOn: $edit.flag)
                    case .remove:
                        Text("The key is removed from Info.plist.").foregroundStyle(.secondary)
                    }
                } footer: {
                    if !edit.key.trimmed.isEmpty && edit.edit == nil {
                        Text("Enter a valid number.").foregroundStyle(.red)
                    }
                }
            }
            .onDelete { edits.remove(atOffsets: $0) }

            Section {
                Button {
                    edits.append(PlistEditDraft())
                } label: {
                    Label("Add Key", systemImage: "plus.circle")
                }
            } footer: {
                Text("Changes apply to the main app's Info.plist after the other options. Swipe a key to delete it.")
            }
        }
        .navigationTitle("Info.plist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
    }
}

private struct AppHeader: View {
    let info: IpaInfo
    var customIcon: UIImage? = nil
    var customName: String? = nil

    var body: some View {
        HStack(spacing: 14) {
            AppIconView(image: customIcon ?? info.iconPng.flatMap { UIImage(data: $0) }, size: 60)
            VStack(alignment: .leading, spacing: 2) {
                Text(customName ?? info.name).font(.headline)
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
    @Environment(InstallModel.self) private var installer
    @Environment(AppLibrary.self) private var library
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @State private var certError: String?
    let app: LibraryApp

    var body: some View {
        Form {
            if LiveContainer.isLiveContainer(app) {
                Section {
                    Button("Send Certificate to LiveContainer", systemImage: "key.fill") {
                        Task {
                            do { try await LiveContainer.sendCertificate(for: app, account: account, portal: portal) }
                            catch { certError = PortalModel.message(for: error) ?? error.localizedDescription }
                        }
                    }
                    .disabled(!app.installed)
                } footer: {
                    if let certError {
                        Text(certError).foregroundStyle(.red)
                    } else {
                        Text(app.installed
                             ? "LiveContainer needs your signing certificate to run the apps you add. This opens LiveContainer and saves it in its settings."
                             : "Install LiveContainer first, then send it your signing certificate.")
                    }
                }
            }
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

            if !signer.lastWarnings.isEmpty {
                Section {
                    ForEach(signer.lastWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            }

            InstallSection(app: app)
                .keepAwakeWhileInstalling(installer.progress[app.id] != nil)

            Section {
                ShareLink(item: library.signedIPAURL(for: app)) {
                    Label("Share Signed IPA", systemImage: "square.and.arrow.up")
                }
                if LiveContainer.isInstalled {
                    ShareLink(item: library.folder(for: app).appendingPathComponent("original.ipa")) {
                        Label("Open in LiveContainer", systemImage: "square.stack.3d.up")
                    }
                }
            } footer: {
                if LiveContainer.isInstalled {
                    Text("Open in LiveContainer: pick LiveContainer in the share sheet to run this app there without using an app slot.")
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
    @Environment(RefreshModel.self) private var refresher
    @Environment(AccountModel.self) private var account
    let app: LibraryApp

    private var current: LibraryApp { library.apps.first { $0.id == app.id } ?? app }
    @State private var network = NetworkStatus.shared

    var body: some View {
        Section {
            if let progress = refresher.progress[app.id] {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(progress.fraction))
                    Text("Re-signing: " + progress.stage + "…").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if let progress = installer.progress[app.id] {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(progress.fraction))
                    Text(progress.stage + "…").font(.footnote).foregroundStyle(.secondary)
                    if !network.onWiFi, !network.cellularDataOn, progress.stage == "Uploading" {
                        Label("Uploading started. You can turn Cellular Data back on.",
                              systemImage: "antenna.radiowaves.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                .padding(.vertical, 4)
            } else if current.installed {
                Label("Installed on this \(Device.model)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Reinstall") { install() }
            } else {
                Button { install() } label: {
                    Label("Install", systemImage: "arrow.down.app")
                }
                .disabled(!portal.hasPairingFile)
            }
            if let fix = mismatchFix, refresher.progress[app.id] == nil, installer.progress[app.id] == nil {
                Button {
                    applyFix(fix)
                } label: {
                    Label("Match the installed app and re-sign", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            if portal.hasPairingFile, !network.onWiFi, installer.progress[app.id] == nil {
                CellularInstallHelp()
            }
        } footer: {
            if let fix = mismatchFix, installer.errors[app.id] != nil {
                Text("A copy of this app is already installed with the App ID \(fix.installedAppId), and iOS only updates an app signed with the same App ID. Re-signing with \"\(fix.mode.title)\" matches it and keeps the installed app's data.")
            } else if let error = refresher.errors[app.id] {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if let error = installer.errors[app.id] {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if !portal.hasPairingFile {
                Text("Import a pairing file on the Settings tab to install on this \(Device.model).")
            }
        }
    }

    private func install() {
        Task { await installer.install(current, library: library, portal: portal) }
    }

    struct MismatchFix {
        let installedAppId: String
        let mode: Customization.BundleIdMode
    }

    /// iOS refused the install because an app with this bundle ID is installed
    /// with a different App ID. If that App ID is one Signer can sign with,
    /// offer to re-sign with it.
    private var mismatchFix: MismatchFix? {
        guard let error = installer.errors[app.id], error.contains("MismatchedApplicationIdentifierEntitlement"),
              let team = account.account?.teams.first?.teamId,
              let range = error.range(of: "installed application's application-identifier string (") else { return nil }
        let rest = error[range.upperBound...]
        guard let end = rest.firstIndex(of: ")") else { return nil }
        let installed = String(rest[..<end]) // TEAMID.<app id>
        guard installed.hasPrefix(team + ".") else { return nil } // another team: can't match
        let appId = String(installed.dropFirst(team.count + 1))
        let bundleId = current.bundleId
        let mode: Customization.BundleIdMode
        if appId == bundleId {
            mode = .exact
        } else if appId == bundleId + "." + team {
            mode = .exactTeamAppId
        } else {
            return nil
        }
        let saved = current.customization ?? Customization(legacy: current.options)
        guard saved.bundleIdMode != mode else { return nil }
        return MismatchFix(installedAppId: appId, mode: mode)
    }

    private func applyFix(_ fix: MismatchFix) {
        var custom = current.customization ?? Customization(legacy: current.options)
        // Keep the bundle ID the app has now.
        if custom.customBundleId.trimmed.isEmpty, current.bundleId != current.originalBundleId {
            custom.customBundleId = current.bundleId
        }
        custom.bundleIdMode = fix.mode
        library.update(app.id) { $0.customization = custom }
        installer.clearError(current)
        Task {
            if let updated = library.apps.first(where: { $0.id == app.id }) {
                await refresher.refresh(updated)
            }
        }
    }
}

extension InstallSection {
    /// Keeps the phone from locking mid-install (big apps take a while).
    func keepAwakeWhileInstalling(_ installing: Bool) -> some View {
        onChange(of: installing, initial: true) { _, busy in
            UIApplication.shared.isIdleTimerDisabled = busy
        }
    }
}

// MARK: - Signing progress

/// Full-screen progress while signing, so it's always visible (the options form
/// used to be disabled during signing, which also blocked scrolling to the bar).
private struct SigningProgressView: View {
    let info: IpaInfo
    let fraction: Float
    let stage: String

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            AppIconView(image: info.iconPng.flatMap { UIImage(data: $0) }, size: 96)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            VStack(spacing: 4) {
                Text("Signing \(info.name)").font(.title2.weight(.semibold))
                Text(info.bundleId).font(.footnote).foregroundStyle(.secondary)
            }
            VStack(spacing: 8) {
                ProgressView(value: Double(fraction))
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                HStack {
                    Text(stage + "…")
                    Spacer()
                    Text("\(Int((fraction * 100).rounded()))%").monospacedDigit()
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .glassCard()
            .padding(.horizontal)
            .animation(.easeInOut(duration: 0.25), value: fraction)
            Label("Keep Signer open until it finishes. The screen stays awake meanwhile.",
                  systemImage: "info.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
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

/// Turn individual extensions on or off.
private struct ExtensionPicker: View {
    let extensions: [ExtensionInfo]
    @Binding var custom: Customization

    var body: some View {
        Form {
            Section {
                ForEach(extensions, id: \.path) { ext in
                    Toggle(isOn: Binding(get: { custom.keeps(ext) }, set: { custom.setKeeps(ext, $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ext.name)
                            Text([ext.kind, ext.bundleId].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            } footer: {
                Text("Turned-off extensions are deleted before signing. Each kept one needs its own App ID unless \"Keep, use main App ID\" is picked.")
            }
            Section {
                Button("Keep All") { for ext in extensions { custom.setKeeps(ext, true) } }
                Button("Remove All") { for ext in extensions { custom.setKeeps(ext, false) } }
            }
        }
        .navigationTitle("Extensions")
        .navigationBarTitleDisplayMode(.inline)
    }
}
