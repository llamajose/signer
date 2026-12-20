import SwiftUI

struct DevicesView: View {
    @Environment(DevPortalModel.self) private var portal
    @Environment(PortalModel.self) private var signing
    @State private var search = ""
    @State private var adding = false

    var body: some View {
        TeamIdReader { teamId in
            List {
                let devices = (portal.snapshot?.devices ?? [])
                    .filter { PortalFormat.matches(search, $0.name, $0.udid) }
                Section {
                    ForEach(devices, id: \.udid) { device in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(device.name ?? "Unnamed device").font(.headline)
                                if device.udid == signing.udid { Badge(text: "This \(Device.model)", color: .green) }
                                if let status = device.status, status.lowercased() != "c" && status.lowercased() != "enabled" {
                                    Badge(text: status, color: .orange)
                                }
                            }
                            CopyRow(title: "UDID", value: device.udid)
                            if let id = device.deviceId {
                                CopyRow(title: "Device ID", value: id)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    if devices.isEmpty { Text("No devices").foregroundStyle(.secondary) }
                } footer: {
                    Text("Apple only lets you remove devices once a year, on developer.apple.com, so Signer doesn't offer it.")
                }
            }
            .searchable(text: $search, prompt: "Name or UDID")
            .navigationTitle("Devices")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
            }
            .refreshable { await portal.load(teamId: teamId) }
            .sheet(isPresented: $adding) { AddDeviceSheet(teamId: teamId) }
        }
    }
}

private struct AddDeviceSheet: View {
    @Environment(DevPortalModel.self) private var portal
    @Environment(\.dismiss) private var dismiss
    let teamId: String
    @State private var name = ""
    @State private var udid = ""

    private var valid: Bool {
        !name.trimmed.isEmpty && udid.trimmed.range(of: #"^[0-9A-Fa-f\-]{24,40}$"#, options: .regularExpression) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Llama's iPad)", text: $name)
                    TextField("UDID", text: $udid)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } footer: {
                    Text("Paid accounts can register up to 100 devices of each type per year. Apps you sign afterwards include the new device in their profile.")
                }
                if let error = portal.actionError {
                    Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            .navigationTitle("Register Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if portal.isActing {
                        ProgressView()
                    } else {
                        Button("Add") {
                            Task {
                                if await portal.act(teamId: teamId, {
                                    try await portalAddDevice(teamId: teamId, name: name.trimmed, udid: udid.trimmed)
                                }) { dismiss() }
                            }
                        }
                        .disabled(!valid)
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
