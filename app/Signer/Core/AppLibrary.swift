import Foundation
import Observation

/// A signed app kept by Signer. Files live in Application Support/core/apps/<id>/
/// (see core/src/signing.rs for the layout); only names are stored here so
/// paths survive the app container moving on updates.
struct LibraryApp: Codable, Identifiable, Hashable {
    struct Options: Codable, Hashable {
        var customBundleId: String?
        var customName: String?
        var removeExtensions: Bool
        var increasedMemoryLimit: Bool
    }

    let id: String
    var name: String
    var originalBundleId: String
    var bundleId: String
    var version: String?
    var appDirName: String
    var expiresAt: Date
    var hasIcon: Bool
    var signedAt: Date
    var options: Options
    /// Full customization for refreshing; nil for apps signed before it existed.
    var customization: Customization?
    var installed: Bool = false
    /// The source this app was downloaded from, if any.
    var source: SourceLink?
    /// Download, re-sign and install new versions from its source by itself.
    var autoUpdate: Bool?
    /// Which source updates come from; nil means automatic.
    var updateChoice: UpdateChoice?
    /// The direct link this app was downloaded from, if any.
    var link: LinkOrigin?
    /// Offer GitHub pre-releases as updates too.
    var includePrereleases: Bool?

    struct LinkOrigin: Codable, Hashable {
        var url: URL
        /// What the server reported for the file last time (final URL, ETag,
        /// Last-Modified, size). A different answer means the link changed.
        var fingerprint: String?
    }

    enum UpdateChoice: Codable, Hashable {
        /// The source it was downloaded from, or the only source offering it.
        case automatic
        /// Always this source.
        case source(URL)
        /// One app in a source that lists several with the same bundle ID.
        case variant(URL, String)
        /// Re-check the link it was downloaded from.
        case link
        /// Never offer updates.
        case never
    }

    struct SourceLink: Codable, Hashable {
        var sourceURL: URL
        var sourceName: String
        var bundleIdentifier: String
        /// The app's name in that source, for sources with several apps sharing a bundle ID.
        var appName: String? = nil
        /// The GitHub release this copy was made from, when known.
        var release: ReleaseMark? = nil
    }

    var daysLeft: Int {
        Int((expiresAt.timeIntervalSinceNow / 86_400).rounded(.up))
    }
}

@MainActor
@Observable
final class AppLibrary {
    private(set) var apps: [LibraryApp] = []

    init() {
        load()
    }

    static var coreDirectory: URL {
        (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appendingPathComponent("core", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    func folder(for app: LibraryApp) -> URL {
        Self.coreDirectory.appendingPathComponent("apps/\(app.id)", isDirectory: true)
    }

    func iconURL(for app: LibraryApp) -> URL? {
        app.hasIcon ? folder(for: app).appendingPathComponent("icon.png") : nil
    }

    func signedIPAURL(for app: LibraryApp) -> URL {
        folder(for: app).appendingPathComponent("signed.ipa")
    }

    /// Adds a newly signed app. An older entry for the same bundle ID is
    /// replaced (and its files deleted), so re-signing doesn't duplicate rows.
    func add(_ app: LibraryApp) {
        let replaced = apps.filter { $0.id != app.id && $0.bundleId == app.bundleId }
        for old in replaced {
            try? FileManager.default.removeItem(at: folder(for: old))
        }
        let wasInstalled = replaced.contains { $0.installed }
        let previous = apps.first { $0.id == app.id || $0.bundleId == app.bundleId }
        apps.removeAll { $0.id == app.id || $0.bundleId == app.bundleId }
        var app = app
        app.installed = app.installed || wasInstalled
        // Re-signing keeps the app's update settings.
        if let previous {
            if app.autoUpdate == nil { app.autoUpdate = previous.autoUpdate }
            if app.updateChoice == nil { app.updateChoice = previous.updateChoice }
            if app.link == nil { app.link = previous.link }
            if app.includePrereleases == nil { app.includePrereleases = previous.includePrereleases }
        }
        apps.insert(app, at: 0)
        save()
    }

    /// Applies a re-sign's results; the installed copy is stale until reinstalled.
    func refreshed(_ id: String, with signed: SignedApp) {
        guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
        apps[index].name = signed.name
        apps[index].bundleId = signed.bundleId
        apps[index].version = signed.version
        apps[index].appDirName = signed.appDirName
        apps[index].expiresAt = Date(timeIntervalSince1970: TimeInterval(signed.expiresAt))
        apps[index].hasIcon = signed.hasIcon
        apps[index].signedAt = .now
        apps[index].installed = false
        save()
    }

    /// Changes one app's stored record.
    func update(_ id: String, _ change: (inout LibraryApp) -> Void) {
        guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
        change(&apps[index])
        save()
    }

    func markInstalled(_ id: String) {
        guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
        apps[index].installed = true
        save()
    }

    func remove(_ app: LibraryApp) {
        try? FileManager.default.removeItem(at: folder(for: app))
        apps.removeAll { $0.id == app.id }
        save()
    }

    // MARK: Persistence

    private static var manifestURL: URL {
        coreDirectory.deletingLastPathComponent().appendingPathComponent("library.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.manifestURL),
              let decoded = try? JSONDecoder().decode([LibraryApp].self, from: data) else { return }
        // Drop entries whose files are gone.
        var seen = Set<String>()
        var kept: [LibraryApp] = []
        // Newest first; drop older duplicates of the same bundle ID.
        for app in decoded.sorted(by: { $0.signedAt > $1.signedAt })
        where FileManager.default.fileExists(atPath: folder(for: app).path) {
            if seen.insert(app.bundleId).inserted {
                kept.append(app)
            } else {
                try? FileManager.default.removeItem(at: folder(for: app))
            }
        }
        apps = kept
        if kept.count != decoded.count { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(apps) else { return }
        try? data.write(to: Self.manifestURL, options: .atomic)
    }
}
