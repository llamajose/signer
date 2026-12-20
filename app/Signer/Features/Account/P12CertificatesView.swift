import SwiftUI
import UniformTypeIdentifiers

/// Account → Certificates: imported .p12 files and their profiles.
struct P12CertificatesView: View {
    @State private var store = CertificateStore.shared
    @State private var importingP12 = false
    @State private var pendingP12: URL?
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        List {
            if store.certificates.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Certificates", systemImage: "key.horizontal")
                    } description: {
                        Text("Import a .p12 and its .mobileprovision files to sign without your Apple ID, like KSign or ESign.")
                    } actions: {
                        Button("Import .p12") { importingP12 = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Section {
                    ForEach(store.certificates) { cert in
                        NavigationLink {
                            P12CertificateDetailView(certId: cert.id)
                        } label: {
                            CertificateListRow(cert: cert, status: store.statuses[cert.id])
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { store.remove(store.certificates[index]) }
                    }
                } footer: {
                    Text("Pick a certificate under Sign with on the Customize screen. Signing with a certificate doesn't use Apple's servers; the app gets only the capabilities its profile has.")
                }
            }
        }
        .navigationTitle("Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Import .p12", systemImage: "plus") { importingP12 = true }
            }
        }
        .fileImporter(isPresented: $importingP12, allowedContentTypes: [.pkcs12, .data]) { result in
            if case .success(let url) = result {
                pendingP12 = url
                password = ""
            }
        }
        .alert("Password for \(pendingP12?.lastPathComponent ?? "the .p12")", isPresented: Binding(
            get: { pendingP12 != nil }, set: { if !$0 { pendingP12 = nil } }
        )) {
            SecureField("Password", text: $password)
            Button("Import") { importPending() }
            Button("Cancel", role: .cancel) { pendingP12 = nil }
        } message: {
            Text("The password is kept in this \(Device.model)'s Keychain.")
        }
        .alert("Couldn't Import", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .refreshable { await store.checkAll() }
        .task { await store.checkAll() }
    }

    private func importPending() {
        guard let url = pendingP12 else { return }
        pendingP12 = nil
        do {
            try store.importP12(url, password: password)
        } catch {
            self.error = PortalModel.message(for: error) ?? error.localizedDescription
        }
    }
}

private struct CertificateListRow: View {
    let cert: CertificateStore.StoredCertificate
    let status: CertificateStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(cert.name).font(.headline).lineLimit(2)
            HStack(spacing: 6) {
                if let status {
                    Badge(text: CertificateChecker.title(status.state), color: CertificateChecker.color(status.state))
                }
                Text("\(cert.profiles.count) profile\(cert.profiles.count == 1 ? "" : "s") · until \(cert.expiresAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct P12CertificateDetailView: View {
    @Environment(PortalModel.self) private var portal
    @State private var store = CertificateStore.shared
    let certId: String
    @State private var addingProfiles = false
    @State private var message: String?

    static let profileType = UTType(filenameExtension: "mobileprovision") ?? .data

    var body: some View {
        if let cert = store.certificate(certId) {
            List {
                Section {
                    LabeledContent("Name") { Text(cert.name).multilineTextAlignment(.trailing) }
                    if let team = cert.teamId { LabeledContent("Team", value: team) }
                    LabeledContent("Expires", value: cert.expiresAt.formatted(date: .abbreviated, time: .omitted))
                    LabeledContent("Serial") { Text(cert.serialNumber).font(.caption.monospaced()).textSelection(.enabled) }
                    LabeledContent("Status") {
                        if store.checking.contains(cert.id) {
                            ProgressView()
                        } else if let status = store.statuses[cert.id] {
                            Text(CertificateChecker.title(status.state)).foregroundStyle(CertificateChecker.color(status.state))
                        } else {
                            Button("Check") { Task { await store.check(cert.id) } }
                        }
                    }
                } footer: {
                    if let status = store.statuses[cert.id], status.state == .revoked {
                        Text("Apple revoked this certificate. Apps signed with it won't open.").foregroundStyle(.red)
                    }
                }

                Section {
                    ForEach(cert.profiles) { profile in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).font(.subheadline.weight(.semibold))
                            Text("\(profile.kind) · \(profile.appId) · until \(profile.expiresAt.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                            if profile.entitlementKeys.contains("com.apple.developer.kernel.increased-memory-limit") {
                                Text("Increased memory limit").font(.caption2).foregroundStyle(.tint)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { store.removeProfile(cert.profiles[index], from: cert.id) }
                    }
                    Button("Add Profiles", systemImage: "plus") { addingProfiles = true }
                } header: {
                    Text("Profiles")
                } footer: {
                    Text(message ?? "A wildcard profile (*) signs any app with its own bundle ID. A profile for one app ID sets the app to that bundle ID; each extension then needs a matching profile too, or set App extensions to Remove.")
                }
            }
            .navigationTitle(cert.name)
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $addingProfiles, allowedContentTypes: [Self.profileType, .data],
                          allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                do {
                    let added = try store.addProfiles(urls, to: cert.id, deviceUdid: portal.udid)
                    message = "Added \(added.joined(separator: ", "))."
                } catch {
                    message = error.localizedDescription
                }
            }
        } else {
            ContentUnavailableView("Certificate Removed", systemImage: "key.slash")
        }
    }
}
