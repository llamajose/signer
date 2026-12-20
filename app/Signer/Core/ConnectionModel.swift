import Foundation
import Observation

/// How Signer reaches this iPhone's own install service: something has to loop
/// traffic for 10.7.0.1 back to the phone. Status comes from actually trying
/// 10.7.0.1, so any working method counts.
@MainActor @Observable
final class ConnectionModel {
    static let shared = ConnectionModel()

    enum Method: String, CaseIterable, Identifiable {
        case wireGuard, localDevVPN, proxyApp
        var id: String { rawValue }

        var title: String {
            switch self {
            case .wireGuard: "WireGuard (built-in)"
            case .localDevVPN: "LocalDevVPN"
            case .proxyApp: "Proxy app"
            }
        }

        var subtitle: String {
            switch self {
            case .wireGuard: "Recommended. Free WireGuard app + Signer's own loopback. Wi-Fi only, while Signer is open."
            case .localDevVPN: "If you still have it installed. Works on cellular too."
            case .proxyApp: "Shadowrocket or Egern with a 10.7.0.1 route. Keeps your proxy on, but updates may remove it."
            }
        }
    }

    static let wireGuardAppStore = URL(string: "https://apps.apple.com/app/id1441195209")!
    static let localDevVPNAppStore = URL(string: "https://apps.apple.com/app/id6755608044")!

    private static let methodKey = "connectionMethod"

    var method: Method {
        didSet {
            UserDefaults.standard.set(method.rawValue, forKey: Self.methodKey)
            reachable = nil
            startLoopbackIfNeeded()
            refresh(force: true)
        }
    }

    /// Result of the last real check; nil before the first one.
    private(set) var reachable: Bool?
    private(set) var checking = false
    private(set) var lastChecked: Date?
    private(set) var loopback: LoopbackStatus?
    private(set) var loopbackError: String?

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.methodKey), let saved = Method(rawValue: raw) {
            method = saved
        } else {
            // Existing setups already have LocalDevVPN; new ones can't get it anymore.
            method = LocalDevVPN.isConnected() ? .localDevVPN : .wireGuard
            UserDefaults.standard.set(method.rawValue, forKey: Self.methodKey)
        }
    }

    /// Best current answer without waiting. Before the first check, a 10.7.x
    /// tunnel interface (LocalDevVPN or WireGuard) counts as a hint.
    var ready: Bool { reachable ?? LocalDevVPN.isConnected() }

    /// Call at launch and whenever Signer comes back to the foreground: an old
    /// socket doesn't survive suspension, so this rebinds when needed.
    func startLoopbackIfNeeded() {
        guard method == .wireGuard else { return }
        do {
            try startLoopback()
            loopbackError = nil
        } catch {
            loopbackError = PortalModel.message(for: error) ?? error.localizedDescription
        }
        loopback = loopbackStatus()
    }

    /// Re-checks in the background, at most every few seconds unless forced.
    func refresh(force: Bool = false) {
        if !force, let lastChecked, Date().timeIntervalSince(lastChecked) < 4 { return }
        Task { await check() }
    }

    /// Tries 10.7.0.1 now. True when the phone answered.
    @discardableResult
    func check() async -> Bool {
        startLoopbackIfNeeded()
        if checking {
            while checking { try? await Task.sleep(for: .milliseconds(100)) }
            return reachable ?? false
        }
        checking = true
        defer { checking = false }
        let probe = await probeConnection()
        let ok = probe.lockdown || probe.remotePairing
        reachable = ok
        lastChecked = Date()
        loopback = loopbackStatus()
        return ok
    }

    /// What to tell the user when the phone didn't answer.
    var notReadyMessage: String {
        switch method {
        case .wireGuard:
            if loopback?.secondsSincePacket == nil {
                return "Turn on SignerLoopback in the WireGuard app (on Wi-Fi), then try again. Set it up in the Settings tab › Connection."
            }
            return "WireGuard is on but this \(Device.model) didn't answer. Make sure you're on Wi-Fi, turn SignerLoopback off and on in WireGuard, then try again."
        case .localDevVPN:
            return "LocalDevVPN isn't connected. Open LocalDevVPN, tap Connect, then try again."
        case .proxyApp:
            return "Your proxy app isn't looping 10.7.0.1 back. Turn it on with the 10.7.0.1 route (Settings tab › Connection), then try again."
        }
    }

    /// Short line for checklists.
    var setupStep: (title: String, detail: String) {
        switch method {
        case .wireGuard: ("Turn on WireGuard loopback", "SignerLoopback in the WireGuard app, on Wi-Fi")
        case .localDevVPN: ("Connect LocalDevVPN", "Open LocalDevVPN and tap Connect, on Wi-Fi")
        case .proxyApp: ("Turn on your proxy app", "With the 10.7.0.1 route set up")
        }
    }

    /// Writes the WireGuard config to a file the share sheet can hand to WireGuard.
    func wireGuardConfigFile() throws -> URL {
        let text = try loopbackConfig()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SignerLoopback.conf")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
