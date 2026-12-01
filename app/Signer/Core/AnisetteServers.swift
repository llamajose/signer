import Foundation
import Observation

/// The list of anisette servers to pick from, with health checks and an
/// automatic switch to a working server when the chosen one is down.
@MainActor
@Observable
final class AnisetteServers {
    struct Server: Codable, Hashable, Identifiable {
        var id: String { url }
        var name: String
        var url: String
        var isCustom = false
    }

    enum Health: Equatable {
        case checking
        case online(milliseconds: Int)
        case offline(String)

        var isOnline: Bool { if case .online = self { true } else { false } }
    }

    static let sideStoreList = URL(string: "https://servers.sidestore.io/servers.json")!

    private(set) var servers: [Server] = []
    private(set) var health: [String: Health] = [:]
    private(set) var isUpdatingList = false
    private(set) var listError: String?

    /// Switch to a working server at sign-in if the chosen one doesn't answer.
    var autoFallback: Bool {
        didSet { UserDefaults.standard.set(autoFallback, forKey: Self.fallbackKey) }
    }

    private static let listKey = "anisetteServers"
    private static let fallbackKey = "anisetteAutoFallback"

    /// Used until the SideStore list has been downloaded once.
    static let builtIn: [Server] = [
        Server(name: "iloader", url: defaultAnisetteUrl()),
        Server(name: "SideStore (.zip)", url: "https://ani.sidestore.zip"),
        Server(name: "SideStore (.xyz)", url: "https://ani.846969.xyz"),
        Server(name: "SideStore", url: "https://ani.sidestore.io"),
        Server(name: "nythepegasus", url: "https://ani.npeg.us"),
        Server(name: "WE. Studio", url: "https://anisette.wedotstud.io"),
    ]

    init() {
        autoFallback = UserDefaults.standard.object(forKey: Self.fallbackKey) as? Bool ?? true
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let saved = try? JSONDecoder().decode([Server].self, from: data), !saved.isEmpty {
            servers = saved
        } else {
            servers = Self.builtIn
        }
    }

    func name(for url: String) -> String {
        servers.first { Self.same($0.url, url) }?.name ?? URL(string: url)?.host() ?? url
    }

    // MARK: Editing

    /// Adds a custom server; returns its normalized URL.
    @discardableResult
    func addCustom(_ text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host() != nil else { return nil }
        if !servers.contains(where: { Self.same($0.url, text) }) {
            servers.append(Server(name: url.host() ?? text, url: text, isCustom: true))
            save()
        }
        Task { await check(text) }
        return text
    }

    func remove(_ server: Server) {
        servers.removeAll { $0.url == server.url }
        health[server.url] = nil
        save()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        servers.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    /// Downloads SideStore's public server list and merges it in. Custom
    /// servers and the iloader default stay; the user's order is kept.
    func updateList() async {
        guard !isUpdatingList else { return }
        isUpdatingList = true
        listError = nil
        defer { isUpdatingList = false }
        do {
            var request = URLRequest(url: Self.sideStoreList, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: request)
            struct List: Decodable {
                struct Entry: Decodable { var name: String; var address: String }
                var servers: [Entry]
            }
            let fetched = try JSONDecoder().decode(List.self, from: data).servers
            var merged = servers
            for entry in fetched where !merged.contains(where: { Self.same($0.url, entry.address) }) {
                merged.append(Server(name: entry.name, url: entry.address))
            }
            servers = merged
            save()
        } catch {
            listError = "Couldn't download SideStore's server list: \(error.localizedDescription)"
        }
    }

    // MARK: Device data

    /// Forgets the saved device data for one server; Apple sees a new device
    /// there next time (one 2FA prompt).
    func resetDeviceData(_ url: String) throws {
        try resetAnisetteState(serverUrl: url)
        LogStore.shared.append(level: .info, target: "anisette", message: "Reset device data for \(name(for: url))")
    }

    func resetAllDeviceData() throws {
        for server in servers { try resetDeviceData(server.url) }
    }

    // MARK: Health

    func checkAll() async {
        await withTaskGroup(of: Void.self) { group in
            for server in servers {
                group.addTask { await self.check(server.url) }
            }
        }
    }

    /// A v3 server answers GET /v3/client_info with JSON.
    @discardableResult
    func check(_ url: String) async -> Bool {
        health[url] = .checking
        let result = await Self.probe(url)
        health[url] = result
        return result.isOnline
    }

    nonisolated private static func probe(_ base: String) async -> Health {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: trimmed + "/v3/client_info") else { return .offline("Bad URL") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let start = Date()
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .offline("No response") }
            guard http.statusCode == 200 else { return .offline("HTTP \(http.statusCode)") }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["client_info"] != nil else { return .offline("Not a v3 server") }
            return .online(milliseconds: Int(Date().timeIntervalSince(start) * 1000))
        } catch let error as URLError where error.code == .timedOut {
            return .offline("Timed out")
        } catch {
            return .offline("Unreachable")
        }
    }

    /// The server to sign in with: `preferred` if it answers, otherwise the
    /// first working one in list order. Nil if none answer (then `preferred`
    /// is still tried, so the real error reaches the user).
    func workingServer(preferring preferred: String) async -> String? {
        if await check(preferred) { return preferred }
        for server in servers where !Self.same(server.url, preferred) {
            if await check(server.url) { return server.url }
        }
        return nil
    }

    // MARK: Helpers

    static func same(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> String {
            var s = s.lowercased()
            while s.hasSuffix("/") { s.removeLast() }
            return s
        }
        return key(a) == key(b)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: Self.listKey)
        }
    }
}
