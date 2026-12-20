import Foundation
import Observation
import UIKit

/// Developer-portal state: certificate, pairing file / UDID, App ID usage,
/// the certificate-revocation prompt and the p12 + profile export.
@MainActor
@Observable
final class PortalModel {
    private(set) var udid: String?
    private(set) var pairingKind: PairingKind?
    /// Last successful connection through LocalDevVPN.
    private(set) var device: DeviceInfo?
    private(set) var isTestingConnection = false
    private(set) var connectionError: String?
    /// Whether this iPhone answers on 10.7.0.1 (see ConnectionModel).
    var vpnConnected: Bool { ConnectionModel.shared.ready }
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
    private static let kindKey = "pairingKind"
    private static let deviceNameKey = "deviceName"
    private static let certificateKey = "certificate"

    init() {
        udid = UserDefaults.standard.string(forKey: Self.udidKey)
        pairingKind = UserDefaults.standard.string(forKey: Self.kindKey).flatMap(PairingKind.init(storageKey:))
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
            try savePairingData(try Data(contentsOf: url))
        } catch {
            lastError = Self.message(for: error) ?? "Couldn't import the pairing file."
        }
    }

    /// Stores a pairing file (imported, or made on this iPhone) as Signer's.
    func savePairingData(_ data: Data) throws {
        lastError = nil
        do {
            let info = try readPairingFile(data: data)
            var dest = try Self.pairingFileURL
            try data.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dest.setResourceValues(values)
            udid = info.udid
            pairingKind = info.kind
            device = nil
            connectionError = nil
            UserDefaults.standard.set(info.udid, forKey: Self.udidKey)
            UserDefaults.standard.set(info.kind.storageKey, forKey: Self.kindKey)
            LogStore.shared.append(level: .info, target: "app",
                                   message: "Saved \(info.kind.label) pairing file\(info.udid.map { " for \($0)" } ?? "")")
        }
    }

    /// A copy of the pairing file to share with other apps (StikDebug, LiveContainer…).
    func pairingFileForSharing() -> URL? {
        guard hasPairingFile, let source = try? Self.pairingFileURL else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("SignerPairing.plist")
        try? FileManager.default.removeItem(at: copy)
        guard (try? FileManager.default.copyItem(at: source, to: copy)) != nil else { return nil }
        return copy
    }

    var hasPairingFile: Bool {
        guard let url = try? Self.pairingFileURL else { return false }
        return pairingKind != nil && FileManager.default.fileExists(atPath: url.path)
    }

    /// Best name to register this device under.
    var deviceName: String {
        device?.name ?? UserDefaults.standard.string(forKey: Self.deviceNameKey) ?? UIDevice.current.name
    }

    func refreshVPN() {
        ConnectionModel.shared.refresh()
    }

    // MARK: Connection

    /// Reaches this iPhone through LocalDevVPN; fills in the UDID for
    /// RemotePairing-only files.
    func testConnection() async {
        guard !isTestingConnection else { return }
        refreshVPN()
        isTestingConnection = true
        connectionError = nil
        defer { isTestingConnection = false }
        do {
            let info = try await checkDevice(pairingPath: try Self.pairingFileURL.path)
            remember(info)
        } catch {
            device = nil
            connectionError = Self.message(for: error)
        }
    }

    /// Stores what a successful connection told us about this device.
    func remember(_ info: DeviceInfo) {
        device = info
        if udid != info.udid {
            udid = info.udid
            UserDefaults.standard.set(info.udid, forKey: Self.udidKey)
        }
        if let name = info.name {
            UserDefaults.standard.set(name, forKey: Self.deviceNameKey)
        }
    }

    // MARK: Portal calls

    func setUpCertificate(teamId: String) async {
        await run(.certificate) {
            let info = try await ensureCertificate(teamId: teamId, handler: certificateLimitHandler)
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
            lastError = pairingKind == .remotePairing
                ? "Tap Test Connection first so Signer can read this \(Device.model)'s UDID from your JIT pairing file."
                : "Import a pairing file first so this device can be added to the profile."
            return
        }
        lastExport = nil
        await run(.export) {
            let export = try await exportSigningBundle(
                teamId: teamId,
                deviceName: deviceName,
                udid: udid,
                p12Password: password,
                handler: certificateLimitHandler)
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
    var certificateLimitHandler: CertificateLimitHandler { RevokeBridge(model: self, interactive: true) }
    /// For background refresh: never revokes, just fails at the limit.
    var unattendedCertificateLimitHandler: CertificateLimitHandler { RevokeBridge(model: self, interactive: false) }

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
    private let interactive: Bool

    init(model: PortalModel, interactive: Bool) {
        self.model = model
        self.interactive = interactive
    }

    func chooseCertificatesToRevoke(certificates: [PortalCertificate]) async -> [String] {
        guard interactive else { return [] }
        return await model.askWhichToRevoke(certificates)
    }
}

extension PairingKind {
    var label: String {
        switch self {
        case .lockdown: "lockdown"
        case .remotePairing: "RemotePairing (JIT)"
        case .combined: "iloader"
        }
    }

    var storageKey: String {
        switch self {
        case .lockdown: "lockdown"
        case .remotePairing: "remotePairing"
        case .combined: "combined"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "lockdown": self = .lockdown
        case "remotePairing": self = .remotePairing
        case "combined": self = .combined
        default: return nil
        }
    }
}
