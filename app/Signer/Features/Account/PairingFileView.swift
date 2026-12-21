import SwiftUI
import UniformTypeIdentifiers

/// Settings › Pairing File: import, create, share and test this device's pairing file.
struct PairingFileView: View {
    @Environment(PortalModel.self) private var portal
    @State private var importing = false
    @State private var apps: [PairingApps.Found]?
    @State private var loadingApps = false
    @State private var appsError: String?
    @State private var sendState: [String: SendState] = [:]

    enum SendState: Equatable {
        case sending, sent, failed(String)
    }

    var body: some View {
        List {
            Section {
                LabeledContent {
                    HStack(spacing: 6) {
                        Text(Self.summary(portal)).foregroundStyle(.secondary)
                        StatusDot(level: Self.level(portal))
                    }
                } label: {
                    Text("Status")
                }
                if let kind = portal.pairingKind {
                    LabeledContent("Type", value: kind.label)
                }
                if let udid = portal.udid {
                    LabeledContent("UDID") {
                        Text(udid).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if let device = portal.device {
                    LabeledContent("Reached", value: [device.name, device.iosVersion.map { "iOS \($0)" }]
                        .compactMap { $0 }.joined(separator: " · "))
                    LabeledContent("Via", value: device.transport)
                }
            } footer: {
                if let error = portal.lastError ?? portal.connectionError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            if portal.hasPairingFile {
                Section {
                    Button {
                        Task { await portal.testConnection() }
                    } label: {
                        HStack {
                            Label("Test Connection", systemImage: "bolt.horizontal")
                            Spacer()
                            if portal.isTestingConnection { ProgressView() }
                        }
                    }
                    .disabled(portal.isTestingConnection)
                } footer: {
                    if !portal.vpnConnected {
                        Text("Turn on your connection first (Connection, on the Settings tab).")
                    }
                }
            }

            if portal.hasPairingFile {
                sendSection
            }

            Section {
                Button {
                    importing = true
                } label: {
                    Label(portal.hasPairingFile ? "Replace Pairing File" : "Import Pairing File",
                          systemImage: "square.and.arrow.down")
                }
                if DevicePairing.supported {
                    NavigationLink {
                        DevicePairingView()
                    } label: {
                        Label("Create on This \(Device.model)", systemImage: "iphone.radiowaves.left.and.right")
                    }
                }
                if let share = portal.pairingFileForSharing() {
                    ShareLink(item: share) {
                        Label("Share Pairing File", systemImage: "square.and.arrow.up")
                    }
                }
            } footer: {
                Text("Anyone with this file can install apps on this \(Device.model), so keep it private.")
            }

            howToGetOne
        }
        .navigationTitle("Pairing File")
        .task(id: portal.hasPairingFile && portal.vpnConnected) { await loadApps() }
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.types) { result in
            if case .success(let url) = result { portal.importPairingFile(from: url) }
        }
    }

    // MARK: How to get one

    private var howToGetOne: some View {
        Section {
            if DevicePairing.supported {
                help("iphone.radiowaves.left.and.right", "On this \(Device.model) (iOS 27+)",
                     "Tap Create on This \(Device.model) above. No computer needed.")
            }
            help("laptopcomputer", "From iloader (computer)",
                 "1. Install iloader on a Mac, Windows or Linux computer and plug in your \(Device.model).\n2. In iloader, open Manage Pairing File.\n3. Choose Advanced: Export Pairing File and save it.\n4. AirDrop it to your \(Device.model), or put it in Files.\n5. Tap Import Pairing File above.")
            help("ant", "From StikDebug or another app",
                 "Export or share the pairing file from that app, then tap Import Pairing File above.")
            Link(destination: URL(string: "https://github.com/nab138/iloader/releases/latest")!) {
                Label("Get iloader", systemImage: "arrow.down.circle")
            }
        } header: {
            Text("How to Get One")
        }
    }

    private func help(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(.tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Send to apps

    private var sendSection: some View {
        Section {
            if let apps {
                if apps.isEmpty {
                    Text("None of the apps that use one are installed.").foregroundStyle(.secondary)
                }
                ForEach(apps) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            if case .failed(let error) = sendState[app.bundleId] {
                                Text(error).font(.caption).foregroundStyle(.red)
                            } else {
                                Text(app.bundleId).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        switch sendState[app.bundleId] {
                        case .sending: ProgressView()
                        case .sent: Label("Sent", systemImage: "checkmark").foregroundStyle(.green).labelStyle(.titleAndIcon)
                        default:
                            Button("Send") { send(app) }.buttonStyle(.bordered)
                        }
                    }
                    if app.target.shareFallback, let share = portal.pairingFileForSharing() {
                        ShareLink(item: share) {
                            Label("Open in \(app.name)", systemImage: "square.and.arrow.up")
                                .font(.subheadline)
                        }
                    }
                }
            } else if loadingApps {
                HStack(spacing: 10) { ProgressView(); Text("Looking for apps…").foregroundStyle(.secondary) }
            } else if let appsError {
                Text(appsError).font(.footnote).foregroundStyle(.secondary)
            } else if !portal.vpnConnected {
                Text("Turn on your connection to see which apps can use this file.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Send to Apps")
        } footer: {
            if portal.pairingKind == .remotePairing {
                Text("This is a RemotePairing (JIT) file. SideStore needs a regular pairing file, like iloader's or one created here.")
            } else {
                Text("Copies this pairing file into SideStore, StikDebug and other apps that need one. Signer also does this when it installs one of them. Then force-quit the app and open it again. If SideStore still asks for a pairing file, use Open in SideStore and pick SideStore in the share sheet.")
            }
        }
    }

    private func loadApps() async {
        guard portal.hasPairingFile, portal.vpnConnected, !loadingApps else { return }
        loadingApps = true
        defer { loadingApps = false }
        do {
            apps = try await PairingApps.installed()
            appsError = nil
        } catch {
            appsError = PortalModel.message(for: error) ?? "Couldn't read the installed apps."
        }
    }

    private func send(_ app: PairingApps.Found) {
        sendState[app.bundleId] = .sending
        Task {
            do {
                try await PairingApps.send(to: app.bundleId, app.target)
                sendState[app.bundleId] = .sent
            } catch {
                sendState[app.bundleId] = .failed(PortalModel.message(for: error) ?? "Couldn't send it.")
            }
        }
    }

    static func level(_ portal: PortalModel) -> StatusLevel {
        guard portal.pairingKind != nil else { return .unknown }
        if portal.connectionError != nil { return .bad }
        return portal.udid == nil ? .warning : .good
    }

    static func summary(_ portal: PortalModel) -> String {
        guard let kind = portal.pairingKind else { return "None" }
        if let udid = portal.udid { return "…" + udid.suffix(6) }
        return kind == .remotePairing ? "Test to read UDID" : "Imported"
    }

    static let types: [UTType] = {
        var types: [UTType] = [.propertyList, .xml, .data]
        if let pairing = UTType(filenameExtension: "mobiledevicepairing") { types.insert(pairing, at: 0) }
        return types
    }()
}
