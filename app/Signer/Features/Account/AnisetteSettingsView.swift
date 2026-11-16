import SwiftUI

struct AnisetteSettingsView: View {
    @Environment(AccountModel.self) private var account

    var body: some View {
        @Bindable var account = account
        Form {
            Section {
                TextField("https://ani.example.com", text: $account.anisetteURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Server URL")
            } footer: {
                Text("Any anisette v3 server works. If sign-in hangs or fails with an anisette error, the server is usually down — switch servers and try again. Takes effect on the next sign-in.")
            }

            Section {
                Button("Reset to Default") {
                    account.anisetteURL = defaultAnisetteUrl()
                }
                .disabled(account.anisetteURL == defaultAnisetteUrl())
            }
        }
        .navigationTitle("Anisette Server")
        .navigationBarTitleDisplayMode(.inline)
    }
}
