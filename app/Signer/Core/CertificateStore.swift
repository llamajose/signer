import Foundation
import Observation

/// Imported .p12 certificates and their .mobileprovision profiles, for
/// signing without the Apple ID. Files live in Application Support (excluded
/// from backup); .p12 passwords live in the Keychain.
@MainActor
@Observable
final class CertificateStore {
    static let shared = CertificateStore()

    struct StoredProfile: Codable, Hashable, Identifiable {
        var id: String { uuid }
        let uuid: String
        let name: String
        let appId: String
        let kind: String
        let expiresAt: Date
        let deviceCount: Int
        let entitlementKeys: [String]
    }

    struct StoredCertificate: Codable, Hashable, Identifiable {
        let id: String
        let name: String
        let teamId: String?
        let serialNumber: String
        let expiresAt: Date
        var profiles: [StoredProfile]
    }

    private(set) var certificates: [StoredCertificate] = []
    private(set) var statuses: [String: CertificateStatus] = [:]
    private(set) var checking: Set<String> = []

    @ObservationIgnored private let keychain = KeychainStore(service: "com.llamajose.signer.p12")

    private init() {
        load()
    }

    func certificate(_ id: String?) -> StoredCertificate? {
        guard let id else { return nil }
        return certificates.first { $0.id == id }
    }

    // MARK: Import

    /// Reads and checks a .p12 (wrong passwords are rejected), then keeps it.
    @discardableResult
    func importP12(_ url: URL, password: String) throws -> StoredCertificate {
        let data = try Self.read(url)
        let info = try readP12(p12: data, password: password)
        if let existing = certificates.first(where: { $0.serialNumber == info.serialNumber }) {
            keychain.set(key: existing.id, value: password)
            return existing
        }
        let id = UUID().uuidString
        let dir = Self.folder(id)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("profiles"), withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent("certificate.p12"), options: .completeFileProtection)
        try info.certificateDer.write(to: dir.appendingPathComponent("certificate.der"))
        keychain.set(key: id, value: password)
        let stored = StoredCertificate(
            id: id, name: info.commonName ?? "Certificate", teamId: info.teamId,
            serialNumber: info.serialNumber,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(info.expiresAt)), profiles: [])
        certificates.append(stored)
        save()
        Task { await check(id) }
        return stored
    }

    /// Adds profiles to a certificate. Profiles made for other certificates
    /// are refused. Returns the names of the profiles added.
    func addProfiles(_ urls: [URL], to certId: String, deviceUdid: String?) throws -> [String] {
        guard let index = certificates.firstIndex(where: { $0.id == certId }) else { return [] }
        var added: [String] = []
        var problems: [String] = []
        for url in urls {
            do {
                let data = try Self.read(url)
                let info = try readMobileprovision(data: data, deviceUdid: deviceUdid)
                guard info.certificateSerials.contains(where: { $0.caseInsensitiveCompare(certificates[index].serialNumber) == .orderedSame }) else {
                    problems.append("\(url.lastPathComponent) was made for a different certificate.")
                    continue
                }
                guard info.kind != .appStore else {
                    problems.append("\(info.name) is an App Store profile; those can't install apps directly.")
                    continue
                }
                let file = Self.folder(certId).appendingPathComponent("profiles/\(info.uuid).mobileprovision")
                try data.write(to: file, options: .atomic)
                certificates[index].profiles.removeAll { $0.uuid == info.uuid }
                certificates[index].profiles.append(StoredProfile(
                    uuid: info.uuid, name: info.name, appId: info.appId, kind: Self.kindName(info.kind),
                    expiresAt: Date(timeIntervalSince1970: TimeInterval(info.expiresAt)),
                    deviceCount: Int(info.deviceCount), entitlementKeys: info.entitlementKeys))
                added.append(info.name)
                if info.includesDevice == false {
                    problems.append("\(info.name) doesn't include this \(Device.model), so apps signed with it won't install here.")
                }
            } catch {
                problems.append("\(url.lastPathComponent): \(PortalModel.message(for: error) ?? error.localizedDescription)")
            }
        }
        save()
        if !problems.isEmpty { throw StoreError(message: problems.joined(separator: "\n")) }
        return added
    }

    func removeProfile(_ profile: StoredProfile, from certId: String) {
        guard let index = certificates.firstIndex(where: { $0.id == certId }) else { return }
        try? FileManager.default.removeItem(at: Self.folder(certId).appendingPathComponent("profiles/\(profile.uuid).mobileprovision"))
        certificates[index].profiles.removeAll { $0.uuid == profile.uuid }
        save()
    }

    func remove(_ cert: StoredCertificate) {
        try? FileManager.default.removeItem(at: Self.folder(cert.id))
        keychain.remove(key: cert.id)
        certificates.removeAll { $0.id == cert.id }
        statuses[cert.id] = nil
        save()
    }

    // MARK: Signing

    /// What Rust needs to sign with this certificate, or nil if it's gone.
    func signing(for id: String?) -> CertificateSigning? {
        guard let id, let cert = certificate(id), let password = keychain.get(key: id),
              let p12 = try? Data(contentsOf: Self.folder(id).appendingPathComponent("certificate.p12")) else { return nil }
        let profiles = cert.profiles.compactMap {
            try? Data(contentsOf: Self.folder(id).appendingPathComponent("profiles/\($0.uuid).mobileprovision"))
        }
        return CertificateSigning(p12: p12, password: password, profiles: profiles)
    }

    // MARK: Status

    func check(_ id: String) async {
        guard !checking.contains(id),
              let der = try? Data(contentsOf: Self.folder(id).appendingPathComponent("certificate.der")) else { return }
        checking.insert(id)
        defer { checking.remove(id) }
        if let status = try? await certificateStatus(der: der) {
            statuses[id] = status
        }
    }

    func checkAll() async {
        for cert in certificates { await check(cert.id) }
    }

    // MARK: Helpers

    struct StoreError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func kindName(_ kind: ProfileKind) -> String {
        switch kind {
        case .development: "Development"
        case .adHoc: "Ad Hoc"
        case .enterprise: "Enterprise"
        case .appStore: "App Store"
        }
    }

    private static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    private static var directory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        var dir = base.appendingPathComponent("certificates", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    private static func folder(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }

    private static var listURL: URL { directory.appendingPathComponent("certificates.json") }

    private func load() {
        guard let data = try? Data(contentsOf: Self.listURL),
              let saved = try? JSONDecoder().decode([StoredCertificate].self, from: data) else { return }
        certificates = saved
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(certificates) else { return }
        try? data.write(to: Self.listURL, options: .atomic)
    }
}
