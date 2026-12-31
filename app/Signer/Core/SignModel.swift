import Foundation
import Observation
import UIKit

/// Drives the Import tab: pick IPA → inspect → options → sign.
@MainActor
@Observable
final class SignModel {
    enum State {
        case idle
        case inspecting
        case ready(IpaInfo, URL)
        case signing(IpaInfo, fraction: Float, stage: String)
        case done(LibraryApp)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// Settings to open the Customize screen with (from a source's permissions).
    var preset: Customization?
    /// Options the source turned on, shown on the Customize screen.
    private(set) var presetTurnedOn: [String] = []
    /// Where the IPA being signed came from.
    private(set) var pendingSource: LibraryApp.SourceLink?
    /// The direct link the IPA being signed was downloaded from.
    private(set) var pendingLink: URL?
    /// Warnings from the last signing (e.g. a capability the profile lacks).
    private(set) var lastWarnings: [String] = []
    /// The library app being edited; signing replaces it.
    private(set) var editing: LibraryApp?
    /// The edited app's custom icon, to show and re-use on the Customize screen.
    var presetIcon: UIImage?

    /// The IPA open on the Customize screen, if any.
    var openFile: URL? {
        if case .ready(_, let file) = state { file } else { nil }
    }

    var isBusy: Bool {
        switch state {
        case .inspecting, .signing: true
        default: false
        }
    }

    /// Copies the picked/opened IPA into our temp inbox, then reads its info.
    func load(_ url: URL) async {
        guard !isBusy else { return }
        clearPreset()
        state = .inspecting
        do {
            let local = try Self.copyToInbox(url)
            let info = try await Task.detached(priority: .userInitiated) {
                try inspectIpa(path: local.path)
            }.value
            state = .ready(info, local)
        } catch {
            state = .failed(PortalModel.message(for: error) ?? "Couldn't open that IPA.")
        }
    }

    /// Opens an IPA downloaded from a source (already in the inbox).
    func loadFromSource(_ file: URL, preset: Customization, turnedOn: [String], source: LibraryApp.SourceLink) async {
        guard !isBusy else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        if case .ready(_, let old) = state { try? FileManager.default.removeItem(at: old) }
        state = .inspecting
        do {
            let info = try await Task.detached(priority: .userInitiated) {
                try inspectIpa(path: file.path)
            }.value
            self.preset = preset
            presetTurnedOn = turnedOn
            pendingSource = source
            state = .ready(info, file)
        } catch {
            clearPreset()
            try? FileManager.default.removeItem(at: file)
            state = .failed(PortalModel.message(for: error) ?? "Couldn't open the downloaded IPA.")
        }
    }

    /// Opens an IPA downloaded from a link (already in Signer's storage).
    func loadDownloaded(_ file: URL, link: URL? = nil) async {
        guard !isBusy else { return }
        if case .ready(_, let old) = state { try? FileManager.default.removeItem(at: old) }
        clearPreset()
        pendingLink = link
        state = .inspecting
        do {
            let info = try await Task.detached(priority: .userInitiated) {
                try inspectIpa(path: file.path)
            }.value
            state = .ready(info, file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            state = .failed(PortalModel.message(for: error)
                ?? "The downloaded file isn't an IPA. Make sure the link downloads the .ipa directly.")
        }
    }

    private func clearPreset() {
        preset = nil
        presetTurnedOn = []
        pendingSource = nil
        pendingLink = nil
        editing = nil
        presetIcon = nil
    }

    /// Opens a library app on the Customize screen with its saved settings,
    /// tweaks and icon, so it can be changed and re-signed in place.
    func loadForEdit(_ app: LibraryApp, library: AppLibrary) async {
        guard !isBusy else { return }
        let folder = library.folder(for: app)
        let original = folder.appendingPathComponent("original.ipa")
        guard FileManager.default.fileExists(atPath: original.path) else {
            state = .failed("The original IPA for \(app.name) is missing, so it can't be edited. Import it again.")
            return
        }
        if case .ready(_, let old) = state { try? FileManager.default.removeItem(at: old) }
        clearPreset()
        state = .inspecting
        do {
            let copy = try Self.copyToInbox(original)
            let info = try await Task.detached(priority: .userInitiated) {
                try inspectIpa(path: copy.path)
            }.value
            var custom = app.customization ?? Customization(legacy: app.options)
            // Tweaks live next to the app; point at those copies.
            let tweaksDir = folder.appendingPathComponent("tweaks", isDirectory: true)
            let kept = (try? FileManager.default.contentsOfDirectory(at: tweaksDir, includingPropertiesForKeys: nil)) ?? []
            custom.tweaks = kept.sorted { $0.lastPathComponent < $1.lastPathComponent }
                .map { TweakFile(path: $0.path, name: $0.lastPathComponent) }
            if custom.hasCustomIcon {
                let icons = folder.appendingPathComponent("custom-icons", isDirectory: true)
                presetIcon = ["SignerIcon60x60@3x.png", "SignerIcon83.5x83.5@2x~ipad.png", "SignerIcon60x60@2x.png"]
                    .lazy.compactMap { UIImage(contentsOfFile: icons.appendingPathComponent($0).path) }.first
                if presetIcon == nil { custom.hasCustomIcon = false }
            }
            preset = custom
            pendingSource = app.source
            editing = app
            state = .ready(info, copy)
        } catch {
            clearPreset()
            state = .failed(PortalModel.message(for: error) ?? "Couldn't open \(app.name) for editing.")
        }
    }

    func sign(
        info: IpaInfo, file: URL, teamId: String, options: SignOptions,
        customization: Customization, portal: PortalModel, library: AppLibrary
    ) async {
        guard !isBusy else { return }
        state = .signing(info, fraction: 0, stage: "Preparing")
        lastWarnings = []
        let id = UUID().uuidString
        do {
            let signed = try await signIpa(
                id: id, ipaPath: file.path, teamId: teamId, options: options,
                progress: ProgressBridge(model: self),
                certHandler: portal.certificateLimitHandler)
            let app = LibraryApp(
                id: signed.id,
                name: signed.name,
                originalBundleId: signed.originalBundleId,
                bundleId: signed.bundleId,
                version: signed.version,
                appDirName: signed.appDirName,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(signed.expiresAt)),
                hasIcon: signed.hasIcon,
                signedAt: .now,
                options: .init(
                    customBundleId: options.customBundleId,
                    customName: options.customName,
                    removeExtensions: options.removeExtensions,
                    increasedMemoryLimit: options.increasedMemoryLimit),
                customization: customization,
                source: pendingSource,
                autoUpdate: editing?.autoUpdate,
                updateChoice: editing?.updateChoice,
                link: pendingLink.map { LibraryApp.LinkOrigin(url: $0) } ?? editing?.link,
                includePrereleases: editing?.includePrereleases)
            let replaced = editing
            library.add(app)
            // Editing with a new bundle ID: drop the old entry too.
            if let replaced, replaced.id != app.id, library.apps.contains(where: { $0.id == replaced.id }) {
                library.remove(replaced)
            }
            clearPreset()
            // Tweaks were copied next to the app; drop the inbox copies.
            for tweak in customization.tweaks {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: tweak.path).deletingLastPathComponent())
            }
            try? FileManager.default.removeItem(at: file)
            lastWarnings = signed.warnings
            state = .done(app)
        } catch {
            if let message = PortalModel.message(for: error) {
                LastFailure.record(LastFailure(
                    stage: "sign", appName: info.name, bundleId: info.bundleId, sizeBytes: Int64(info.sizeBytes),
                    extensions: Int(info.extensionCount), signing: options.certificate == nil ? "Apple ID" : ".p12",
                    error: message, date: .now))
                state = .failed(message)
            } else {
                state = .ready(info, file) // cancelled: back to options
            }
        }
    }

    func reset() {
        if case .ready(_, let file) = state { try? FileManager.default.removeItem(at: file) }
        clearPreset()
        state = .idle
    }

    fileprivate func progress(_ fraction: Float, _ stage: String) {
        if case .signing(let info, _, _) = state {
            state = .signing(info, fraction: fraction, stage: stage)
        }
    }

    private static func copyToInbox(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("SignerInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let dest = inbox.appendingPathComponent(UUID().uuidString + ".ipa")
        try FileManager.default.copyItem(at: url, to: dest)
        // iOS leaves a copy in Documents/Inbox (or tmp/<bundle>-Inbox) for files
        // opened in Signer; that copy is ours to delete.
        let path = StorageModel.norm(url.path)
        let home = StorageModel.norm(NSHomeDirectory())
        if path.hasPrefix(home + "/Documents/Inbox/") || path.hasPrefix(home + "/tmp/") && path.contains("-Inbox/") {
            try? FileManager.default.removeItem(at: url)
        }
        return dest
    }
}

private final class ProgressBridge: SignProgress, @unchecked Sendable {
    private let model: SignModel

    init(model: SignModel) {
        self.model = model
    }

    func update(fraction: Float, stage: String) {
        Task { @MainActor in model.progress(fraction, stage) }
    }
}
