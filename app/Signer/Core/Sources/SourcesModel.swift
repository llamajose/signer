import CryptoKit
import Foundation
import Observation

/// AltStore/SideStore sources: the list, their apps, downloads, and updates
/// for library apps that a source also offers.
@MainActor
@Observable
final class SourcesModel {
    static let defaultSources = [
        "https://raw.githubusercontent.com/llamajose/ipa-source/main/source.json",
        "https://github.com/minh-ton/reynard-browser/releases/download/0.0.1-a1/source.json",
    ]

    private(set) var urls: [URL] = []
    private(set) var sources: [URL: AltSource] = [:]
    private(set) var errors: [URL: String] = [:]
    private(set) var loading: Set<URL> = []
    /// Download progress, keyed by SourceApp.id (new installs) or LibraryApp.id (updates).
    private(set) var downloads: [String: Double] = [:]
    private(set) var downloadErrors: [String: String] = [:]
    /// Set when a signer:// link added a source, so the Sources tab can open it.
    var openRequest: URL?
    /// Error from the last signer:// link, shown as an alert.
    var linkError: String?

    @ObservationIgnored private var lastRefresh: Date?
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let library: AppLibrary
    @ObservationIgnored private let signer: SignModel
    @ObservationIgnored private let refresher: RefreshModel

    init(model: AppModel, library: AppLibrary, signer: SignModel, refresher: RefreshModel) {
        self.model = model
        self.library = library
        self.signer = signer
        self.refresher = refresher
        load()
    }

    // MARK: Queries

    var allApps: [SourceApp] {
        urls.compactMap { sources[$0] }.flatMap(\.apps)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func app(withID id: String) -> SourceApp? {
        allApps.first { $0.id == id }
    }

    /// The library copy of a source app, matched on the original bundle ID.
    func libraryApp(for app: SourceApp) -> LibraryApp? {
        library.apps.first { $0.originalBundleId.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame }
    }

    /// The source entry for a library app: the source it came from first, then any source.
    func sourceApp(for app: LibraryApp) -> SourceApp? {
        let matches = allApps.filter {
            $0.bundleIdentifier.caseInsensitiveCompare(app.originalBundleId) == .orderedSame
        }
        return matches.first { $0.sourceURL == app.source?.sourceURL } ?? matches.first
    }

    func availableUpdate(for app: LibraryApp) -> (app: SourceApp, version: SourceVersion)? {
        guard let source = sourceApp(for: app), let latest = source.latest, latest.isNewer(than: app) else { return nil }
        return (source, latest)
    }

    var updateCount: Int { library.apps.filter { availableUpdate(for: $0) != nil }.count }

    // MARK: Managing sources

    /// Accepts a source URL, an altdirect.app link, or a sidestore://source?url= link.
    @discardableResult
    func add(_ text: String) async throws -> URL {
        let url = try Self.normalize(text)
        if !urls.contains(url) {
            let source = try await fetch(url)
            urls.append(url)
            sources[url] = source
            errors[url] = nil
            save()
        }
        return url
    }

    func remove(_ url: URL) {
        urls.removeAll { $0 == url }
        sources[url] = nil
        errors[url] = nil
        try? FileManager.default.removeItem(at: Self.cacheURL(for: url))
        save()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        urls.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    /// Re-downloads every source. Without `force`, skips if it ran in the last 15 minutes.
    func refreshAll(force: Bool) async {
        if !force, let lastRefresh, Date.now.timeIntervalSince(lastRefresh) < 15 * 60 { return }
        lastRefresh = .now
        await withTaskGroup(of: Void.self) { group in
            for url in urls {
                group.addTask { await self.refresh(url) }
            }
        }
    }

    func refresh(_ url: URL) async {
        guard !loading.contains(url) else { return }
        loading.insert(url)
        defer { loading.remove(url) }
        do {
            sources[url] = try await fetch(url)
            errors[url] = nil
        } catch {
            errors[url] = error.localizedDescription
        }
    }

    // MARK: Install + update

    /// Downloads a version and opens it on the Import tab with the source's
    /// requested capabilities already turned on.
    func get(_ app: SourceApp, version: SourceVersion) async {
        guard downloads[app.id] == nil, !signer.isBusy else { return }
        downloadErrors[app.id] = nil
        downloads[app.id] = 0
        defer { downloads[app.id] = nil }
        do {
            let file = try await Downloader.download(version.downloadURL) { [weak self] fraction in
                Task { @MainActor in
                    if self?.downloads[app.id] != nil { self?.downloads[app.id] = fraction }
                }
            }
            let base = libraryApp(for: app)?.customization ?? Customization()
            let (preset, turnedOn) = app.preset(from: base)
            let link = LibraryApp.SourceLink(sourceURL: app.sourceURL, sourceName: app.sourceName,
                                             bundleIdentifier: app.bundleIdentifier)
            model.selectedTab = .import
            await signer.loadFromSource(file, preset: preset, turnedOn: turnedOn, source: link)
        } catch {
            downloadErrors[app.id] = "Download failed: \(error.localizedDescription)"
        }
    }

    func isUpdating(_ app: LibraryApp) -> Bool { downloads[app.id] != nil }

    /// Downloads the newest version, swaps it in as the app's original IPA, and
    /// re-signs + reinstalls it with the app's saved settings (tweaks and icon included).
    @discardableResult
    func update(_ app: LibraryApp) async -> Bool {
        guard let (sourceApp, version) = availableUpdate(for: app),
              downloads[app.id] == nil, !refresher.isRefreshing(app) else { return false }
        downloadErrors[app.id] = nil
        downloads[app.id] = 0
        let file: URL
        do {
            file = try await Downloader.download(version.downloadURL) { [weak self] fraction in
                Task { @MainActor in
                    if self?.downloads[app.id] != nil { self?.downloads[app.id] = fraction }
                }
            }
        } catch {
            downloads[app.id] = nil
            downloadErrors[app.id] = "Download failed: \(error.localizedDescription)"
            return false
        }
        downloads[app.id] = nil

        let fm = FileManager.default
        let folder = library.folder(for: app)
        let original = folder.appendingPathComponent("original.ipa")
        let previous = folder.appendingPathComponent("original.ipa.previous")
        do {
            try? fm.removeItem(at: previous)
            if fm.fileExists(atPath: original.path) { try fm.moveItem(at: original, to: previous) }
            try fm.moveItem(at: file, to: original)
        } catch {
            try? fm.removeItem(at: file)
            if fm.fileExists(atPath: previous.path), !fm.fileExists(atPath: original.path) {
                try? fm.moveItem(at: previous, to: original)
            }
            downloadErrors[app.id] = "Couldn't replace the app: \(error.localizedDescription)"
            return false
        }

        let (custom, turnedOn) = sourceApp.preset(from: app.customization ?? Customization(legacy: app.options))
        library.update(app.id) {
            $0.customization = custom
            $0.source = LibraryApp.SourceLink(sourceURL: sourceApp.sourceURL, sourceName: sourceApp.sourceName,
                                              bundleIdentifier: sourceApp.bundleIdentifier)
        }
        if !turnedOn.isEmpty {
            LogStore.shared.append(level: .info, target: "sources",
                                   message: "\(app.name): turned on \(turnedOn.joined(separator: ", ")) for the update")
        }
        let current = library.apps.first { $0.id == app.id } ?? app
        let ok = await refresher.refresh(current)
        let resigned = (library.apps.first { $0.id == app.id }?.signedAt ?? app.signedAt) != app.signedAt
        if resigned {
            try? fm.removeItem(at: previous)
            LogStore.shared.append(level: .info, target: "sources", message: "Updated \(app.name) to \(version.version)")
        } else {
            // Signing failed: put the old IPA back so refresh keeps working.
            try? fm.removeItem(at: original)
            try? fm.moveItem(at: previous, to: original)
        }
        return ok
    }

    // MARK: Update checks

    /// Refreshes sources and posts one notification per new version found.
    func checkForUpdates(notify: Bool) async {
        await refreshAll(force: true)
        let defaults = UserDefaults.standard
        var notified = Set(defaults.stringArray(forKey: "notifiedUpdates") ?? [])
        var fresh: [String] = []
        for app in library.apps {
            guard let (_, version) = availableUpdate(for: app) else { continue }
            if notified.insert("\(app.originalBundleId)@\(version.version)").inserted {
                fresh.append("\(app.name) \(version.version)")
            }
        }
        defaults.set(Array(notified), forKey: "notifiedUpdates")
        guard !fresh.isEmpty else { return }
        LogStore.shared.append(level: .info, target: "sources", message: "Updates available: \(fresh.joined(separator: ", "))")
        if notify {
            Notifier.post(title: "Updates available", body: fresh.joined(separator: ", "))
        }
    }

    // MARK: signer:// links

    /// signer://source?url=<source URL> adds a source and opens it.
    func handle(_ url: URL) async {
        guard url.host()?.lowercased() == "source" else { return }
        model.selectedTab = .sources
        do {
            let added = try await add(url.absoluteString)
            openRequest = added
        } catch {
            LogStore.shared.append(level: .error, target: "sources", message: "Couldn't add source: \(error.localizedDescription)")
            linkError = error.localizedDescription
        }
    }


    // MARK: Networking

    private func fetch(_ url: URL) async throws -> AltSource {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SourceError.http(http.statusCode)
        }
        let source = try AltSourceParser.parse(data, url: url)
        try? data.write(to: Self.cacheURL(for: url), options: .atomic)
        return source
    }

    static func normalize(_ text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var url = URL(string: text) else { throw SourceError.notASource }
        // altdirect.app/?url=…, sidestore://source?url=…, signer://source?url=…
        if let inner = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "url" })?.value,
            let innerURL = URL(string: inner), innerURL.scheme?.hasPrefix("http") == true {
            url = innerURL
        }
        guard url.scheme == "https" || url.scheme == "http" else { throw SourceError.notASource }
        return url
    }

    // MARK: Persistence

    private static var directory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("sources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var listURL: URL { directory.appendingPathComponent("sources.json") }

    private static func cacheURL(for url: URL) -> URL {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("cache-\(hash.prefix(16)).json")
    }

    private func load() {
        if let data = try? Data(contentsOf: Self.listURL),
           let saved = try? JSONDecoder().decode([URL].self, from: data) {
            urls = saved
        } else if !UserDefaults.standard.bool(forKey: "sourcesSeeded") {
            urls = Self.defaultSources.compactMap(URL.init(string:))
            UserDefaults.standard.set(true, forKey: "sourcesSeeded")
            save()
        }
        // Show the last copy right away; refreshAll replaces it.
        for url in urls {
            if let data = try? Data(contentsOf: Self.cacheURL(for: url)),
               let source = try? AltSourceParser.parse(data, url: url) {
                sources[url] = source
            }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(urls) else { return }
        try? data.write(to: Self.listURL, options: .atomic)
    }
}

/// URLSession download with progress, moved into Signer's inbox.
enum Downloader {
    private final class Box: @unchecked Sendable {
        var observation: NSKeyValueObservation?
    }

    static func download(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("SignerInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let destination = inbox.appendingPathComponent(UUID().uuidString + ".ipa")
        let box = Box()
        defer { box.observation?.invalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: url) { temp, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    continuation.resume(throwing: SourceError.http(http.statusCode))
                    return
                }
                guard let temp else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                    return
                }
                do {
                    try FileManager.default.moveItem(at: temp, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            box.observation = task.progress.observe(\.fractionCompleted) { value, _ in
                progress(value.fractionCompleted)
            }
            task.resume()
        }
    }
}
