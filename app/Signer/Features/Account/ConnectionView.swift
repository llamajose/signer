import SwiftUI

/// Settings › Connection: pick how Signer reaches this iPhone, set it up, test it.
struct ConnectionView: View {
    @State private var connection = ConnectionModel.shared
    @State private var configURL: URL?
    @State private var configError: String?
    @State private var copied: String?

    var body: some View {
        @Bindable var connection = connection
        Form {
            Section {
                HStack(spacing: 12) {
                    StatusDot(level: connection.reachable == true ? .good : connection.reachable == false ? .bad : .unknown)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusTitle).font(.headline)
                        Text(statusDetail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if connection.checking {
                        ProgressView()
                    } else {
                        Button("Test") { connection.refresh(force: true) }
                            .buttonStyle(.bordered)
                    }
                }
            } footer: {
                Text("Signer installs apps by talking to this \(Device.model)'s own install service at 10.7.0.1. One of the methods below loops that address back to the phone.")
            }

            Section("Method") {
                Picker("Method", selection: $connection.method) {
                    ForEach(ConnectionModel.Method.allCases) { method in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                            Text(method.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(method)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            switch connection.method {
            case .wireGuard: wireGuardSetup
            case .localDevVPN: localDevVPNSetup
            case .proxyApp: proxySetup
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            connection.refresh(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                connection.refresh()
            }
        }
    }

    private var statusTitle: String {
        switch connection.reachable {
        case true?: "Connected"
        case false?: "Not connected"
        case nil: "Checking…"
        }
    }

    private var statusDetail: String {
        if connection.reachable == true { return "This \(Device.model) answered on 10.7.0.1. Installing and refreshing will work." }
        if connection.reachable == false { return connection.notReadyMessage }
        return connection.method.title
    }

    // MARK: WireGuard

    @ViewBuilder private var wireGuardSetup: some View {
        Section {
            step(1, "Get WireGuard", "Free on the App Store.") {
                Link("Open", destination: ConnectionModel.wireGuardAppStore).buttonStyle(.bordered)
            }
            step(2, "Add Signer's tunnel", "Share the config and pick WireGuard. Only needed once.") {
                if let configURL {
                    ShareLink(item: configURL) { Text("Share") }.buttonStyle(.borderedProminent)
                } else {
                    Button("Create") { makeConfig() }.buttonStyle(.borderedProminent)
                }
            }
            step(3, "Turn it on", "In WireGuard, switch on SignerLoopback while on Wi-Fi. Leave Signer open while it installs.") {
                EmptyView()
            }
            if let status = connection.loopback {
                LabeledContent("Loopback server") {
                    Text(status.running ? (status.secondsSincePacket.map { $0 < 180 ? "WireGuard connected" : "Waiting for WireGuard" } ?? "Waiting for WireGuard") : "Stopped")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Set Up WireGuard")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let error = configError ?? connection.loopbackError { Text(error).foregroundStyle(.red) }
                Text("WireGuard can't loop traffic back by itself, so Signer answers it on 127.0.0.1:51820 and sends every packet for 10.7.0.1 straight back to the phone. Turn SideStore's EMProxy off while using this; only one app can answer at a time.")
            }
        }
    }

    private func makeConfig() {
        do {
            configURL = try connection.wireGuardConfigFile()
            configError = nil
        } catch {
            configError = PortalModel.message(for: error) ?? error.localizedDescription
        }
    }

    // MARK: LocalDevVPN

    @ViewBuilder private var localDevVPNSetup: some View {
        Section {
            Text("Open LocalDevVPN and tap Connect. Apple removed it from the App Store in December 2026; if you downloaded it before, you can get it again from your App Store purchases.")
                .font(.subheadline)
            Link(destination: ConnectionModel.localDevVPNAppStore) {
                Label("Open in App Store", systemImage: "arrow.up.forward.app")
            }
        } header: {
            Text("LocalDevVPN")
        } footer: {
            Text("Keep it: turn off Settings › App Store › Offload Unused Apps, or iOS may remove it and you can't download it again.")
        }
    }

    // MARK: Proxy apps

    @ViewBuilder private var proxySetup: some View {
        Section {
            guide("Shadowrocket", steps: "2.2.91 or later. Settings › Other › turn on Include Route 10.7.0.1/32, then disconnect and reconnect.", snippet: nil)
            guide("Egern", steps: "Settings › Virtual Network › Hairpin Addresses › add 10.7.0.1, then reconnect.", snippet: nil)
        } header: {
            Text("Set Up Your Proxy App")
        } footer: {
            Text("These send 10.7.0.1 back to the phone, so you don't need a second VPN. Stash is also reported to work. Turn off LocalDevVPN and WireGuard while using one; iOS runs one VPN at a time.")
        }

        Section {
            Label {
                Text("Apple pulled LocalDevVPN in December 2026 and proxy apps are dropping this feature. Turn off automatic updates (Settings › App Store › App Updates) and read the release notes before updating. If it stops working, switch to WireGuard (built-in): it doesn't depend on any proxy app.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.subheadline)
        }

        Section {
            guide("Quantumult X", steps: "Only before 1.9.1. Add this under [general], then reconnect.", snippet: "reflected_routes = 10.7.0.1/32")
            guide("Surge", steps: "Only before 6.2.0 (iOS), Enhanced Mode on. Install as a module, then reconnect.",
                  snippet: "#!name=Signer Loopback\n[General]\nipv6-vif = disabled\ntun-included-routes = %INSERT% 10.7.0.1/32\n\n[IP Rewrite]\n10.7.0.1 = reflect")
            guide("Loon", steps: "Only before 3.5.4. Same IP Rewrite reflect rule for 10.7.0.1 as a plugin.", snippet: nil)
        } header: {
            Text("Older Versions Only")
        } footer: {
            Text("These apps removed the loopback in December 2026 updates. If yours hasn't updated yet it still works, but App Store apps can't be rolled back once they do.")
        }
    }

    private func guide(_ name: String, steps: String, snippet: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.headline)
            Text(steps).font(.subheadline).foregroundStyle(.secondary)
            if let snippet {
                HStack(alignment: .top) {
                    Text(snippet).font(.caption.monospaced()).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        UIPasteboard.general.string = snippet
                        copied = name
                    } label: {
                        Image(systemName: copied == name ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(8)
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.vertical, 2)
    }

    private func step<Accessory: View>(_ number: Int, _ title: String, _ detail: String,
                                       @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.bold))
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.18), in: Circle())
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            accessory()
        }
    }
}
