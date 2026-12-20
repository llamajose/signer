import Foundation

/// Apps that read a pairing file from their Documents folder, and where.
/// Names and paths from iloader (github.com/nab138/iloader, MIT License).
@MainActor
enum PairingApps {
    struct Target: Hashable {
        let name: String
        let paths: [String]
        /// Older copies the app would read instead of the new one.
        var remove: [String] = []
        /// Older versions only take a pairing file opened in them (share sheet).
        var shareFallback = false
    }

    /// SideStore keeps PairingFile_Lockdown.plist / PairingFile_RemoteRP.plist
    /// and only starts using them once it picked a protocol; on launch, recent
    /// builds turn ALTPairingFile.mobiledevicepairing into the right one. So:
    /// clear the two, write the legacy name, and let SideStore sort it out.
    static let targets: [Target] = [
        Target(name: "SideStore", paths: ["ALTPairingFile.mobiledevicepairing"],
               remove: ["PairingFile_Lockdown.plist", "PairingFile_RemoteRP.plist"], shareFallback: true),
        Target(name: "LiveContainer", paths: ["SideStore/Documents/ALTPairingFile.mobiledevicepairing"],
               remove: ["SideStore/Documents/PairingFile_Lockdown.plist", "SideStore/Documents/PairingFile_RemoteRP.plist"],
               shareFallback: true),
        Target(name: "Feather", paths: ["pairingFile.plist"]),
        Target(name: "StikDebug", paths: ["pairingFile.plist"]),
        Target(name: "StikTest", paths: ["stiktest_pairing.plist"]),
        Target(name: "Protokolle", paths: ["pairingFile.plist"]),
        Target(name: "Antrag", paths: ["pairingFile.plist"]),
        Target(name: "SparseBox", paths: ["pairingFile.plist"]),
        Target(name: "StikStore", paths: ["pairingFile.plist"]),
        Target(name: "ByeTunes", paths: ["pairing file/pairingFile.plist"]),
        Target(name: "Reynard", paths: ["pairingFile.plist"]),
        Target(name: "PanicAnalyzer", paths: ["pairingFile.plist"]),
    ]

    static func target(forAppNamed name: String?) -> Target? {
        guard let name = name?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty else { return nil }
        return targets.first { $0.name.lowercased() == name }
    }

    struct Found: Identifiable, Hashable {
        let name: String
        let bundleId: String
        let target: Target
        var id: String { bundleId }
    }

    /// Installed apps on this device that read a pairing file.
    static func installed() async throws -> [Found] {
        let apps = try await listInstalledApps(pairingPath: try PortalModel.pairingFileURL.path)
        return apps.compactMap { app in
            target(forAppNamed: app.name).map { Found(name: app.name, bundleId: app.bundleId, target: $0) }
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func send(to bundleId: String, _ target: Target) async throws {
        try await sendPairingFile(pairingPath: try PortalModel.pairingFileURL.path,
                                  bundleId: bundleId, paths: target.paths, removePaths: target.remove)
        LogStore.shared.append(level: .info, target: "app", message: "Sent the pairing file to \(target.name)")
    }

    /// After Signer installs an app that reads a pairing file: give it one.
    static func sendAfterInstall(name: String, bundleId: String) async {
        guard let target = target(forAppNamed: name) else { return }
        do {
            try await send(to: bundleId, target)
        } catch {
            LogStore.shared.append(level: .warn, target: "app",
                                   message: "Couldn't send the pairing file to \(name): \(PortalModel.message(for: error) ?? "\(error)")")
        }
    }
}
