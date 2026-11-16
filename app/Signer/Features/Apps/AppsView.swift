import SwiftUI

struct AppsView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView(
                "No apps yet",
                systemImage: "app.dashed",
                description: Text("Apps you sign and install show up here with their days left."))
                .navigationTitle("Apps")
        }
    }
}
