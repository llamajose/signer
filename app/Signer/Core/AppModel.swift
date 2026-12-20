import Foundation
import Observation

/// App-wide state. Owns the lifecycle of the Rust core.
@MainActor
@Observable
final class AppModel {
    enum CoreState: Equatable {
        case starting
        case ready(version: String)
        case failed(message: String)
    }

    enum Tab: Hashable { case apps, sources, `import`, account, logs }

    private(set) var coreState: CoreState = .starting
    var selectedTab: Tab = {
        #if DEBUG
        // `-SignerTab settings` opens on that tab (screenshots, simulator checks).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-SignerTab"), i + 1 < args.count {
            switch args[i + 1] {
            case "sources": return .sources
            case "import": return .import
            case "settings": return .account
            case "logs": return .logs
            default: break
            }
        }
        #endif
        return .apps
    }()

    var isCoreReady: Bool {
        if case .ready = coreState { true } else { false }
    }

    /// Starts the Rust core once. Safe to call more than once.
    func startCore() {
        guard coreState == .starting else { return }
        do {
            let dir = try Self.storageDirectory()
            try initCore(
                storageDir: dir.path,
                logSink: RustLogBridge(),
                secureStore: KeychainStore(service: "com.llamajose.signer.core"))
            coreState = .ready(version: coreVersion())
        } catch CoreError.AlreadyInitialized {
            coreState = .ready(version: coreVersion())
        } catch {
            let message = String(describing: error)
            coreState = .failed(message: message)
            LogStore.shared.append(level: .error, target: "app", message: "Core failed to start: \(message)")
        }
    }

    /// Application Support/core — holds anisette state, certs and profiles.
    /// Excluded from iCloud backup so secrets never leave the device.
    private static func storageDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        var dir = base.appendingPathComponent("core", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        return dir
    }
}
