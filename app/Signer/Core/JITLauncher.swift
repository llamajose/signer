import Foundation
import UIKit

/// Enables JIT for an installed app by handing it to StikDebug, which runs
/// the debugger handshake (and the per-app script iOS 26+ needs) over
/// LocalDevVPN. StikDebug accepts stikdebug://enable-jit?bundle-id=<id>.
@MainActor
enum JITLauncher {
    static let stikDebugBundleId = "com.stik.stikdebug"

    enum Outcome {
        case opened
        case stikDebugMissing
        case notInstalled
    }

    static var stikDebugInstalled: Bool {
        guard let url = URL(string: "stikdebug://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    static func url(for bundleId: String) -> URL? {
        var components = URLComponents()
        components.scheme = "stikdebug"
        components.host = "enable-jit"
        components.queryItems = [URLQueryItem(name: "bundle-id", value: bundleId)]
        return components.url
    }

    @discardableResult
    static func launch(_ app: LibraryApp) async -> Outcome {
        guard stikDebugInstalled, let url = url(for: app.bundleId) else { return .stikDebugMissing }
        let opened = await UIApplication.shared.open(url)
        LogStore.shared.append(level: opened ? .info : .warn, target: "jit",
                               message: opened ? "Asked StikDebug to enable JIT for \(app.name) (\(app.bundleId))"
                                               : "Couldn't open StikDebug")
        return opened ? .opened : .stikDebugMissing
    }
}
