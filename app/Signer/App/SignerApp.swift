import SwiftUI

@main
struct SignerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let services = AppServices.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(services.model)
                .environment(services.account)
                .environment(services.portal)
                .environment(services.library)
                .environment(services.signer)
                .environment(services.devPortal)
                .environment(services.installer)
                .environment(services.refresher)
                .environment(services.sources)
                .environment(LogStore.shared)
                .onOpenURL { url in
                    // signer://source?url=… adds a source
                    if url.scheme?.lowercased() == "signer" {
                        Task { await services.sources.handle(url) }
                        return
                    }
                    // "Open in Signer" / share sheet with an .ipa
                    guard url.pathExtension.lowercased() == "ipa" else { return }
                    services.model.selectedTab = .import
                    Task { await services.signer.load(url) }
                }
                .task {
                    _ = await services.ensureSignedIn(interactive: true)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { BackgroundRefresh.schedule() }
                    if phase == .active {
                        ConnectionModel.shared.startLoopbackIfNeeded()
                        ConnectionModel.shared.refresh(force: true)
                        StorageModel.shared.cleanAtLaunch()
                    }
                }
        }
    }
}
