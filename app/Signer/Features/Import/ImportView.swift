import SwiftUI

struct ImportView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("Import an IPA", systemImage: "square.and.arrow.down")
            } description: {
                Text("Pick an IPA from Files to sign and install it.")
            } actions: {
                Button("Choose IPA") {}
                    .buttonStyle(.borderedProminent)
                    .disabled(true) // wired up in the signing step
            }
            .navigationTitle("Import")
        }
    }
}
