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
    /// Latest and pre-release versions, for apps hosted on GitHub.
    @ObservationIgnored let github = GitHubReleases()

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
        // Within one source, prefer the app it came from, else the only one.
        func pick(in url: URL) -> SourceApp? {
            let inSource = matches.filter { $0.sourceURL == url }
            if inSource.count <= 1 { return inSource.first }
            if app.source?.sourceURL == url, let name = app.source?.appName,
               let match = inSource.first(where: { $0.name == name }) {
                return match
            }
            return inSource.first { $0.name == app.name }
        }
        switch app.updateChoice ?? .automatic {
        case .never, .link:
            return nil
        case .source(let url):
            return pick(in: url) ?? matches.first { $0.sourceURL == url }
        case .variant(let url, let name):
            return matches.first { $0.sourceURL == url && $0.name == name }
        case .automatic:
            if let origin = app.source?.sourceURL, matches.contains(where: { $0.sourceURL == origin }) {
                return pick(in: origin)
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
        (app.updateChoice ?? .automatic) == .automatic && app.link == nil
            && sourceApp(for: app) == nil && offers(for: app).count > 1
    }

    /// True when the app's updates come from the link it was downloaded from:
    /// picked explicitly, or automatic with no source to use instead.
    func updatesFromLink(_ app: LibraryApp) -> Bool {
        guard app.link != nil else { return false }
        switch app.updateChoice ?? .automatic {
        case .link: return true
        case .automatic: return sourceApp(for: app) == nil
        case .source, .variant, .never: return false
        }
    }

    func availableUpdate(for app: LibraryApp) -> (app: SourceApp, version: SourceVersion)? {
        guard let source = sourceApp(for: app) else { return nil }
        // On a pre-release, or asked to include them: follow GitHub's releases.
        let installed = app.source?.release
        if app.includePrereleases == true || installed?.prerelease == true {
            if let pair = releases(for: source), pair.latest != nil || pair.prerelease != nil {
                let about = source.versions.first { $0.version == app.version }?.date ?? app.signedAt
                let update = ReleasePicker.update(
                    pair, includePrereleases: app.includePrereleases == true, installed: installed,
                    installedVersion: app.version, fallbackDate: about)
                return update.map { (source, sourceVersion($0, of: source, label: $0.updateLabel)) }
            }
            // Without GitHub's answer the source's version could be older than the pre-release.
            if installed?.prerelease == true { return nil }
        }
        guard let latest = source.latest, latest.isNewer(than: app) else { return nil }
        return (source, latest)
    }

    // MARK: GitHub releases

    /// "owner/repo" for apps whose IPA is a GitHub release file.
    func githubRepo(for app: SourceApp) -> String? {
        app.versions.lazy.compactMap { ReleasePicker.parts(of: $0.downloadURL)?.repo }.first
    }

    /// Latest and Pre-release, once GitHub has answered.
    func releases(for app: SourceApp) -> ReleasePicker.Pair? {
        guard let parts = app.versions.lazy.compactMap({ ReleasePicker.parts(of: $0.downloadURL) }).first,
              let all = github.releases(parts.repo) else { return nil }
        return ReleasePicker.pair(all, like: parts.file)
    }

    func loadReleases(for app: SourceApp, maxAge: TimeInterval = 30 * 60) async {
        guard let repo = githubRepo(for: app) else { return }
        await github.load(repo, maxAge: maxAge)
    }

    func isPrerelease(_ version: SourceVersion) -> Bool {
        guard let parts = ReleasePicker.parts(of: version.downloadURL) else { return false }
        return github.releases(parts.repo)?.first { $0.tag == parts.tag }?.prerelease == true
    }

    /// A release as something Get and Update can download.
    func sourceVersion(_ build: ReleaseBuild, of app: SourceApp, label: String? = nil) -> SourceVersion {
        let known = app.versions.first { $0.downloadURL == build.url }
        return SourceVersion(version: label ?? build.title, buildVersion: nil, date: build.date, notes: build.notes,
                             downloadURL: build.url, size: build.size,
                             minOSVersion: known?.minOSVersion, maxOSVersion: known?.maxOSVersion)
    }

    /// Remembers which release a download is, so later updates compare with it.
    private func mark(_ version: SourceVersion, of app: SourceApp) -> ReleaseMark? {
        guard let parts = ReleasePicker.parts(of: version.downloadURL) else { return nil }
        let pair = releases(for: app)
        let build = [pair?.prerelease, pair?.latest].compactMap { $0 }.first { $0.url == version.downloadURL }
        return ReleaseMark(tag: parts.tag, date: build?.date ?? version.date, prerelease: isPrerelease(version))
    }

    func setIncludePrereleases(_ app: LibraryApp, _ on: Bool) {
        library.update(app.id) { $0.includePrereleases = on ? true : nil }
        if on, let source = sourceApp(for: app) { Task { await loadReleases(for: source) } }
    }

    /// Asks GitHub about the library apps that follow its releases.
    private func checkReleases(maxAge: TimeInterval) async {
        for app in library.apps where app.includePrereleases == true || app.source?.release?.prerelease == true {
            if let source = sourceApp(for: app) { await loadReleases(for: source, maxAge: maxAge) }
        }
    }

    /// An update from either a source or the app's link.
    struct PendingUpdate {
        enum Kind { case source(SourceApp, SourceVersion), link(URL) }
        var kind: Kind
        /// Version for sources; links can't know theirs before downloading.
        var label: String
    }

    func pendingUpdate(for app: LibraryApp) -> PendingUpdate? {
        if let (source, version) = availableUpdate(for: app) {
            return PendingUpdate(kind: .source(source, version), label: version.version)
        }
        if updatesFromLink(app), linkChanged.contains(app.id), let url = app.link?.url {
            return PendingUpdate(kind: .link(url), label: "New Build")
        }
        return nil
    }

    // MARK: Link updates

    /// Library apps whose link now serves a different file.
    private(set) var linkChanged: Set<String> = []
    /// Fingerprints taken right when a link download finished, keyed by link,
    /// so the first check has something to compare against.
    @ObservationIgnored private var linkBaselines: [String: String] = [:]

    /// Asks each link-updated app's server what it serves now, without
    /// downloading the file.
    func checkLinks() async {
        let apps = library.apps.filter { updatesFromLink($0) }
        await withTaskGroup(of: (String, String?).self) { group in
            for app in apps {
                guard let url = app.link?.url else { continue }
                group.addTask { (app.id, await Self.fingerprint(url)) }
            }
            for await (id, fingerprint) in group {
                guard let fingerprint, let app = library.apps.first(where: { $0.id == id }),
                      let link = app.link else { continue }
                if let stored = link.fingerprint ?? linkBaselines[link.url.absoluteString] {
                    if link.fingerprint == nil {
                        library.update(id) { $0.link?.fingerprint = stored }
                    }
                    if stored != fingerprint { linkChanged.insert(id) } else { linkChanged.remove(id) }
                } else {
                    // First check: remember what it serves now.
                    library.update(id) { $0.link?.fingerprint = fingerprint }
                }
            }
        }
    }

    /// Final URL (without query, which is often a short-lived signature),
    /// ETag, Last-Modified and size of what a link serves. Asks for one byte
    /// and stops reading, so nothing big is downloaded.
    nonisolated static func fingerprint(_ url: URL) async -> String? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request) else { return nil }
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        var final = http.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        final?.query = nil
        let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.map(String.init)
            ?? (http.expectedContentLength > 0 ? String(http.expectedContentLength) : "")
        return [final?.string ?? "", http.value(forHTTPHeaderField: "ETag") ?? "",
                http.value(forHTTPHeaderField: "Last-Modified") ?? "", total].joined(separator: "|")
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

    /// Downloads a source without adding it (Import Sources' check).
    func check(_ url: URL) async -> Result<AltSource, Error> {
        do { return .success(try await fetch(url)) } catch { return .failure(error) }
    }

    /// Adds sources that were already checked, in one save.
    func add(checked: [(URL, AltSource)]) {
        for (url, source) in checked where !urls.contains(url) {
            urls.append(url)
            sources[url] = source
            errors[url] = nil
        }
        save()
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
            group.addTask { await self.checkLinks() }
        }
        await checkReleases(maxAge: force ? 5 * 60 : 30 * 60)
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
            downloadURL: version.downloadURL, iconURL: app.iconURL, expectedBytes: version.size,
            release: mark(version, of: app)))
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
        guard let job = updateJob(for: app), !isDownloading(app.id), !refresher.isRefreshing(app) else { return false }
        downloadErrors[app.id] = nil
        queue.start(job)
        return true
    }

    private func updateJob(for app: LibraryApp) -> DownloadJob? {
        guard let update = pendingUpdate(for: app) else { return nil }
        switch update.kind {
        case .source(let sourceApp, let version):
            return DownloadJob(
                id: UUID().uuidString, kind: .update, key: app.id, appName: app.name, version: version.version,
                sourceURL: sourceApp.sourceURL, bundleIdentifier: sourceApp.bundleIdentifier,
                downloadURL: version.downloadURL, iconURL: sourceApp.iconURL, expectedBytes: version.size,
                release: mark(version, of: sourceApp))
        case .link(let url):
            return DownloadJob(
                id: UUID().uuidString, kind: .update, key: app.id, appName: app.name, version: update.label,
                sourceURL: url, bundleIdentifier: app.originalBundleId,
                downloadURL: url, iconURL: nil, expectedBytes: nil)
        }
    }

    // MARK: Auto-update

    /// Starts update downloads for apps set to update automatically (respects
    /// Wi-Fi only). Finished downloads continue like a manual update.
    @discardableResult
    func startAutoUpdates() -> [DownloadJob] {
        if autoUpdateWiFiOnly && !NetworkStatus.shared.onWiFi { return [] }
        var started: [DownloadJob] = []
        for app in library.apps where app.autoUpdate == true {
            guard readyJob(forKey: app.id) == nil, !isDownloading(app.id), !refresher.isRefreshing(app),
                  var job = updateJob(for: app) else { continue }
            job.automatic = true
            started.append(queue.start(job))
            LogStore.shared.append(level: .info, target: "sources", message: "Auto-update: downloading \(app.name) \(job.version)")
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
            let sourceApp = sourceApp(forJob: taken)
            if await finishUpdate(app, file: file, sourceApp: sourceApp, version: taken.version, release: taken.release,
                                  interactive: false) {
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
                              release: ReleaseMark? = nil, interactive: Bool = true) async -> Bool {
        let fm = FileManager.default
        let folder = library.folder(for: app)
        let original = folder.appendingPathComponent("original.ipa")
        let previous = folder.appendingPathComponent("original.ipa.previous")

        // A link download: make sure it's really a different build of the same app.
        let fromLink = sourceApp == nil && app.link != nil
        if fromLink {
            if let problem = await Self.linkProblem(file, original: original, app: app) {
                try? fm.removeItem(at: file)
                linkChanged.remove(app.id)
                if let url = app.link?.url, let now = await Self.fingerprint(url) {
                    library.update(app.id) { $0.link?.fingerprint = now }
                }
                downloadErrors[app.id] = problem
                LogStore.shared.append(level: .info, target: "sources", message: "\(app.name): \(problem)")
                return false
            }
        }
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
                                                  bundleIdentifier: sourceApp.bundleIdentifier,
                                                  appName: sourceApp.name, release: release)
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
            if fromLink, let url = app.link?.url {
                let now = await Self.fingerprint(url)
                library.update(app.id) { $0.link?.fingerprint = now }
                linkChanged.remove(app.id)
            }
            let newVersion = library.apps.first { $0.id == app.id }?.version ?? version
            LogStore.shared.append(level: installed ? .info : .warn, target: "sources",
                                   message: installed ? "Updated \(app.name) to \(newVersion)"
                                                      : "Signed \(app.name) \(newVersion), but it isn't installed yet")
        } else {
            // Signing failed: put the old IPA back so refresh keeps working.
            try? fm.removeItem(at: original)
            try? fm.moveItem(at: previous, to: original)
            library.update(app.id) { $0.source = app.source }
        }
        return resigned && installed
    }

    /// The source entry a download came from (nil for links).
    private func sourceApp(forJob job: DownloadJob) -> SourceApp? {
        let candidates = (appsByBundle[job.bundleIdentifier.lowercased()] ?? []).filter { $0.sourceURL == job.sourceURL }
        if job.kind == .update, let app = library.apps.first(where: { $0.id == job.key }),
           let chosen = sourceApp(for: app), chosen.sourceURL == job.sourceURL {
            return chosen
        }
        return candidates.first { $0.name == job.appName } ?? candidates.first
    }

    /// Why a link download shouldn't replace the app, or nil if it should.
    nonisolated private static func linkProblem(_ file: URL, original: URL, app: LibraryApp) async -> String? {
        await Task.detached(priority: .userInitiated) { () -> String? in
            guard let info = try? inspectIpa(path: file.path) else {
                return "The link didn't download an IPA this time."
            }
            if info.bundleId.caseInsensitiveCompare(app.originalBundleId) != .orderedSame {
                return "The link now has a different app (\(info.bundleId)), so it wasn't installed."
            }
            if let new = info.version, let current = app.version,
               new.compare(current, options: .numeric) == .orderedAscending {
                return "The link has an older version (\(new)), so it wasn't installed."
            }
            if Self.sameFile(file, original) { return "Already up to date." }
            return nil
        }.value
    }

    nonisolated private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let sizeA = (try? fm.attributesOfItem(atPath: a.path))?[.size] as? Int64,
              let sizeB = (try? fm.attributesOfItem(atPath: b.path))?[.size] as? Int64, sizeA == sizeB,
              let handleA = try? FileHandle(forReadingFrom: a), let handleB = try? FileHandle(forReadingFrom: b) else {
            return false
        }
        defer { try? handleA.close(); try? handleB.close() }
        while true {
            let chunkA = (try? handleA.read(upToCount: 1 << 20)) ?? nil
            let chunkB = (try? handleB.read(upToCount: 1 << 20)) ?? nil
            if chunkA != chunkB { return false }
            if chunkA == nil || chunkA?.isEmpty == true { return true }
        }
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
        let sourceApp = sourceApp(forJob: job)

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
                bundleIdentifier: job.bundleIdentifier,
                appName: sourceApp?.name ?? job.appName,
                release: job.release)
            model.selectedTab = .import
            await signer.loadFromSource(file, preset: preset, turnedOn: turnedOn, source: link)
        case .update:
            guard let app = library.apps.first(where: { $0.id == job.key }) else {
                queue.remove(jobID) // the app was removed from the library
                return
            }
            guard !refresher.isRefreshing(app), let (job, file) = queue.take(jobID) else { return }
            model.selectedTab = .apps
            await finishUpdate(app, file: file, sourceApp: sourceApp, version: job.version, release: job.release)
        case .link:
            guard !signer.isBusy else {
                model.selectedTab = .import // stays in the downloads list as ready
                return
            }
            guard let (job, file) = queue.take(jobID) else { return }
            let link = job.downloadURL
            Task { [weak self] in
                if let print = await Self.fingerprint(link) { self?.linkBaselines[link.absoluteString] = print }
            }
            model.selectedTab = .import
            await signer.loadDownloaded(file, link: link)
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
            guard let update = pendingUpdate(for: app) else { continue }
            let marker: String
            if case .link = update.kind { marker = "\(app.originalBundleId)@link:\(app.link?.fingerprint ?? "")" }
            else { marker = "\(app.originalBundleId)@\(update.label)" }
            if notified.insert(marker).inserted {
                fresh.append(update.label == "New Build" ? "\(app.name) (new build)" : "\(app.name) \(update.label)")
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
