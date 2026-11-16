import Foundation
import Observation
import UIKit

/// Developer-portal state: certificate, pairing file / UDID, App ID usage,
/// the certificate-revocation prompt and the p12 + profile export.
@MainActor
@Observable
final class PortalModel {
    private(set) var udid: String?
    private(set) var certificate: StoredCertificate?
    private(set) var appIdUsage: AppIdUsage?
    private(set) var lastExport: SigningExport?
    private(set) var working: Job? = nil
    private(set) var lastError: String?

    /// Set while Rust waits for the user to pick certificates to revoke.
    private(set) var revokeCandidates: [PortalCertificate]?
    @ObservationIgnored private var revokeContinuation: CheckedContinuation<[String], Never>?

    enum Job: Equatable {
        case certificate, usage, export
    }

    struct StoredCertificate: Codable, Equatable {
        let teamId: String
        let serialNumber: String
        let machineName: String
        let expiresAt: Date
    }

    private static let udidKey = "pairingUDID"
    private static let certificateKey = "certificate"

    init() {
        udid = UserDefaults.standard.string(forKey: Self.udidKey)
        if let data = UserDefaults.standard.data(forKey: Self.certificateKey) {
            certificate = try? JSONDecoder().decode(StoredCertificate.self, from: data)
        }
    }

    var isWorking: Bool { working != nil }

    /// Saved copy of the imported pairing file (used again by the install step).
    static var pairingFileURL: URL {
        get throws {
            try FileManager.default
                .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("pairing.plist")
        }
    }

    // MARK: Pairing file

    func importPairingFile(from url: URL) {
        lastError = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let info = try readPairingFile(data: data)
            var dest = try Self.pairingFileURL
            try data.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dest.setResourceValues(values)
            udid = info.udid
            UserDefaults.standard.set(info.udid, forKey: Self.udidKey)
            LogStore.shared.append(level: .info, target: "app", message: "Imported pairing file for \(info.udid)")
        } catch {
            lastError = Self.message(for: error) ?? "Couldn't import the pairing file."
        }
    }

    // MARK: Portal calls

    func setUpCertificate(teamId: String) async {
        await run(.certificate) {
            let info = try await ensureCertificate(teamId: teamId, handler: RevokeBridge(model: self))
            self.store(info, teamId: teamId)
        }
    }

    func refreshUsage(teamId: String) async {
        await run(.usage) {
            self.appIdUsage = try await Signer.appIdUsage(teamId: teamId)
        }
    }

    func exportBundle(teamId: String, password: String) async {
        guard let udid else {
            lastError = "Import a pairing file first so this device can be added to the profile."
            return
        }
        lastExport = nil
        await run(.export) {
            let export = try await exportSigningBundle(
                teamId: teamId,
                deviceName: UIDevice.current.name,
                udid: udid,
                p12Password: password,
                handler: RevokeBridge(model: self))
            self.store(export.certificate, teamId: teamId)
            self.lastExport = export
        }
    }

    func signedOut() {
        appIdUsage = nil
        lastExport = nil
        lastError = nil
    }

    private func run(_ job: Job, _ body: () async throws -> Void) async {
        guard working == nil else { return }
        working = job
        lastError = nil
        defer {
            working = nil
            dismissRevokePrompt()
        }
        do {
            try await body()
        } catch {
            lastError = Self.message(for: error)
        }
    }

    private func store(_ info: CertificateInfo, teamId: String) {
        let stored = StoredCertificate(
            teamId: teamId,
            serialNumber: info.serialNumber,
            machineName: info.machineName,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(info.expiresAt)))
        certificate = stored
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.certificateKey)
        }
    }

    /// User-facing text for a core error; nil when the user cancelled.
    static func message(for error: Error) -> String? {
        switch error {
        case CoreError.Cancelled: nil
        case CoreError.NotSignedIn: "Sign in first."
        case let CoreError.Auth(message): message
        case let CoreError.Internal(message): message
        default: String(describing: error)
        }
    }

    // MARK: Revoke handshake

    /// Handed to Rust for any call that may hit Apple's certificate limit.
    var certificateLimitHandler: CertificateLimitHandler { RevokeBridge(model: self) }

    fileprivate func askWhichToRevoke(_ certificates: [PortalCertificate]) async -> [String] {
        revokeContinuation?.resume(returning: [])
        return await withCheckedContinuation { continuation in
            revokeContinuation = continuation
            revokeCandidates = certificates
        }
    }

    func answerRevoke(_ serials: [String]) {
        let continuation = revokeContinuation
        revokeContinuation = nil
        revokeCandidates = nil
        continuation?.resume(returning: serials)
    }

    private func dismissRevokePrompt() {
        if revokeContinuation != nil { answerRevoke([]) }
        revokeCandidates = nil
    }
}

private final class RevokeBridge: CertificateLimitHandler, @unchecked Sendable {
    private let model: PortalModel

    init(model: PortalModel) {
        self.model = model
    }

    func chooseCertificatesToRevoke(certificates: [PortalCertificate]) async -> [String] {
        await model.askWhichToRevoke(certificates)
    }
}
