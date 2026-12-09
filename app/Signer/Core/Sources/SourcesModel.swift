import CryptoKit
import Foundation
import Observation
import UIKit
import UserNotifications

/// AltStore/SideStore sources: the list, their apps, downloads, and updates
/// for library apps that a source also offers.
@MainActor
@Observable
final class SourcesModel {
    static let defaultSources = [
        "https://raw.githubusercontent.com/llamajose/ipa-source/main/source.json",
        "https://github.com/minh-ton/reynard-browser/releases/download/0.0.1-a1/source.json",
    ]

    private(set) var urls: [URL] = [] { didSet { rebuildIndex() } }
    private(set) var sources: [URL: AltSource] = [:] { didSet { rebuildIndex() } }

    // Built once per change to `sources`, so views never sort or scan on redraw.
    /// Every app from every source, sorted by name.
    private(set) var allApps: [SourceApp] = []
    /// Newest first, apps with a date only.
    private(set) var recentlyAdded: [SourceApp] = []
    /// Categories used by at least one app, sorted.
    private(set) var categories: [String] = []
    private var appsByID: [String: SourceApp] = [:]
    private var appsByBundle: [String: [SourceApp]] = [:]
    private(set) var errors: [URL: String] = [:]
    private(set) var loading: Set<URL> = []
    private(set) var downloadErrors: [String: String] = [:]
    /// Background downloads (keep going when Signer is in the background).
    @ObservationIgnored let queue = DownloadQueue()

    /// Progress of running downloads, keyed by SourceApp.id (new installs)
    /// or LibraryApp.id (updates).
    var downloads: [String: Double] {
        var result: [String: Double] = [:]
        for job in queue.jobs where job.state == .downloading {
            result[job.key] = queue.fraction(job)
        }
        return result
    }

    /// Keys with a running download. Only reads the job list, so a view that
    /// checks this doesn't redraw on every progress tick.
    var activeDownloadKeys: Set<String> {
        Set(queue.jobs.lazy.filter { $0.state == .downloading }.map(\.key))
    }

    func isDownloading(_ key: String) -> Bool {
        queue.jobs.contains { $0.key == key && $0.state == .downloading }
    }

    /// Progress for one key. Reading it redraws on progress ticks, so check
    /// `isDownloading` first.
    func downloadFraction(_ key: String) -> Double? {
        guard let job = queue.jobs.first(where: { $0.key == key && $0.state == .downloading }) else { return nil }
        return queue.fraction(job)
    }

    /// A finished download waiting to be signed, for an app or library app.
    func readyJob(forKey key: String) -> DownloadJob? {
        queue.jobs.first { $0.key == key && $0.state == .ready }
    }
    /// Set when a signer:// link added a source, so the Sources tab can open it.
    var openRequest: URL?
    /// Error from the last signer:// link, shown as an alert.
    var linkError: String?
    /// Set to a SourceApp.id to open that app's page on the Sources tab.
    var openAppRequest: String?
    /// Auto-update only downloads on Wi-Fi.
    var autoUpdateWiFiOnly: Bool = UserDefaults.standard.object(forKey: "autoUpdateWiFiOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdateWiFiOnly, forKey: "autoUpdateWiFiOnly") }
    }
    @ObservationIgnored private var runningAutoUpdate = false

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
        queue.onReady = { [weak self] job in self?.downloadReady(job) }
        queue.onFailed = { [weak self] job, message in self?.downloadFailed(job, message) }
    }

    // MARK: Queries

    private func rebuildIndex() {
        let apps = urls.compactMap { sources[$0] }.flatMap(\.apps)
        allApps = apps.sorted { $0.sortName < $1.sortName }
        recentlyAdded = apps.filter { $0.addedDate != nil }
            .sorted { ($0.addedDate ?? .distantPast) > ($1.addedDate ?? .distantPast) }
        categories = Array(Set(apps.compactMap(\.category))).sorted()
        var byID: [String: SourceApp] = [:]
        var byBundle: [String: [SourceApp]] = [:]
        for app in apps {
            byID[app.id] = app
            byBundle[app.bundleIdentifier.lowercased(), default: []].append(app)
        }
        appsByID = byID
        appsByBundle = byBundle
    }

    /// Opens StikDebug's page if a source has it; otherwise the Sources tab.
    func showStikDebug() {
        model.selectedTab = .sources
        openAppRequest = appsByBundle[JITLauncher.stikDebugBundleId.lowercased()]?.first?.id
    }

    func app(withID id: String) -> SourceApp? {
        appsByID[id]
    }

    /// The library copy of a source app, matched on the original bundle ID.
    func libraryApp(for app: SourceApp) -> LibraryApp? {
        library.apps.first { $0.originalBundleId.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame }
    }

    /// Every source entry for a library app's bundle ID, in source order.
    func offers(for app: LibraryApp) -> [SourceApp] {
        appsByBundle[app.originalBundleId.lowercased()] ?? []
    }

    /// The one source a library app updates from. Never mixes sources: with
    /// `.automatic` it's the source the app came from, or the only source
    /// offering it; if several offer it and none is its origin, nothing until
    /// the user picks one.
    func sourceApp(for app: LibraryApp) -> SourceApp? {
        let matches = offers(for: app)
        switch app.updateChoice ?? .automatic {
        case .never:
            return nil
        case .source(let url):
            return matches.first { $0.sourceURL == url }
        case .automatic:
            if let origin = app.source?.sourceURL, let match = matches.first(where: { $0.sourceURL == origin }) {
                return match
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    func setUpdateSource(_ app: LibraryApp, to choice: LibraryApp.UpdateChoice) {
        library.update(app.id) { $0.updateChoice = choice == .automatic ? nil : choice }
    }

    /// True when this source entry is the one the library app updates from.
    func isUpdateSource(_ entry: SourceApp, for app: LibraryApp) -> Bool {
        sourceApp(for: app)?.id == entry.id
    }

    /// True when several sources offer the app and Signer won't guess which to use.
    func needsUpdateSourceChoice(_ app: LibraryApp) -> Bool {
        (app.updateChoice ?? .automatic) == .automatic && sourceApp(for: app) == nil && offers(for: app).count > 1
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

    /// Starts a background download; when it finishes the IPA opens on the
    /// Import tab with the source's requested capabilities already on.
    func get(_ app: SourceApp, version: SourceVersion) async {
        if let ready = readyJob(forKey: app.id), ready.version == version.version {
            await process(jobID: ready.id)
            return
        }
        downloadErrors[app.id] = nil
        queue.start(DownloadJob(
            id: UUID().uuidString, kind: .get, key: app.id, appName: app.name, version: version.version,
            sourceURL: app.sourceURL, bundleIdentifier: app.bundleIdentifier,
            downloadURL: version.downloadURL, iconURL: app.iconURL, expectedBytes: version.size))
    }

    func isUpdating(_ app: LibraryApp) -> Bool { isDownloading(app.id) }

    /// Downloads an IPA from any direct link in the background; when it's done
    /// it opens on the Import tab like a picked file.
    @discardableResult
    func download(link text: String) throws -> DownloadJob {
        let url = try Self.ipaLink(text)
        var name = url.deletingPathExtension().lastPathComponent.removingPercentEncoding
            ?? url.deletingPathExtension().lastPathComponent
        if name.isEmpty || name == "/" { name = url.host() ?? "IPA" }
        let key = "link:" + url.absoluteString
        return queue.start(DownloadJob(
            id: UUID().uuidString, kind: .link, key: key, appName: name, version: url.host() ?? "",
            sourceURL: url, bundleIdentifier: "", downloadURL: url, iconURL: nil, expectedBytes: nil))
    }

    /// Accepts http(s) links; turns share links that point at a web page into
    /// direct downloads where the host supports it.
    static func ipaLink(_ text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(), !host.isEmpty else {
            throw LinkError.invalid
        }
        if host.hasSuffix("dropbox.com") {
            var items = (components.queryItems ?? []).filter { $0.name != "dl" }
            items.append(URLQueryItem(name: "dl", value: "1"))
            components.queryItems = items
        }
        guard let url = components.url else { throw LinkError.invalid }
        return url
    }

    enum LinkError: LocalizedError {
        case invalid
        var errorDescription: String? { "That isn't a valid http(s) link." }
    }

    /// Downloads the newest version in the background; when it's done it
    /// replaces the app's original IPA and re-signs + reinstalls it with the
    /// app's saved settings (tweaks and icon included).
    @discardableResult
    func update(_ app: LibraryApp) async -> Bool {
        if let ready = readyJob(forKey: app.id) {
            await process(jobID: ready.id)
            return true
        }
        guard let (sourceApp, version) = availableUpdate(for: app),
              downloads[app.id] == nil, !refresher.isRefreshing(app) else { return false }
        downloadErrors[app.id] = nil
        queue.start(DownloadJob(
            id: UUID().uuidString, kind: .update, key: app.id, appName: app.name, version: version.version,
            sourceURL: sourceApp.sourceURL, bundleIdentifier: sourceApp.bundleIdentifier,
            downloadURL: version.downloadURL, iconURL: sourceApp.iconURL, expectedBytes: version.size))
        return true
    }

    // MARK: Auto-update

    /// Starts update downloads for apps set to update automatically (respects
    /// Wi-Fi only). Finished downloads continue like a manual update.
    @discardableResult
    func startAutoUpdates() -> [DownloadJob] {
        if autoUpdateWiFiOnly && !NetworkStatus.shared.onWiFi { return [] }
        var started: [DownloadJob] = []
        for app in library.apps where app.autoUpdate == true {
            guard readyJob(forKey: app.id) == nil, downloads[app.id] == nil, !refresher.isRefreshing(app),
                  let (sourceApp, version) = availableUpdate(for: app) else { continue }
            var job = DownloadJob(
                id: UUID().uuidString, kind: .update, key: app.id, appName: app.name, version: version.version,
                sourceURL: sourceApp.sourceURL, bundleIdentifier: sourceApp.bundleIdentifier,
                downloadURL: version.downloadURL, iconURL: sourceApp.iconURL, expectedBytes: version.size)
            job.automatic = true
            started.append(queue.start(job))
            LogStore.shared.append(level: .info, target: "sources", message: "Auto-update: downloading \(app.name) \(version.version)")
        }
        return started
    }

    /// For background refresh: check sources, download, re-sign and install
    /// auto-updates within the time iOS gives. Anything that can't finish
    /// (no LocalDevVPN, out of time, big download) gets a "ready" notification.
    func runAutoUpdates(deadline: Date) async -> (updated: [String], waiting: [String]) {
        await refreshAll(force: true)
        runningAutoUpdate = true
        defer { runningAutoUpdate = false }
        let jobs = startAutoUpdates()
        var updated: [String] = []
        var waiting: [String] = []
        for started in jobs {
            while Date() < deadline, !Task.isCancelled, queue.job(started.id)?.state == .downloading {
                try? await Task.sleep(for: .seconds(2))
            }
            guard let job = queue.job(started.id) else { continue }
            guard job.state == .ready else {
                if job.state == .downloading { waiting.append(job.appName) }
                continue
            }
            guard Date() < deadline, !Task.isCancelled, await refresher.readyForUnattendedInstall(),
                  let app = library.apps.first(where: { $0.id == job.key }) else {
                waiting.append(job.appName)
                notifyReady(job)
                continue
            }
            guard let (taken, file) = queue.take(job.id) else { continue }
            let sourceApp = allApps.first {
                $0.sourceURL == taken.sourceURL
                    && $0.bundleIdentifier.caseInsensitiveCompare(taken.bundleIdentifier) == .orderedSame
            }
            if await finishUpdate(app, file: file, sourceApp: sourceApp, version: taken.version, interactive: false) {
                updated.append("\(app.name) \(taken.version)")
            } else {
                waiting.append(app.name)
            }
        }
        return (updated, waiting)
    }

    private func notifyReady(_ job: DownloadJob) {
        notify("\(job.appName) \(job.version) is ready to install", body: "Tap to continue in Signer.", jobID: job.id)
    }

    /// Swaps a downloaded update in as the original IPA, re-signs and reinstalls.
    /// True when it was re-signed and installed.
    @discardableResult
    private func finishUpdate(_ app: LibraryApp, file: URL, sourceApp: SourceApp?, version: String,
                              interactive: Bool = true) async -> Bool {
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

        let saved = app.customization ?? Customization(legacy: app.options)
        let (custom, turnedOn) = sourceApp?.preset(from: saved) ?? (saved, [])
        library.update(app.id) {
            $0.customization = custom
            if let sourceApp {
                $0.source = LibraryApp.SourceLink(sourceURL: sourceApp.sourceURL, sourceName: sourceApp.sourceName,
                                                  bundleIdentifier: sourceApp.bundleIdentifier)
            }
        }
        if !turnedOn.isEmpty {
            LogStore.shared.append(level: .info, target: "sources",
                                   message: "\(app.name): turned on \(turnedOn.joined(separator: ", ")) for the update")
        }
        let current = library.apps.first { $0.id == app.id } ?? app
        let installed = await refresher.refresh(current, interactive: interactive)
        let resigned = (library.apps.first { $0.id == app.id }?.signedAt ?? app.signedAt) != app.signedAt
        if resigned {
            try? fm.removeItem(at: previous)
            LogStore.shared.append(level: .info, target: "sources", message: "Updated \(app.name) to \(version)")
        } else {
            // Signing failed: put the old IPA back so refresh keeps working.
            try? fm.removeItem(at: original)
            try? fm.moveItem(at: previous, to: original)
        }
        return resigned && installed
    }

    // MARK: Finished downloads

    private func downloadReady(_ job: DownloadJob) {
        // Background auto-update finishes these itself.
        if runningAutoUpdate, job.automatic == true { return }
        if UIApplication.shared.applicationState == .active {
            Task { await process(jobID: job.id) }
        } else {
            let title = switch job.kind {
            case .get: "\(job.appName) \(job.version) is ready to sign"
            case .update: "\(job.appName) \(job.version) is ready to install"
            case .link: "\(job.appName) is downloaded and ready to sign"
            }
            notify(title, body: "Tap to continue in Signer.", jobID: job.id)
        }
    }

    private func downloadFailed(_ job: DownloadJob, _ message: String) {
        downloadErrors[job.key] = "Download failed: \(message)"
        LogStore.shared.append(level: .warn, target: "sources", message: "\(job.appName) download failed: \(message)")
        if UIApplication.shared.applicationState != .active {
            notify("\(job.appName) download failed", body: message, jobID: nil)
        }
    }

    /// Continues a finished download: opens Customize (get) or re-signs and
    /// reinstalls (update). Needs Signer in the foreground.
    func process(jobID: String) async {
        // Opened from a notification: give the app a moment to become active.
        for _ in 0..<30 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard UIApplication.shared.applicationState == .active,
              let job = queue.job(jobID), job.state == .ready else { return }
        let sourceApp = allApps.first {
            $0.sourceURL == job.sourceURL
                && $0.bundleIdentifier.caseInsensitiveCompare(job.bundleIdentifier) == .orderedSame
        }

        switch job.kind {
        case .get:
            guard !signer.isBusy else {
                model.selectedTab = .sources // stays in Downloads as ready
                return
            }
            guard let (job, file) = queue.take(jobID) else { return }
            let existing = library.apps.first {
                $0.originalBundleId.caseInsensitiveCompare(job.bundleIdentifier) == .orderedSame
            }
            let base = existing?.customization ?? Customization()
            let (preset, turnedOn) = sourceApp?.preset(from: base) ?? (base, [])
            let link = LibraryApp.SourceLink(
                sourceURL: job.sourceURL,
                sourceName: sourceApp?.sourceName ?? sources[job.sourceURL]?.name ?? "Source",
                bundleIdentifier: job.bundleIdentifier)
            model.selectedTab = .import
            await signer.loadFromSource(file, preset: preset, turnedOn: turnedOn, source: link)
        case .update:
            guard let app = library.apps.first(where: { $0.id == job.key }) else {
                queue.remove(jobID) // the app was removed from the library
                return
            }
            guard !refresher.isRefreshing(app), let (job, file) = queue.take(jobID) else { return }
            model.selectedTab = .apps
            await finishUpdate(app, file: file, sourceApp: sourceApp, version: job.version)
        case .link:
            guard !signer.isBusy else {
                model.selectedTab = .import // stays in the downloads list as ready
                return
            }
            guard let (_, file) = queue.take(jobID) else { return }
            model.selectedTab = .import
            await signer.loadDownloaded(file)
        }
    }

    private func notify(_ title: String, body: String, jobID: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let jobID { content.userInfo = ["downloadJob": jobID] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: jobID ?? UUID().uuidString, content: content, trigger: nil))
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
    /// Also signer://install?url=<ipa link> to download and sign an IPA.
    func handle(_ url: URL) async {
        // signer://download?id=<job> from the Live Activity.
        if url.host()?.lowercased() == "download" {
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "id" }?.value
            if let id, let job = queue.job(id), job.state == .ready {
                await process(jobID: id)
            } else if let id, queue.job(id)?.kind == .link {
                model.selectedTab = .import
            } else {
                model.selectedTab = .sources
            }
            return
        }
        if url.host()?.lowercased() == "install" {
            model.selectedTab = .import
            let link = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "url" }?.value ?? ""
            do {
                try download(link: link)
            } catch {
                linkError = error.localizedDescription
            }
            return
        }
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
        // Big sources take a while to parse; keep it off the main thread.
        let source = try await Task.detached(priority: .userInitiated) {
            try AltSourceParser.parse(data, url: url)
        }.value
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

    nonisolated private static var directory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("sources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var listURL: URL { directory.appendingPathComponent("sources.json") }

    nonisolated private static func cacheURL(for url: URL) -> URL {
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
        // Show the last copy as soon as it's parsed (off the main thread);
        // refreshAll replaces it.
        let saved = urls
        Task {
            let cached = await Task.detached(priority: .userInitiated) {
                saved.compactMap { url -> (URL, AltSource)? in
                    guard let data = try? Data(contentsOf: Self.cacheURL(for: url)),
                          let source = try? AltSourceParser.parse(data, url: url) else { return nil }
                    return (url, source)
                }
            }.value
            var merged = sources
            for (url, source) in cached where merged[url] == nil && urls.contains(url) { merged[url] = source }
            sources = merged
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(urls) else { return }
        try? data.write(to: Self.listURL, options: .atomic)
    }
}
