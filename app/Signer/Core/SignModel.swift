import Foundation
import Observation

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

    var isBusy: Bool {
        switch state {
        case .inspecting, .signing: true
        default: false
        }
    }

    /// Copies the picked/opened IPA into our temp inbox, then reads its info.
    func load(_ url: URL) async {
        guard !isBusy else { return }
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

    func sign(
        info: IpaInfo, file: URL, teamId: String, options: SignOptions,
        customization: Customization, portal: PortalModel, library: AppLibrary
    ) async {
        guard !isBusy else { return }
        state = .signing(info, fraction: 0, stage: "Preparing")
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
                customization: customization)
            library.add(app)
            // Tweaks were copied next to the app; drop the inbox copies.
            for tweak in customization.tweaks {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: tweak.path).deletingLastPathComponent())
            }
            try? FileManager.default.removeItem(at: file)
            state = .done(app)
        } catch {
            if let message = PortalModel.message(for: error) {
                state = .failed(message)
            } else {
                state = .ready(info, file) // cancelled: back to options
            }
        }
    }

    func reset() {
        if case .ready(_, let file) = state { try? FileManager.default.removeItem(at: file) }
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
