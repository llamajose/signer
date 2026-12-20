import SwiftUI
import UniformTypeIdentifiers

/// Settings › Pairing File: import, create, share and test this device's pairing file.
struct PairingFileView: View {
    @Environment(PortalModel.self) private var portal
    @State private var importing = false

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
                Text("Use iloader's pairing file, the RemotePairing (JIT) file from StikDebug or Madeira, or create one here. Anyone with it can install apps on this \(Device.model), so keep it private.")
            }
        }
        .navigationTitle("Pairing File")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.types) { result in
            if case .success(let url) = result { portal.importPairingFile(from: url) }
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
