import UIKit
import UniformTypeIdentifiers

/// "Signer" in the share sheet for links: an IPA link starts downloading in
/// Signer, a source link is added as a source. Links that could be either ask.
final class ShareViewController: UIViewController {
    private var handled = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !handled else { return }
        handled = true
        Task { await handle() }
    }

    private func handle() async {
        guard let link = await sharedLink() else {
            finish(message: "There's no link in what you shared.")
            return
        }
        let path = link.path.lowercased()
        if path.hasSuffix(".ipa") || path.hasSuffix(".tipa") {
            open("install", link)
        } else if path.hasSuffix(".json") {
            open("source", link)
        } else {
            ask(link)
        }
    }

    // MARK: Reading the share

    private func sharedLink() async -> URL? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
               url.scheme?.hasPrefix("http") == true {
                return url
            }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
               let url = Self.firstLink(in: text) {
                return url
            }
        }
        return nil
    }

    private static func firstLink(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        return detector?.matches(in: text, range: range)
            .compactMap(\.url)
            .first { $0.scheme?.hasPrefix("http") == true }
    }

    // MARK: Handing it to Signer

    private func ask(_ link: URL) {
        let alert = UIAlertController(title: link.host(), message: "What is this link?", preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Download IPA", style: .default) { _ in self.open("install", link) })
        alert.addAction(UIAlertAction(title: "Add Source", style: .default) { _ in self.open("source", link) })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in self.finish() })
        alert.popoverPresentationController?.sourceView = view
        alert.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        present(alert, animated: true)
    }

    private func open(_ action: String, _ link: URL) {
        var components = URLComponents()
        components.scheme = "signer"
        components.host = action
        components.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        guard let url = components.url else { return finish() }
        if openContainingApp(url) {
            finish()
        } else {
            // iOS didn't let the extension open Signer: leave the link on the clipboard.
            UIPasteboard.general.url = link
            finish(message: "Couldn't open Signer. The link is on your clipboard: open Signer and paste it on the Import tab.")
        }
    }

    /// Share extensions have no API to open their app; the app object at the
    /// end of the responder chain does. Many apps rely on this.
    private func openContainingApp(_ url: URL) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector), current.isKind(of: NSClassFromString("UIApplication")!) {
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(current.method(for: selector), to: Open.self)
                open(current, selector, url as NSURL, NSDictionary(), nil)
                return true
            }
            responder = current.next
        }
        return false
    }

    private func finish(message: String? = nil) {
        guard let message else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        let alert = UIAlertController(title: "Signer", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            self.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }
}
