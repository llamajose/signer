import Foundation

/// Finds source links in whatever another signer exports: one link per line
/// (Feather, KSign), add links (sidestore://, altstore://, feather://,
/// esign://…?url=), ESign's base64 lists, or a backup file that contains links.
/// ESign's encrypted `source[…]` codes aren't supported.
enum SourceImport {
    static func links(in text: String) -> [URL] {
        var texts = [text]
        // Base64 blobs: the whole text, or any long token in it.
        let tokens = [text.trimmingCharacters(in: .whitespacesAndNewlines)]
            + text.components(separatedBy: .whitespacesAndNewlines)
        for token in tokens where token.count >= 16 && !token.contains("://") {
            if let decoded = decodeBase64(token), decoded.contains("http") || decoded.contains(".json") {
                texts.append(decoded.replacingOccurrences(of: "[K$]", with: "\n")
                                    .replacingOccurrences(of: "[M$]", with: "\n"))
            }
        }

        var seen = Set<String>()
        var result: [URL] = []
        for text in texts {
            for candidate in candidates(in: text) {
                guard let url = sourceURL(from: candidate), !looksLikeFile(url) else { continue }
                if seen.insert(url.absoluteString).inserted { result.append(url) }
            }
        }
        return result
    }

    /// Text files as they are; property lists by every string inside them.
    static func links(inFile data: Data) -> [URL] {
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
           !(plist is String) {
            var strings: [String] = []
            collectStrings(plist, into: &strings)
            return links(in: strings.joined(separator: "\n"))
        }
        if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            return links(in: text)
        }
        return []
    }

    // MARK: Helpers

    private static let schemePattern = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>\[\]{}|\\^`,]+"#)

    /// Anything with a scheme, plus bare `host.tld/path` lines.
    private static func candidates(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        var found = schemePattern.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if !line.contains("://"), !line.contains(" "), line.contains("."), line.contains("/") {
                found.append("https://" + line)
            }
        }
        return found
    }

    /// The http(s) source a candidate points at, unwrapping add links.
    static func sourceURL(from candidate: String) -> URL? {
        var text = candidate.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)!?'\""))
        guard var components = URLComponents(string: text) else { return nil }
        let scheme = components.scheme?.lowercased() ?? ""

        // ?url=… / ?source=… / ?repo=… on any link (altdirect.app, sidestore://source?url=…).
        if let inner = components.queryItems?.first(where: { ["url", "source", "repo"].contains($0.name.lowercased()) })?.value,
           inner.lowercased().hasPrefix("http") {
            text = inner
        } else if scheme != "http" && scheme != "https" {
            // feather://source/https://… and similar: whatever follows "http".
            let rest = String(text.dropFirst(scheme.count + 3)).removingPercentEncoding ?? ""
            guard let start = rest.range(of: "http", options: .caseInsensitive) else { return nil }
            text = String(rest[start.lowerBound...])
        }
        components = URLComponents(string: text) ?? components
        guard let url = components.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(), host.contains(".") else { return nil }
        return url
    }

    /// Links in backups that are clearly apps or images, not sources.
    private static func looksLikeFile(_ url: URL) -> Bool {
        ["ipa", "tipa", "png", "jpg", "jpeg", "gif", "webp", "heic", "zip", "deb", "dylib", "mobileprovision", "p12"]
            .contains(url.pathExtension.lowercased())
    }

    private static func decodeBase64(_ token: String) -> String? {
        var text = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard text.range(of: #"^[A-Za-z0-9+/]+=*$"#, options: .regularExpression) != nil else { return nil }
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func collectStrings(_ value: Any, into strings: inout [String]) {
        switch value {
        case let string as String: strings.append(string)
        case let array as [Any]: array.forEach { collectStrings($0, into: &strings) }
        case let dict as [String: Any]: dict.values.forEach { collectStrings($0, into: &strings) }
        case let data as Data:
            if let nested = try? PropertyListSerialization.propertyList(from: data, format: nil) {
                collectStrings(nested, into: &strings)
            } else if let text = String(data: data, encoding: .utf8) {
                strings.append(text)
            }
        default: break
        }
    }
}
