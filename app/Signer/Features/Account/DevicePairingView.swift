import SwiftUI

/// Settings › Create Pairing File on This iPhone (iOS 27+).
struct DevicePairingView: View {
    @Environment(PortalModel.self) private var portal
    @State private var pairing = DevicePairing.shared
    @State private var network = NetworkStatus.shared

    var body: some View {
        Form {
            Section {
                row(1, "Turn on Developer Mode", "Settings › Privacy & Security › Developer Mode, then restart if asked.")
                row(2, "Stay on Wi-Fi", network.onWiFi ? "You're on Wi-Fi." : "Connect to Wi-Fi first.")
                row(3, "Tap Start below", "Signer shows up as a computer named Signer.")
                row(4, "Pair in Settings", "Settings › Privacy & Security › Developer Mode › scroll down › Pair with Signer. Enter your passcode, then the code Signer shows (it also appears as a notification).")
            } header: {
                Text("How It Works")
            } footer: {
                Text("This makes a RemotePairing file, the kind iOS 26.4 and later accept over a loopback. It replaces the pairing file Signer uses now.")
            }

            Section {
                switch pairing.state {
                case .idle:
                    Button {
                        pairing.start(portal: portal)
                    } label: {
                        Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .disabled(!network.onWiFi)
                case .waiting, .connected:
                    HStack(spacing: 12) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pairing.state == .connected ? "\(Device.model) connected…" : "Waiting for Settings")
                                .font(.headline)
                            Text("Open Settings › Privacy & Security › Developer Mode and tap Pair with Signer. Signer keeps running in the background.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    cancelButton
                case .code(let code):
                    VStack(spacing: 8) {
                        Text("Enter this code in Settings").font(.subheadline).foregroundStyle(.secondary)
                        Text(spaced(code))
                            .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    cancelButton
                case .done(let name):
                    Label("Paired with \(name). Signer is using the new pairing file.", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    if let share = portal.pairingFileForSharing() {
                        ShareLink(item: share) { Label("Share Pairing File", systemImage: "square.and.arrow.up") }
                    }
                    Button("Pair Again") { pairing.cancel() }
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                    Button("Try Again") {
                        pairing.cancel()
                        pairing.start(portal: portal)
                    }
                }
            } footer: {
                if case .done = pairing.state {
                    Text("Share it with StikDebug, LiveContainer or Feather if they need one. Anyone with this file can install apps on this \(Device.model), so keep it private.")
                }
            }
        }
        .navigationTitle("Pair This \(Device.model)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var cancelButton: some View {
        Button("Cancel", role: .destructive) { pairing.cancel() }
    }

    private func spaced(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }

    private func row(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.bold))
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.18), in: Circle())
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
