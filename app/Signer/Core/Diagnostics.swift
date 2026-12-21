import UIKit

/// The last sign, install or refresh that failed, kept for Report a Problem.
struct LastFailure: Codable {
    var stage: String
    var appName: String
    var bundleId: String
    var sizeBytes: Int64?
    var extensions: Int?
    var signing: String?
    var error: String
    var date: Date

    private static let key = "lastFailure"

    static func record(_ failure: LastFailure) {
        if let data = try? JSONEncoder().encode(failure) { UserDefaults.standard.set(data, forKey: key) }
    }

    static var latest: LastFailure? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(LastFailure.self, from: $0) }
    }
}

/// Builds the Report a Problem text, with personal details redacted.
@MainActor
enum Diagnostics {
    enum UDIDMode: String, CaseIterable, Identifiable {
        case last4 = "Last 4", hidden = "Hidden", full = "Full"
        var id: String { rawValue }
    }

    static let issuesURL = URL(string: "https://github.com/llamajose/signer/issues/new")!

    static func report(note: String, udid udidMode: UDIDMode) -> String {
        let services = AppServices.shared
        let account = services.account
        let portal = services.portal
        let connection = ConnectionModel.shared
        let info = Bundle.main.infoDictionary
        let team = account.account?.teams.first

        var lines: [String] = []
        func add(_ label: String, _ value: String?) { lines.append("\(label): \(value ?? "—")") }

        lines.append("Signer diagnostics, \(Date.now.formatted(date: .abbreviated, time: .shortened))")
        if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("What happened:")
            lines.append(note.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        lines.append("")
        add("Signer", "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))")
        let bundleId = Bundle.main.bundleIdentifier ?? "?"
        add("Bundle ID", bundleId == "com.llamajose.signer" ? "\(bundleId) (unchanged)" : "\(bundleId) (changed when signed)")
        add("Device", "\(hardwareModel) · iOS \(UIDevice.current.systemVersion)")
        add("Free space", freeSpace)
        add("Network", NetworkStatus.shared.onWiFi ? "Wi-Fi" : "Cellular")
        add("Connection", "\(connection.method.title) · \(connection.ready ? "working" : "not reachable")")
        add("Pairing file", portal.pairingKind.map { "\($0.label)\(portal.udid == nil ? ", UDID not read yet" : "")" } ?? "none")
        add("UDID", portal.udid.map { udidText($0, udidMode) })
        add("Apple ID", account.account == nil ? "signed out" : "signed in, \(team?.kind ?? "unknown") team")
        add("Anisette", account.anisette.name(for: account.anisetteURL))
        let p12Count = CertificateStore.shared.certificates.count
        add("Certificates (.p12)", p12Count == 0 ? "none" : "\(p12Count)")
        if let cert = portal.certificate {
            let state = CertificateChecker.shared.status.map { CertificateChecker.title($0.state) } ?? "not checked"
            add("Apple ID certificate", "\(state), expires \(cert.expiresAt.formatted(date: .abbreviated, time: .omitted))")
        } else {
            add("Apple ID certificate", "none")
        }
        if let usage = portal.appIdUsage { add("App IDs", AccountView.usageText(usage)) }
        add("Apps in library", "\(services.library.apps.count)")

        lines.append("")
        if let failure = LastFailure.latest {
            lines.append("Last failure (\(failure.stage), \(failure.date.formatted(date: .abbreviated, time: .shortened))):")
            lines.append("  App: \(failure.appName) · \(failure.bundleId)")
            var details: [String] = []
            if let size = failure.sizeBytes { details.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            if let ext = failure.extensions { details.append("\(ext) extension\(ext == 1 ? "" : "s")") }
            if let signing = failure.signing { details.append("signed with \(signing)") }
            if !details.isEmpty { lines.append("  " + details.joined(separator: " · ")) }
            lines.append("  Error: \(failure.error)")
        } else {
            lines.append("Last failure: none recorded")
        }

        lines.append("")
        if let crash = CrashReports.shared.latest() {
            lines.append("Last crash report:")
            lines.append(crash)
        } else {
            lines.append("Last crash report: none")
        }

        lines.append("")
        lines.append("Recent logs:")
        let logs = LogStore.shared.savedText().split(separator: "\n", omittingEmptySubsequences: true).suffix(400)
        lines.append(contentsOf: logs.map(String.init))

        return redact(lines.joined(separator: "\n"), udid: udidMode)
    }

    /// A new issue on the bug report form, with what Signer knows filled in
    /// (the full report is attached as a file).
    static func issueURL(note: String) -> URL {
        let info = Bundle.main.infoDictionary
        let connection: String = switch ConnectionModel.shared.method {
        case .wireGuard: "WireGuard (built-in)"
        case .localDevVPN: "LocalDevVPN"
        case .proxyApp: "Proxy app"
        }
        var components = URLComponents(url: issuesURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "template", value: "bug_report.yml"),
            URLQueryItem(name: "what-happened", value: redact(note, udid: .hidden)),
            URLQueryItem(name: "version", value: "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"),
            URLQueryItem(name: "device", value: "\(hardwareModel), iOS \(UIDevice.current.systemVersion)"),
            URLQueryItem(name: "connection", value: connection),
        ]
        return components.url ?? issuesURL
    }

    /// Writes the report to a file to share.
    static func file(_ text: String) -> URL? {
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Signer-diagnostics-\(stamp).txt")
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }

    // MARK: Redaction

    /// Removes the Apple ID email and name, the device name, team IDs,
    /// certificate serials, keys, tokens and passwords; the UDID follows `udid`.
    static func redact(_ text: String, udid udidMode: UDIDMode) -> String {
        let services = AppServices.shared
        var known: [(String?, String)] = []
        if let account = services.account.account {
            known.append((account.email, "<email>"))
            known.append(([account.firstName, account.lastName].compactMap { $0 }.joined(separator: " "), "<name>"))
            known.append((account.firstName, "<name>"))
            known.append((account.lastName, "<name>"))
            for team in account.teams {
                known.append((team.name, "<team name>"))
                known.append((team.teamId, "<team>"))
            }
        }
        known.append((services.account.savedEmail, "<email>"))
        known.append((services.portal.certificate?.teamId, "<team>"))
        known.append((services.portal.certificate?.serialNumber, "<certificate serial>"))
        known.append((services.portal.certificate?.machineName, "<machine>"))
        known.append((services.portal.deviceName, "<device name>"))
        known.append((UIDevice.current.name, "<device name>"))
        let udid = services.portal.udid
        return Redactor.redact(text, known: known.compactMap { value, label in value.map { ($0, label) } },
                               udid: udid, udidReplacement: udid.map { udidText($0, udidMode) })
    }

    private static func udidText(_ udid: String, _ mode: UDIDMode) -> String {
        switch mode {
        case .full: udid
        case .hidden: "<udid>"
        case .last4: "…" + udid.suffix(4)
        }
    }

    // MARK: Device

    static var hardwareModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static var freeSpace: String {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return "unknown" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
