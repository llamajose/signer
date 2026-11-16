import SwiftUI

@main
struct SignerApp: App {
    @State private var model = AppModel()
    @State private var account = AccountModel()
    @State private var portal = PortalModel()
    @State private var library = AppLibrary()
    @State private var signer = SignModel()
    @State private var devPortal = DevPortalModel()
    @State private var installer = InstallModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(account)
                .environment(portal)
                .environment(library)
                .environment(signer)
                .environment(devPortal)
                .environment(installer)
                .environment(LogStore.shared)
                .onOpenURL { url in
                    // "Open in Signer" / share sheet with an .ipa
                    guard url.pathExtension.lowercased() == "ipa" else { return }
                    model.selectedTab = .import
                    Task { await signer.load(url) }
                }
                .task {
                    model.startCore()
                    if model.isCoreReady {
                        await account.restoreSession()
                    }
                }
        }
    }
}
