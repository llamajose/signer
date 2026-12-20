import AppIntents
import Foundation

/// A Signer library app, for Shortcuts parameters.
struct LibraryAppEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Signer App"
    static var defaultQuery = LibraryAppQuery()

    let id: String
    let name: String
    let bundleId: String

    init(_ app: LibraryApp) {
        id = app.id
        name = app.name
        bundleId = app.bundleId
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(bundleId)")
    }
}

struct LibraryAppQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [LibraryAppEntity] {
        AppServices.shared.library.apps.filter { identifiers.contains($0.id) }.map(LibraryAppEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [LibraryAppEntity] {
        AppServices.shared.library.apps
            .filter { $0.name.localizedCaseInsensitiveContains(string) || $0.bundleId.localizedCaseInsensitiveContains(string) }
            .map(LibraryAppEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [LibraryAppEntity] {
        AppServices.shared.library.apps.map(LibraryAppEntity.init)
    }
}

struct SignerIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

/// Shortcuts action: launch a Signer app with JIT through StikDebug.
struct LaunchWithJITIntent: AppIntent {
    static var title: LocalizedStringResource = "Launch with JIT"
    static var description = IntentDescription(
        "Opens the app with JIT enabled using StikDebug. StikDebug must be installed and set up, and a loopback connection on.")
    static var openAppWhenRun = true

    @Parameter(title: "App")
    var app: LibraryAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Launch \(\.$app) with JIT")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let library = AppServices.shared.library.apps.first(where: { $0.id == app.id }) else {
            throw SignerIntentError(message: "That app isn't in Signer anymore.")
        }
        switch await JITLauncher.launch(library) {
        case .opened:
            return .result()
        case .stikDebugMissing:
            throw SignerIntentError(message: "StikDebug isn't installed. Get it from the Sources tab in Signer.")
        case .notInstalled:
            throw SignerIntentError(message: "\(library.name) isn't installed on this \(Device.model).")
        }
    }
}
