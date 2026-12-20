import UIKit

/// LiveContainer runs any number of apps inside one app slot. Signer can hand
/// it a download link (livecontainer://install?url=…) or an IPA file.
enum LiveContainer {
    @MainActor static var isInstalled: Bool {
        UIApplication.shared.canOpenURL(URL(string: "livecontainer://")!)
    }

    /// LiveContainer downloads and installs the IPA itself.
    @MainActor static func install(from link: URL) {
        var components = URLComponents()
        components.scheme = "livecontainer"
        components.host = "install"
        components.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        if let url = components.url { UIApplication.shared.open(url) }
    }
}
