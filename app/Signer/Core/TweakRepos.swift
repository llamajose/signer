import Foundation
import Observation

/// A package as listed by one repo.
struct RepoListing: Identifiable, Hashable {
    let repoUrl: String
    let repoName: String
    let package: RepoPackage
    var id: String { repoUrl + "#" + package.id }

    static func == (a: RepoListing, b: RepoListing) -> Bool { a.id == b.id && a.package.version == b.package.version }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Cydia/Sileo repos the user browses for tweaks.
@MainActor @Observable
final class TweakRepos {
    static let shared = TweakRepos()

    static let defaultRepos = [
        "https://havoc.app",
        "https://repo.chariz.com",
        "https://opa334.github.io",
        "https://poomsmart.github.io/repo",
        "https://level3tjg.me/repo",
    ]

    /// Tweaks checked to load into any app and still do something inside a
    /// single sideloaded app (their filter is UIKit, not a system process).
    static let anyApp: Set<String> = [
        "com.ps.cahighfps",                     // 120 Hz in apps capped at 60
        "com.mikey820.pleasedontstopthemusic",  // app won't pause your music
        "com.dvntm.showmytouches",              // shows taps on screen
        "abdullah.nslogviewer",                 // in-app log console
        "com.level3tjg.adaptivescrollbar",      // scroll bar follows your thumb
        "com.foxfort.deluminator",              // dark mode for web content
        "com.foxfort.dimage",                   // dims bright images
        "eg.anubistweaks.neatmenu",             // trims the text menu
        "com.lclrc.hammerit",                   // text tools + translate in the menu
        "jp.r-plus.anykeytrackpad",             // keyboard trackpad from any key
        "com.ps.smoothkb",                      // keyboard fade animation
        "com.ps.smoothcursorios13",             // smooth text cursor
        "com.ps.emozoom",                       // bigger emoji on the keyboard
    ]

    /// Dependencies the injector already covers (hooking runtime, OS) or that
    /// mean nothing inside an app.
    private static let provided: Set<String> = [
        "firmware", "mobilesubstrate", "ellekit", "com.ex.substitute", "com.ex.libsubstitute",
        "org.coolstar.libhooker", "coreutils", "bash", "dpkg", "apt", "cydia", "sileo", "zip", "unzip",
        "com.saurik.substrate.safemode", "firmware-sbin",
    ]

    /// Dependencies that only work on a jailbroken system.
    private static let systemOnly: [String: String] = [
        "preferenceloader": "Its settings page lives in the Settings app, so it won't show up. The tweak uses its defaults.",
        "com.rpetrich.rocketbootstrap": "RocketBootstrap needs a jailbreak; features that talk to other processes won't work.",
        "com.anemonetheming.anemone": "Anemone/SnowBoard theming needs a jailbreak.",
        "com.spark.snowboard": "Anemone/SnowBoard theming needs a jailbreak.",
    ]

    private(set) var urls: [String]
    private(set) var indexes: [String: RepoIndex] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading: Set<String> = []
    private var loadedAt: [String: Date] = [:]

    private static let key = "tweakRepos"

    init() {
        urls = UserDefaults.standard.stringArray(forKey: Self.key) ?? Self.defaultRepos
    }

    private func save() { UserDefaults.standard.set(urls, forKey: Self.key) }

    func name(of url: String) -> String {
        indexes[url]?.name ?? URL(string: url)?.host() ?? url
    }

    /// Every package from every loaded repo.
    var listings: [RepoListing] {
        urls.flatMap { url -> [RepoListing] in
            guard let index = indexes[url] else { return [] }
            let name = name(of: url)
            return index.packages.map { RepoListing(repoUrl: url, repoName: name, package: $0) }
        }
        .sorted { $0.package.name.localizedCaseInsensitiveCompare($1.package.name) == .orderedAscending }
    }

    var isLoading: Bool { !loading.isEmpty }

    // MARK: Loading

    func loadAll(force: Bool = false) async {
        let stale = urls.filter { url in
            force || indexes[url] == nil || (loadedAt[url].map { Date().timeIntervalSince($0) > 3600 } ?? true)
        }
        await withTaskGroup(of: Void.self) { group in
            for url in stale where !loading.contains(url) {
                group.addTask { await self.load(url) }
            }
        }
    }

    func load(_ url: String) async {
        loading.insert(url)
        errors[url] = nil
        do {
            indexes[url] = try await fetchRepo(url: url)
            loadedAt[url] = Date()
        } catch {
            errors[url] = PortalModel.message(for: error) ?? error.localizedDescription
        }
        loading.remove(url)
    }

    // MARK: Editing

    /// Fetches the repo first, so only working repos get added.
    func add(_ raw: String) async throws {
        let index = try await fetchRepo(url: raw)
        if !urls.contains(index.url) {
            urls.append(index.url)
            save()
        }
        indexes[index.url] = index
        loadedAt[index.url] = Date()
        errors[index.url] = nil
    }

    func remove(_ url: String) {
        urls.removeAll { $0 == url }
        indexes[url] = nil
        errors[url] = nil
        save()
    }

    func restoreDefaults() {
        for url in Self.defaultRepos where !urls.contains(url) { urls.append(url) }
        save()
    }

    // MARK: Adding a package

    struct Download {
        var tweaks: [TweakFile]
        var notes: [String]
    }

    /// Downloads a package plus the libraries it needs, and checks what it targets.
    func download(_ listing: RepoListing, for bundleId: String) async throws -> Download {
        var notes: [String] = []
        var chosen: [RepoListing] = [listing]
        var seen: Set<String> = [listing.package.id]
        var queue: [(RepoListing, Int)] = [(listing, 0)]

        while !queue.isEmpty {
            let (current, depth) = queue.removeFirst()
            for group in current.package.depends {
                if group.contains(where: { Self.provided.contains($0) || $0.hasPrefix("cy+") || seen.contains($0) }) {
                    continue
                }
                if let note = group.lazy.compactMap({ Self.systemOnly[$0] }).first {
                    if !notes.contains(note) { notes.append(note) }
                    continue
                }
                guard let found = group.lazy.compactMap({ self.find($0, preferring: current.repoUrl) }).first else {
                    notes.append("\(current.package.name) needs \(group.joined(separator: " or ")), which isn't on your repos. Add that library yourself if the tweak doesn't load.")
                    continue
                }
                seen.insert(found.package.id)
                chosen.append(found)
                if depth < 4 { queue.append((found, depth + 1)) }
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignerTweaks/\(UUID().uuidString)", isDirectory: true)
        var tweaks: [TweakFile] = []
        for item in chosen {
            let path = try await downloadRepoPackage(repoUrl: item.repoUrl, filename: item.package.filename,
                                                     destDir: dir.appendingPathComponent(item.package.id).path)
            tweaks.append(TweakFile(path: path, name: "\(item.package.name) \(item.package.version).deb"))
        }
        if chosen.count > 1 {
            notes.insert("Also added: " + chosen.dropFirst().map(\.package.name).joined(separator: ", ") + ".", at: 0)
        }

        if let main = tweaks.first, let targets = try? tweakTargets(debPath: main.path), !targets.isEmpty,
           !targets.contains(bundleId), !targets.contains(where: { $0.caseInsensitiveCompare("com.apple.UIKit") == .orderedSame }) {
            let shown = targets.prefix(3).joined(separator: ", ")
            notes.append("\(listing.package.name) is made for \(shown)\(targets.count > 3 ? "…" : ""), not this app. It probably won't do anything here.")
        }
        return Download(tweaks: tweaks, notes: notes)
    }

    private func find(_ id: String, preferring repo: String) -> RepoListing? {
        for url in [repo] + urls.filter({ $0 != repo }) {
            if let package = indexes[url]?.packages.first(where: { $0.id == id }) {
                return RepoListing(repoUrl: url, repoName: name(of: url), package: package)
            }
        }
        return nil
    }
}
