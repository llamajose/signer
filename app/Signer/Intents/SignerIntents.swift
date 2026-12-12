import AppIntents
import Foundation

/// An app offered by one of Signer's sources, for Shortcuts parameters.
struct SourceAppEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Source App"
    static var defaultQuery = SourceAppQuery()

    let id: String
    let name: String
    let sourceName: String
    let version: String?

    init(_ app: SourceApp) {
        id = app.id
        name = app.name
        sourceName = app.sourceName
        version = app.latest?.version
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\([version, sourceName].compactMap { $0 }.joined(separator: " · "))")
    }
}

struct SourceAppQuery: EntityStringQuery {
    @MainActor
    private func apps() async -> [SourceApp] {
        let sources = AppServices.shared.sources
        if sources.allApps.isEmpty { await sources.refreshAll(force: false) }
        return sources.allApps
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [SourceAppEntity] {
        await apps().filter { identifiers.contains($0.id) }.map(SourceAppEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [SourceAppEntity] {
        await apps().filter { $0.name.localizedCaseInsensitiveContains(string) }.map(SourceAppEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [SourceAppEntity] {
        await apps().map(SourceAppEntity.init)
    }
}

/// Shortcuts: download an IPA from a link and open it in Signer to sign.
struct InstallFromURLIntent: AppIntent {
    static var title: LocalizedStringResource = "Install IPA from URL"
    static var description = IntentDescription(
        "Downloads an .ipa from a direct link and opens it in Signer, ready to sign and install.")
    static var openAppWhenRun = true

    @Parameter(title: "IPA link")
    var url: URL

    static var parameterSummary: some ParameterSummary {
        Summary("Install IPA from \(\.$url)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let job = try AppServices.shared.sources.download(link: url.absoluteString)
            AppServices.shared.model.selectedTab = .import
            return .result(dialog: "Downloading \(job.appName). It opens in Signer when it's done.")
        } catch {
            throw SignerIntentError(message: error.localizedDescription)
        }
    }
}

/// Shortcuts: get an app from one of Signer's sources.
struct GetSourceAppIntent: AppIntent {
    static var title: LocalizedStringResource = "Get App from Source"
    static var description = IntentDescription(
        "Downloads the latest version of an app from your Signer sources and opens it in Signer to sign.")
    static var openAppWhenRun = true

    @Parameter(title: "App")
    var app: SourceAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$app) from a source")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let sources = AppServices.shared.sources
        if sources.allApps.isEmpty { await sources.refreshAll(force: false) }
        guard let sourceApp = sources.app(withID: app.id), let latest = sourceApp.latest else {
            throw SignerIntentError(message: "That app isn't in your sources anymore.")
        }
        await sources.get(sourceApp, version: latest)
        AppServices.shared.model.selectedTab = .sources
        return .result(dialog: "Downloading \(sourceApp.name) \(latest.version).")
    }
}

/// Shortcuts: refresh one app (re-sign and reinstall).
struct RefreshAppIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh App"
    static var description = IntentDescription(
        "Re-signs and reinstalls one Signer app with its saved settings. Your connection (LocalDevVPN, the WireGuard loopback or a proxy app) must be on.")
    static var openAppWhenRun = false

    @Parameter(title: "App")
    var app: LibraryAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Refresh \(\.$app)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let services = AppServices.shared
        guard await services.ensureSignedIn(interactive: false) else {
            throw SignerIntentError(message: "Couldn't sign in to Apple without you. Open Signer and sign in.")
        }
        guard let library = services.library.apps.first(where: { $0.id == app.id }) else {
            throw SignerIntentError(message: "That app isn't in Signer anymore.")
        }
        services.portal.refreshVPN()
        let ok = await services.refresher.refresh(library, interactive: false)
        let message = ok ? "Refreshed \(library.name)."
            : (services.refresher.errors[library.id] ?? "Couldn't refresh \(library.name).")
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}

/// Shortcuts: check sources for newer versions of library apps.
struct CheckForUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "Check for App Updates"
    static var description = IntentDescription(
        "Checks your Signer sources for newer versions of apps in your library.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        let services = AppServices.shared
        await services.sources.refreshAll(force: true)
        let updates = services.library.apps.compactMap { app -> String? in
            guard let update = services.sources.pendingUpdate(for: app) else { return nil }
            return "\(app.name) \(update.label)"
        }
        let message = updates.isEmpty ? "Everything is up to date." : "Updates: " + updates.joined(separator: ", ")
        return .result(value: updates, dialog: IntentDialog(stringLiteral: message))
    }
}

/// Shortcuts: download, re-sign and install every available update.
struct UpdateAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Update All Apps"
    static var description = IntentDescription(
        "Downloads every available update from your sources, then re-signs and reinstalls those apps with their saved settings. Opens Signer to finish.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        await services.sources.refreshAll(force: true)
        let apps = services.library.apps.filter { services.sources.pendingUpdate(for: $0) != nil }
        guard !apps.isEmpty else { return .result(dialog: "Everything is up to date.") }
        _ = await services.ensureSignedIn(interactive: true)
        for app in apps { await services.sources.update(app) }
        services.model.selectedTab = .apps
        let names = apps.map(\.name).joined(separator: ", ")
        return .result(dialog: "Updating \(names). Keep Signer open until they finish.")
    }
}
