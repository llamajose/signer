import Foundation

/// An AltStore / SideStore source (the same JSON Feather and ESign read).
/// Parsed leniently: sources in the wild mix strings and numbers, old and new
/// field names, so anything unexpected is skipped instead of failing the source.
struct AltSource: Hashable {
    let url: URL
    var name: String
    var subtitle: String?
    var iconURL: URL?
    var website: URL?
    var apps: [SourceApp]
}

struct SourceApp: Identifiable, Hashable {
    var id: String { sourceURL.absoluteString + "|" + bundleIdentifier + "|" + name }
    let sourceURL: URL
    var sourceName: String
    var name: String
    var bundleIdentifier: String
    var developerName: String?
    var subtitle: String?
    var description: String?
    var iconURL: URL?
    var screenshots: [URL]
    /// Newest first.
    var versions: [SourceVersion]
    var entitlements: [String]
    /// Info.plist privacy key → the app's explanation.
    var privacy: [String: String]
    /// AltStore category ("games", "utilities", …), when the source sets one.
    var category: String? = nil
    /// Oldest version date: the closest thing sources have to "date added".
    var addedDate: Date? = nil
    /// Newest version date.
    var updatedDate: Date? = nil
    /// Lowercased name, developer and bundle ID, for fast search.
    var searchText: String = ""
    /// Case- and accent-folded name, for fast sorting.
    var sortName: String = ""

    var latest: SourceVersion? { versions.first }

    func matches(_ lowercasedQuery: String) -> Bool {
        lowercasedQuery.isEmpty || searchText.contains(lowercasedQuery)
    }
}

struct SourceVersion: Identifiable, Hashable {
    var id: String { version + "|" + (buildVersion ?? "") + "|" + downloadURL.absoluteString }
    var version: String
    var buildVersion: String?
    var date: Date?
    var notes: String?
    var downloadURL: URL
    var size: Int64?
    var minOSVersion: String?
    var maxOSVersion: String?
}

enum SourceError: LocalizedError {
    case notASource
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .notASource: "That URL isn't an AltStore/SideStore source."
        case .http(let code): "The server answered \(code)."
        }
    }
}

enum AltSourceParser {
    static func parse(_ data: Data, url: URL) throws -> AltSource {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawApps = root["apps"] as? [[String: Any]] else {
            throw SourceError.notASource
        }
        let name = string(root["name"]) ?? url.host() ?? "Source"
        let apps = merged(rawApps.compactMap { app(from: $0, sourceURL: url, sourceName: name) })
        return AltSource(
            url: url,
            name: name,
            subtitle: string(root["subtitle"]) ?? string(root["description"]),
            iconURL: link(root["iconURL"]),
            website: link(root["website"]),
            apps: apps)
    }

    /// Some sources list every old version as its own app entry. Entries with
    /// the same bundle ID and name become one app with all their versions,
    /// newest first; details come from the entry with the newest version.
    private static func merged(_ apps: [SourceApp]) -> [SourceApp] {
        var order: [String] = []
        var groups: [String: [SourceApp]] = [:]
        for app in apps {
            let key = app.bundleIdentifier.lowercased() + "\n" + app.name
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(app)
        }
        return order.compactMap { key -> SourceApp? in
            guard let group = groups[key] else { return nil }
            if group.count == 1 { return group[0] }
            var seen = Set<String>()
            let versions = group.flatMap(\.versions)
                .sorted { a, b in
                    let order = a.version.compare(b.version, options: .numeric)
                    if order != .orderedSame { return order == .orderedDescending }
                    return (a.date ?? .distantPast) > (b.date ?? .distantPast)
                }
                .filter { seen.insert($0.id).inserted }
            let newest = group.first { $0.versions.contains { $0.id == versions.first?.id } } ?? group[0]
            var app = newest
            app.versions = versions
            let dates = versions.compactMap(\.date)
            app.addedDate = dates.min()
            app.updatedDate = dates.max()
            if app.iconURL == nil { app.iconURL = group.lazy.compactMap(\.iconURL).first }
            if app.category == nil { app.category = group.lazy.compactMap(\.category).first }
            return app
        }
    }

    private static func app(from raw: [String: Any], sourceURL: URL, sourceName: String) -> SourceApp? {
        guard let name = string(raw["name"]) else { return nil }
        let rawVersions = raw["versions"] as? [[String: Any]] ?? []
        var versions = rawVersions.compactMap { version(from: $0) }
        // Older sources (and ESign-style ones) put a single version on the app itself.
        if versions.isEmpty, let legacy = version(from: raw, notesKey: "versionDescription", dateKey: "versionDate") {
            versions = [legacy]
        }
        guard !versions.isEmpty else { return nil }
        let bundleId = string(raw["bundleIdentifier"]) ?? string(raw["bundleID"]) ?? name

        var entitlements: [String] = []
        var privacy: [String: String] = [:]
        if let permissions = raw["appPermissions"] as? [String: Any] {
            // v2: ["com.apple..."], v1: [{"name": "com.apple..."}]
            for item in permissions["entitlements"] as? [Any] ?? [] {
                if let value = string(item) ?? string((item as? [String: Any])?["name"]) {
                    entitlements.append(value)
                }
            }
            if let dict = permissions["privacy"] as? [String: Any] {
                for (key, value) in dict { privacy[key] = string(value) ?? "" }
            } else if let list = permissions["privacy"] as? [[String: Any]] {
                for item in list {
                    if let key = string(item["name"]) { privacy[key] = string(item["usageDescription"]) ?? "" }
                }
            }
        } else if let list = raw["permissions"] as? [[String: Any]] {
            // v1 privacy list
            for item in list {
                if let key = string(item["type"]) { privacy[key] = string(item["usageDescription"]) ?? "" }
            }
        }

        let dates = versions.compactMap(\.date)
        let developer = string(raw["developerName"])
        return SourceApp(
            sourceURL: sourceURL,
            sourceName: sourceName,
            name: name,
            bundleIdentifier: bundleId,
            developerName: developer,
            subtitle: string(raw["subtitle"]),
            description: string(raw["localizedDescription"]) ?? string(raw["description"]),
            iconURL: link(raw["iconURL"]),
            screenshots: screenshots(raw),
            versions: versions,
            entitlements: entitlements,
            privacy: privacy,
            category: string(raw["category"])?.lowercased(),
            addedDate: dates.min(),
            updatedDate: dates.max(),
            searchText: [name, developer ?? "", bundleId].joined(separator: "\n").lowercased(),
            sortName: name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil))
    }

    private static func version(
        from raw: [String: Any], notesKey: String = "localizedDescription", dateKey: String = "date"
    ) -> SourceVersion? {
        guard let version = string(raw["version"]), let download = link(raw["downloadURL"]) else { return nil }
        return SourceVersion(
            version: version,
            buildVersion: string(raw["buildVersion"]),
            date: date(raw[dateKey]),
            notes: string(raw[notesKey]),
            downloadURL: download,
            size: int(raw["size"]),
            minOSVersion: string(raw["minOSVersion"]),
            maxOSVersion: string(raw["maxOSVersion"]))
    }

    private static func screenshots(_ raw: [String: Any]) -> [URL] {
        func urls(_ value: Any?) -> [URL] {
            (value as? [Any] ?? []).compactMap { link($0) ?? link(($0 as? [String: Any])?["imageURL"]) }
        }
        if let list = raw["screenshotURLs"] { return urls(list) }
        if let dict = raw["screenshots"] as? [String: Any] { return urls(dict["iphone"] ?? dict["ipad"]) }
        return urls(raw["screenshots"])
    }

    // MARK: Lenient field readers

    private static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private static func link(_ value: Any?) -> URL? {
        guard let text = string(value), let url = URL(string: text), url.scheme != nil else { return nil }
        return url
    }

    private static func int(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: number.int64Value
        case let text as String: Int64(text)
        default: nil
        }
    }

    private static let isoFull: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso = ISO8601DateFormatter()

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func date(_ value: Any?) -> Date? {
        guard let text = string(value) else { return nil }
        return iso.date(from: text) ?? isoFull.date(from: text) ?? day.date(from: String(text.prefix(10)))
    }
}

extension SourceApp {
    static let increasedMemory = "com.apple.developer.kernel.increased-memory-limit"
    static let extendedVA = "com.apple.developer.kernel.extended-virtual-addressing"

    /// Options Signer turns on for this app because the source says it needs them.
    var automaticOptions: [String] {
        var options: [String] = []
        if entitlements.contains(Self.increasedMemory) { options.append("Increased memory limit") }
        if entitlements.contains(Self.extendedVA) { options.append("Extended virtual addressing") }
        return options
    }

    /// Applies the source's requested capabilities on top of `base`.
    /// Returns the names of options that were newly turned on.
    func preset(from base: Customization) -> (Customization, [String]) {
        var custom = base
        var turnedOn: [String] = []
        if entitlements.contains(Self.increasedMemory), !custom.increasedMemoryLimit {
            custom.increasedMemoryLimit = true
            turnedOn.append("Increased memory limit")
        }
        if entitlements.contains(Self.extendedVA), !custom.extendedVirtualAddressing {
            custom.extendedVirtualAddressing = true
            turnedOn.append("Extended virtual addressing")
        }
        return (custom, turnedOn)
    }

    /// "NSCameraUsageDescription" → "Camera".
    static func privacyName(_ key: String) -> String {
        var name = key
        if name.hasPrefix("NS") { name.removeFirst(2) }
        for suffix in ["AlwaysAndWhenInUseUsageDescription", "WhenInUseUsageDescription", "AlwaysUsageDescription",
                       "AddUsageDescription", "UsageDescription"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        var words = ""
        for (index, char) in name.enumerated() {
            if index > 0, char.isUppercase, let prev = words.last, prev.isLowercase { words.append(" ") }
            words.append(char)
        }
        return words.isEmpty ? key : words
    }
}

extension SourceVersion {
    /// True if this version is newer than what's in the library.
    func isNewer(than app: LibraryApp) -> Bool {
        // A custom version string would make the comparison meaningless.
        if let custom = app.customization?.customVersion.trimmed, !custom.isEmpty { return false }
        guard let current = app.version?.trimmed, !current.isEmpty else { return false }
        return version.compare(current, options: .numeric) == .orderedDescending
    }

    var supportsThisDevice: Bool {
        let current = UIDeviceVersion.current
        if let min = minOSVersion, current.compare(min, options: .numeric) == .orderedAscending { return false }
        if let max = maxOSVersion, current.compare(max, options: .numeric) == .orderedDescending { return false }
        return true
    }
}

enum UIDeviceVersion {
    static let current: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()
}
