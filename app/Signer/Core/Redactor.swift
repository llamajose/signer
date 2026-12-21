import Foundation

/// Text redaction for diagnostics, kept free of app state so it can be tested.
enum Redactor {
    /// Replaces each known value (case-insensitive) with its placeholder, the
    /// device's UDID with `udidReplacement`, then anything that looks like an
    /// email, another UDID, a secret, a long hex string or base64 data.
    static func redact(_ text: String, known: [(String, String)], udid: String?, udidReplacement: String?) -> String {
        var text = text
        // Longest first, so a full name goes before its parts.
        // Whole words only, so a device named "phone" doesn't turn "iPhone" into "i<device name>".
        for (value, placeholder) in known.sorted(by: { $0.0.count > $1.0.count }) where value.count >= 3 {
            let pattern = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: value) + "(?![A-Za-z0-9])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                  withTemplate: NSRegularExpression.escapedTemplate(for: placeholder))
        }
        // Park this device's UDID so the patterns below don't catch it.
        let token = "\u{1}UDID\u{1}"
        if let udid, !udid.isEmpty {
            text = text.replacingOccurrences(of: udid, with: token, options: .caseInsensitive)
        }
        let patterns: [(String, String)] = [
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<email>"),
            (#"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b"#, "<udid>"),
            (#"\b[0-9a-fA-F]{40}\b"#, "<udid>"),
            // JSON web tokens and Bearer tokens before key=value, so "Authorization: Bearer x" loses x too.
            (#"eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]*"#, "<token>"),
            (#"(?i)bearer\s+[A-Za-z0-9._\-]+"#, "Bearer <redacted>"),
            (#"(?i)\b(password|passwd|token|secret|authorization|cookie|session|dsid|adsid|x-apple-[a-z\-]+)(\s*[=:]\s*)("[^"]*"|(?!Bearer\b)[^\s,;&]+)"#, "$1$2<redacted>"),
            (#"\b[0-9A-Fa-f]{24,}\b"#, "<hex>"),
            (#"(?=[A-Za-z0-9+]*\d)(?=[A-Za-z0-9+]*[A-Z])(?=[A-Za-z0-9+]*[a-z])[A-Za-z0-9+]{40,}={0,2}"#, "<data>"),
        ]
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                      withTemplate: template)
            }
        }
        return text.replacingOccurrences(of: token, with: udidReplacement ?? "<udid>")
    }
}
