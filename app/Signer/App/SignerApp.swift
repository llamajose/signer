import SwiftUI

@main
struct SignerApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(LogStore.shared)
                .task { model.startCore() }
        }
    }
}
