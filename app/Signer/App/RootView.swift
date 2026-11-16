import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            AppsView()
                .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
            ImportView()
                .tabItem { Label("Import", systemImage: "square.and.arrow.down") }
            AccountView()
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
            LogsView()
                .tabItem { Label("Logs", systemImage: "list.bullet.rectangle") }
        }
    }
}

#Preview {
    RootView()
        .environment(AppModel())
        .environment(AccountModel())
        .environment(PortalModel())
        .environment(LogStore.shared)
}
