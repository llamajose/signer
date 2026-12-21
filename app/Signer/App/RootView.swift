import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountModel.self) private var account
    @Environment(PortalModel.self) private var portal
    @Environment(SourcesModel.self) private var sources

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            AppsView()
                .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
                .tag(AppModel.Tab.apps)
                .badge(sources.updateCount)
            SourcesView()
                .tabItem { Label("Sources", systemImage: "tray.full") }
                .tag(AppModel.Tab.sources)
            ImportView()
                .tabItem { Label("Import", systemImage: "square.and.arrow.down") }
                .tag(AppModel.Tab.import)
            AccountView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppModel.Tab.account)
            LogsView()
                .tabItem { Label("Logs", systemImage: "list.bullet.rectangle") }
                .tag(AppModel.Tab.logs)
        }
        // App-wide prompts: they can be triggered from any tab.
        .sheet(isPresented: Binding(
            get: { account.pendingPrompt != nil },
            set: { presented in if !presented { account.answerPrompt(.cancel) } }
        )) {
            if let prompt = account.pendingPrompt {
                TwoFactorSheet(prompt: prompt) { account.answerPrompt($0) }
            }
        }
        .background {
            Color.clear.sheet(isPresented: Binding(
                get: { portal.revokeCandidates != nil },
                set: { presented in if !presented { portal.answerRevoke([]) } }
            )) {
                if let candidates = portal.revokeCandidates {
                    RevokeCertificatesSheet(certificates: candidates) { portal.answerRevoke($0) }
                }
            }
        }
        // Settings › Appearance.
        .tint(AppAppearance.shared.theme.color)
        .preferredColorScheme(AppAppearance.shared.mode.scheme)
    }
}

#Preview {
    let services = AppServices.shared
    return RootView()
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
}
