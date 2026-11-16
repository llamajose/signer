import SwiftUI

@main
struct SignerApp: App {
    @State private var model = AppModel()
    @State private var account = AccountModel()
    @State private var portal = PortalModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(account)
                .environment(portal)
                .environment(LogStore.shared)
                .task {
                    model.startCore()
                    if model.isCoreReady {
                        await account.restoreSession()
                    }
                }
        }
    }
}
