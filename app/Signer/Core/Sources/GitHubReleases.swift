import Foundation
import Observation

/// Releases of the GitHub repos that apps are downloaded from. Sources don't
/// say which versions are pre-releases, GitHub does. Answers are kept on disk:
/// without an account GitHub allows 60 requests an hour.
@MainActor
@Observable
final class GitHubReleases {
    private struct Entry: Codable {
        var checked: Date
        var releases: [GitHubRelease]
    }

    /// Keyed by "owner/repo", lowercased.
    private var repos: [String: Entry] = [:]
    private(set) var errors: [String: String] = [:]
    private var loading: Set<String> = []
    @ObservationIgnored private var blockedUntil: Date?

    init() {
        if let data = try? Data(contentsOf: Self.cacheURL),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) { repos = saved }
    }

    func releases(_ repo: String) -> [GitHubRelease]? { repos[repo.lowercased()]?.releases }
    func error(_ repo: String) -> String? { errors[repo.lowercased()] }

    /// Asks GitHub unless the saved answer is younger than `maxAge`.
    func load(_ repo: String, maxAge: TimeInterval) async {
        let key = repo.lowercased()
        if let entry = repos[key], Date.now.timeIntervalSince(entry.checked) < maxAge { return }
        guard !loading.contains(key) else { return }
        if let blockedUntil, blockedUntil > .now {
            errors[key] = Self.limitMessage(blockedUntil)
            return
        }
        loading.insert(key)
        defer { loading.remove(key) }
        do {
            repos[key] = Entry(checked: .now, releases: try await fetch(repo))
            errors[key] = nil
            save()
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            errors[key] = error.localizedDescription
        }
    }

    private struct Answer: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let size: Int64
            let updated_at: Date
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let published_at: Date?
        let body: String?
        let assets: [Asset]
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private static func limitMessage(_ until: Date) -> String {
        "GitHub's hourly limit is used up. Try again after \(until.formatted(date: .omitted, time: .shortened))."
    }

    private func fetch(_ repo: String) async throws -> [GitHubRelease] {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=50") else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 403 || http.statusCode == 429 {
                let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init)
                    .map(Date.init(timeIntervalSince1970:)) ?? Date.now.addingTimeInterval(15 * 60)
                blockedUntil = reset
                throw Failure(errorDescription: Self.limitMessage(reset))
            }
            throw Failure(errorDescription: "GitHub answered \(http.statusCode).")
        }
        return try await Task.detached(priority: .userInitiated) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([Answer].self, from: data).compactMap { answer in
                let ipas = answer.assets.filter { $0.name.lowercased().hasSuffix(".ipa") }.map {
                    GitHubRelease.Asset(name: $0.name, url: $0.browser_download_url, size: $0.size, updated: $0.updated_at)
                }
                guard !answer.draft, !ipas.isEmpty, let published = answer.published_at else { return nil }
                return GitHubRelease(tag: answer.tag_name, prerelease: answer.prerelease, published: published,
                                     notes: answer.body.map { String($0.prefix(1500)) }, ipas: ipas)
            }
        }.value
    }

    private static var cacheURL: URL {
        let base = (try? FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("github-releases.json")
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(repos) else { return }
        try? data.write(to: Self.cacheURL, options: .atomic)
    }
}
