import Foundation

/// One GitHub release that has IPAs.
struct GitHubRelease: Codable, Hashable {
    struct Asset: Codable, Hashable {
        var name: String
        var url: URL
        var size: Int64
        var updated: Date
    }
    var tag: String
    var prerelease: Bool
    var published: Date
    var notes: String?
    var ipas: [Asset]
}

/// The IPA of one release that belongs to an app.
struct ReleaseBuild: Hashable {
    var tag: String
    var prerelease: Bool
    /// Pre-releases use the file's date: projects often replace the IPA under
    /// one "nightly" tag, and the release keeps its first date.
    var date: Date
    var notes: String?
    var url: URL
    var size: Int64

    /// "5.1.0" in "v5.1.0-beta2"; nil for tags like "nightly".
    var number: String? { ReleasePicker.number(in: tag) }

    var title: String {
        tag.first?.lowercased() == "v" && tag.dropFirst().first?.isNumber == true ? String(tag.dropFirst()) : tag
    }

    /// Tells two nightlies apart in update buttons and notifications.
    var updateLabel: String {
        number == nil ? "\(title) (\(date.formatted(.dateTime.month(.abbreviated).day())))" : title
    }
}

/// Which release a library app was made from.
struct ReleaseMark: Codable, Hashable {
    var tag: String
    var date: Date?
    var prerelease: Bool
}

/// Sorts a repo's releases into Latest and Pre-release and decides on updates.
/// Only plain values, no app state.
enum ReleasePicker {
    struct Pair: Hashable {
        var latest: ReleaseBuild?
        /// Only set when it's newer than `latest`.
        var prerelease: ReleaseBuild?
    }

    /// Splits https://github.com/<owner>/<repo>/releases/download/<tag>/<file>.
    static func parts(of url: URL) -> (repo: String, tag: String, file: String)? {
        guard let host = url.host()?.lowercased(), host == "github.com" || host == "www.github.com" else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }
        guard path.count == 6, path[2] == "releases", path[3] == "download" else { return nil }
        return (path[0] + "/" + path[1], path[4], path[5])
    }

    static func number(in text: String) -> String? {
        text.range(of: #"\d+(\.\d+)+"#, options: .regularExpression).map { String(text[$0]) }
    }

    /// The words of a file name without versions and channel names, so
    /// "App-1.2-beta1.ipa" and "App-1.1.ipa" are the same app but
    /// "UTM-SE.ipa" and "UTM.ipa" aren't.
    static func words(_ file: String) -> [String] {
        let channel: Set = ["alpha", "beta", "rc", "nightly", "dev", "pre", "prerelease", "preview", "release", "stable", "v", "b"]
        var name = file.lowercased()
        if name.hasSuffix(".ipa") { name.removeLast(4) }
        return name.split { !$0.isLetter && $0 != "+" }.map(String.init).filter { !channel.contains($0) }
    }

    static func asset(in release: GitHubRelease, like file: String) -> GitHubRelease.Asset? {
        let wanted = words(file)
        if let match = release.ipas.first(where: { words($0.name) == wanted }) { return match }
        // One IPA with something extra in its name, like a commit hash.
        guard release.ipas.count == 1, let only = release.ipas.first,
              words(only.name).first == wanted.first else { return nil }
        return only
    }

    static func pair(_ releases: [GitHubRelease], like file: String) -> Pair {
        let builds = releases.compactMap { release -> ReleaseBuild? in
            guard let asset = asset(in: release, like: file) else { return nil }
            return ReleaseBuild(tag: release.tag, prerelease: release.prerelease,
                                date: release.prerelease ? asset.updated : release.published,
                                notes: release.notes, url: asset.url, size: asset.size)
        }
        // By version first, so a late fix for an old version isn't "latest".
        let latest = builds.filter { !$0.prerelease }.max { a, b in
            switch order(a.number, b.number) {
            case .orderedAscending: true
            case .orderedDescending: false
            default: a.date < b.date
            }
        }
        let newest = builds.filter(\.prerelease).max { $0.date < $1.date }
        return Pair(latest: latest, prerelease: newest.flatMap { isNewer($0, than: latest) ? $0 : nil })
    }

    static func isNewer(_ pre: ReleaseBuild, than latest: ReleaseBuild?) -> Bool {
        guard let latest else { return true }
        return pre.date > latest.date && order(pre.number, latest.number) != .orderedAscending
    }

    /// nil when either has no version number.
    private static func order(_ a: String?, _ b: String?) -> ComparisonResult? {
        guard let a, let b else { return nil }
        return a.compare(b, options: .numeric)
    }

    /// What to offer an installed app, or nil if it's up to date. Never offers
    /// a lower version number.
    /// - Parameter fallbackDate: about when the installed copy came out, for
    ///   apps without a mark.
    static func update(_ pair: Pair, includePrereleases: Bool, installed: ReleaseMark?,
                       installedVersion: String?, fallbackDate: Date) -> ReleaseBuild? {
        guard let candidate = includePrereleases ? pair.prerelease ?? pair.latest : pair.latest else { return nil }
        let order = order(candidate.number, installedVersion.flatMap(number(in:)))
        if order == .orderedAscending { return nil }
        if let installed, installed.tag == candidate.tag {
            // Same release: only new if its file was replaced.
            guard candidate.prerelease, let date = installed.date else { return nil }
            return candidate.date > date ? candidate : nil
        }
        // Leaving a pre-release only makes sense for something that came out later.
        if let installed, installed.prerelease, let date = installed.date, candidate.date <= date { return nil }
        if order == .orderedDescending { return candidate }
        // Same number, or a tag without one: go by date.
        if installed == nil, !candidate.prerelease { return nil }
        return candidate.date > (installed?.date ?? fallbackDate) ? candidate : nil
    }
}
