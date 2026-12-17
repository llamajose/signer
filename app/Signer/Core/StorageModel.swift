import Foundation
import Observation

/// What Signer keeps on disk, by kind, and cleaning up what isn't needed.
struct StorageUsage: Sendable {
    /// Original IPAs plus tweaks and icons: needed to refresh and edit.
    var originals: Int64 = 0
    /// Signed IPAs: used to share and reinstall.
    var signed: Int64 = 0
    /// Unpacked signed apps; signed.ipa recreates them when needed.
    var unpacked: Int64 = 0
    /// Folders of removed apps and interrupted refreshes.
    var leftovers: Int64 = 0
    /// IPAs opened in Signer or shared to it, and other temporary files.
    var imports: Int64 = 0
    /// Finished downloads waiting to be signed.
    var downloads: Int64 = 0
    /// Parts of cancelled or failed downloads.
    var staleDownloads: Int64 = 0
    /// Sources, certificates, caches and settings.
    var other: Int64 = 0
    /// Disk use of each library app's folder, by app ID.
    var perApp: [String: Int64] = [:]

    var total: Int64 { originals + signed + unpacked + leftovers + imports + downloads + staleDownloads + other }
    var cleanable: Int64 { unpacked + leftovers + imports + staleDownloads }
}

@MainActor
@Observable
final class StorageModel {
    static let shared = StorageModel()

    private(set) var usage: StorageUsage?
    private(set) var measuring = false
    private(set) var cleaning = false
    private(set) var lastFreed: Int64?
    @ObservationIgnored private var cleanedAtLaunch = false

    /// Why cleaning has to wait, or nil when nothing is using the files.
    var busyReason: String? {
        let services = AppServices.shared
        if services.signer.isBusy { return "Wait for signing to finish." }
        if !services.installer.progress.isEmpty { return "Wait for the install to finish." }
        if services.refresher.isRefreshingAll || !services.refresher.progress.isEmpty { return "Wait for the refresh to finish." }
        if services.sources.queue.jobs.contains(where: { $0.state == .downloading }) { return "Wait for downloads to finish." }
        return nil
    }

    func measure() async {
        guard !measuring else { return }
        measuring = true
        defer { measuring = false }
        let paths = Paths.current
        let ids = Set(AppServices.shared.library.apps.map(\.id))
        let jobs = Set(AppServices.shared.sources.queue.jobs.map(\.id))
        let keep = AppServices.shared.signer.openFile.map { Self.norm($0.path) }
        usage = await Task.detached(priority: .userInitiated) {
            Self.scan(paths, libraryIds: ids, jobIds: jobs, keep: keep)
        }.value
    }

    /// Deletes everything `StorageUsage.cleanable` counts. Returns bytes freed.
    @discardableResult
    func cleanUp() async -> Int64 {
        guard !cleaning, busyReason == nil else { return 0 }
        cleaning = true
        defer { cleaning = false }
        AppServices.shared.model.startCore() // needed to free unpacked apps
        let before = usage?.total
        let paths = Paths.current
        let ids = Set(AppServices.shared.library.apps.map(\.id))
        let jobs = Set(AppServices.shared.sources.queue.jobs.map(\.id))
        let signer = AppServices.shared.signer
        let keep = signer.openFile.map { Self.norm($0.path) }
        // Tweaks picked on the Customize screen live in tmp until it's signed.
        let keepTweaks = signer.openFile != nil
        await Task.detached(priority: .userInitiated) {
            Self.clean(paths, libraryIds: ids, jobIds: jobs, keep: keep, keepTweaks: keepTweaks)
        }.value
        await measure()
        let freed = max(0, (before ?? 0) - (usage?.total ?? 0))
        lastFreed = before == nil ? nil : freed
        if freed > 0 {
            LogStore.shared.append(level: .info, target: "app",
                                   message: "Storage cleanup freed \(Self.format(freed))")
        }
        return freed
    }

    /// Once per launch, when Signer comes to the screen with nothing running.
    func cleanAtLaunch() {
        guard !cleanedAtLaunch else { return }
        cleanedAtLaunch = true
        Task {
            // Let an IPA that opened Signer get copied in first.
            try? await Task.sleep(for: .seconds(5))
            guard busyReason == nil else { cleanedAtLaunch = false; return }
            await cleanUp()
        }
    }

    /// Same spelling for /var/… and /private/var/… paths.
    nonisolated static func norm(_ path: String) -> String {
        let path = (path as NSString).standardizingPath
        return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: Files

    struct Paths: Sendable {
        let home: URL
        let apps: URL
        let downloads: URL
        let documentsInbox: URL
        let tmp: URL

        @MainActor static var current: Paths {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL
            return Paths(
                home: home,
                apps: AppLibrary.coreDirectory.appendingPathComponent("apps", isDirectory: true),
                downloads: DownloadPaths.directory,
                documentsInbox: home.appendingPathComponent("Documents/Inbox", isDirectory: true),
                tmp: FileManager.default.temporaryDirectory)
        }
    }

    private nonisolated static func scan(_ paths: Paths, libraryIds: Set<String>, jobIds: Set<String>,
                                         keep: String?) -> StorageUsage {
        var usage = StorageUsage()
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        let home = norm(paths.home.path) + "/"
        guard let walker = FileManager.default.enumerator(at: paths.home, includingPropertiesForKeys: keys) else {
            return usage
        }
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            let full = norm(url.path)
            let path = full.hasPrefix(home) ? String(full.dropFirst(home.count)) : full
            let parts = path.split(separator: "/").map(String.init)

            if parts.starts(with: ["Library", "Application Support", "core", "apps"]), parts.count >= 6 {
                let folder = parts[4]
                if libraryIds.contains(folder) {
                    usage.perApp[folder, default: 0] += size
                    switch parts[5] {
                    case "Payload": usage.unpacked += size
                    case "signed.ipa": usage.signed += size
                    default: usage.originals += size
                    }
                } else {
                    usage.leftovers += size
                }
            } else if parts.starts(with: ["Library", "Application Support", "downloads"]), parts.count == 4 {
                let id = String(parts[3].split(separator: ".").first ?? "")
                if parts[3] == "jobs.json" { usage.other += size }
                else if jobIds.contains(id) || full == keep { usage.downloads += size }
                else { usage.staleDownloads += size }
            } else if parts.starts(with: ["Documents", "Inbox"]) || parts.first == "tmp" {
                if full == keep { usage.downloads += size } else { usage.imports += size }
            } else {
                usage.other += size
            }
        }
        return usage
    }

    private nonisolated static func clean(_ paths: Paths, libraryIds: Set<String>, jobIds: Set<String>,
                                          keep: String?, keepTweaks: Bool) {
        let fm = FileManager.default
        func contents(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        }

        // Folders of apps no longer in the library, interrupted refreshes (<id>.refresh / .old).
        for folder in contents(paths.apps) where !libraryIds.contains(folder.lastPathComponent) {
            try? fm.removeItem(at: folder)
        }
        // Unpacked copies; signed.ipa recreates them for reinstalling.
        for id in libraryIds { _ = discardUnpackedApp(id: id) }

        // Files iOS copied in when an IPA was opened in or shared to Signer.
        for file in contents(paths.documentsInbox) { try? fm.removeItem(at: file) }

        // Temporary copies. The IPA open on the Customize screen stays.
        for item in contents(paths.tmp) {
            let name = item.lastPathComponent
            if name == "SignerInbox" {
                for file in contents(item) where norm(file.path) != keep {
                    try? fm.removeItem(at: file)
                }
            } else if name == "SignerTweaks" && keepTweaks {
                continue
            } else if norm(item.path) != keep {
                try? fm.removeItem(at: item)
            }
        }

        // Downloads that no longer belong to a download.
        for file in contents(paths.downloads) {
            let name = file.lastPathComponent
            let id = String(name.split(separator: ".").first ?? "")
            guard name != "jobs.json", !jobIds.contains(id), norm(file.path) != keep else { continue }
            try? fm.removeItem(at: file)
        }
    }
}
