import Foundation
import Network
import Observation
import SwiftUI

/// Whether the phone is on Wi-Fi. Installing goes through LocalDevVPN's
/// loopback tunnel, which iOS won't route while cellular data is the active
/// connection, so installs need Wi-Fi or the cellular workaround below.
@MainActor
@Observable
final class NetworkStatus {
    static let shared = NetworkStatus()

    private(set) var onWiFi = true
    private(set) var cellularDataOn = false

    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            let cellular = path.status == .satisfied && path.usesInterfaceType(.cellular)
            Task { @MainActor in
                NetworkStatus.shared.onWiFi = wifi
                NetworkStatus.shared.cellularDataOn = cellular
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.llamajose.signer.network"))
    }
}

/// Steps for installing without Wi-Fi.
struct CellularInstallHelp: View {
    @State private var network = NetworkStatus.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Installing without Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                .font(.subheadline.weight(.semibold))
            Step(number: 1, text: "Sign the app with Cellular Data on. Signing talks to Apple.")
            Step(number: 2, text: "Make sure LocalDevVPN is connected (the WireGuard loopback only works on Wi-Fi).")
            Step(number: 3, text: "Turn off Cellular Data (Control Center, or Settings → Cellular).")
            Step(number: 4, text: "Tap Install.")
            Step(number: 5, text: "When it says Uploading, turn Cellular Data back on.")
            if network.cellularDataOn {
                Label("Cellular Data is on right now.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !network.onWiFi {
                Label("Cellular Data is off. You can tap Install now.", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 4)
    }

    private struct Step: View {
        let number: Int
        let text: String

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .frame(width: 18, height: 18)
                    .background(.tint.opacity(0.18), in: Circle())
                    .foregroundStyle(.tint)
                Text(text).font(.footnote)
            }
        }
    }
}
