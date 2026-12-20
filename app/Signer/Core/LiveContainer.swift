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

extension LiveContainer {
    /// LiveContainer signs the apps it runs, so it needs the certificate it
    /// was signed with: Signer hands it over with livecontainer://certificate.
    /// `app` is the LiveContainer in the library (for apps signed with a .p12).
    @MainActor static func sendCertificate(for app: LibraryApp?, account: AccountModel, portal: PortalModel) async throws {
        let p12: Data
        let password: String
        if let certId = app?.customization?.certificateId, let signing = CertificateStore.shared.signing(for: certId) {
            p12 = signing.p12
            password = signing.password
        } else if let teamId = account.account?.teams.first?.teamId {
            password = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            p12 = try await certificateP12(teamId: teamId, password: password, handler: portal.certificateLimitHandler)
        } else {
            throw StarterError("Sign in with the Apple ID you signed LiveContainer with first.")
        }
        let allowed = CharacterSet.alphanumerics
        let cert = p12.base64EncodedString().addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let pass = password.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        guard let url = URL(string: "livecontainer://certificate?cert=\(cert)&password=\(pass)") else { return }
        await UIApplication.shared.open(url)
        LogStore.shared.append(level: .info, target: "app", message: "Sent the signing certificate to LiveContainer")
    }

    static func isLiveContainer(_ app: LibraryApp) -> Bool {
        app.name.lowercased().hasPrefix("livecontainer") || app.originalBundleId.lowercased().contains("livecontainer")
    }
}
