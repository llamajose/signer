import SwiftUI

/// Browse Cydia/Sileo repos and add a tweak (plus its libraries) to the app.
struct TweakRepoBrowser: View {
    let bundleId: String
    let onAdd: (TweakRepos.Download) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var repos = TweakRepos.shared
    @State private var search = ""
    @State private var repoFilter: String?
    @AppStorage("tweakRepoAnyAppOnly") private var anyAppOnly = false
    @State private var adding: String?
    @State private var addError: String?
    @State private var managing = false

    private var shown: [RepoListing] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return repos.listings.filter { listing in
            if let repoFilter, listing.repoUrl != repoFilter { return false }
            if anyAppOnly, !TweakRepos.anyApp.contains(listing.package.id) { return false }
            guard !query.isEmpty else { return true }
            let p = listing.package
            return p.name.localizedCaseInsensitiveContains(query)
                || p.id.localizedCaseInsensitiveContains(query)
                || (p.author?.localizedCaseInsensitiveContains(query) ?? false)
                || (p.description?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                let failed = repos.urls.filter { repos.errors[$0] != nil }
                if !failed.isEmpty {
                    Section {
                        ForEach(failed, id: \.self) { url in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(repos.name(of: url)).font(.subheadline.weight(.medium))
                                Text(repos.errors[url] ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Label("Couldn't load", systemImage: "exclamationmark.triangle")
                    }
                }

                Section {
                    Picker("Show", selection: $anyAppOnly) {
                        Text("All Tweaks").tag(false)
                        Text("Works in Any App").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                let listings = shown
                Section {
                    if listings.isEmpty {
                        if repos.isLoading {
                            HStack { ProgressView(); Text("Loading repos…").foregroundStyle(.secondary) }
                        } else {
                            Text(search.isEmpty ? "No packages." : "No packages match \"\(search)\".")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(listings.prefix(400)) { listing in
                        row(listing)
                    }
                } footer: {
                    if anyAppOnly {
                        Text("Checked to load into any app and work inside it: 120 Hz, music, touches, logs, scrolling, web dark mode, text menu and keyboard tweaks. They run only in the app you add them to, with default settings.")
                    } else {
                        Text("Only free rootless (arm64) packages are listed. Tweaks made for SpringBoard or other system apps won't work inside a sideloaded app.")
                    }
                }
            }
            .searchable(text: $search, prompt: "Search tweaks")
            .navigationTitle("Tweak Repos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Picker("Repo", selection: $repoFilter) {
                            Text("All Repos").tag(String?.none)
                            ForEach(repos.urls, id: \.self) { url in
                                Text(repos.name(of: url)).tag(String?.some(url))
                            }
                        }
                    } label: {
                        Image(systemName: repoFilter == nil
                              ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    Button { managing = true } label: { Image(systemName: "shippingbox") }
                }
            }
            .overlay(alignment: .top) {
                if repos.isLoading && !repos.listings.isEmpty {
                    ProgressView().padding(8)
                }
            }
            .task { await repos.loadAll() }
            .refreshable { await repos.loadAll(force: true) }
            .sheet(isPresented: $managing) { RepoListView() }
            .alert("Couldn't add tweak", isPresented: Binding(get: { addError != nil }, set: { if !$0 { addError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(addError ?? "")
            }
            .interactiveDismissDisabled(adding != nil)
        }
    }

    private func row(_ listing: RepoListing) -> some View {
        let p = listing.package
        return HStack(spacing: 12) {
            AsyncImage(url: p.iconUrl.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "puzzlepiece.extension").foregroundStyle(.secondary)
            }
            .frame(width: 40, height: 40)
            .background(Color(.secondarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(p.name).font(.body.weight(.medium)).lineLimit(1)
                    if TweakRepos.anyApp.contains(p.id) {
                        Text("Any App")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                if let description = p.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Text([p.version, p.author, listing.repoName].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if adding == listing.id {
                ProgressView()
            } else {
                Button { add(listing) } label: {
                    Image(systemName: "plus.circle.fill").font(.title2)
                }
                .buttonStyle(.borderless)
                .disabled(adding != nil)
            }
        }
        .contextMenu {
            if let depiction = p.depictionUrl.flatMap(URL.init(string:)) {
                Link(destination: depiction) { Label("View Details", systemImage: "safari") }
            }
            Button { UIPasteboard.general.string = p.id } label: { Label("Copy Package ID", systemImage: "doc.on.doc") }
        }
    }

    private func add(_ listing: RepoListing) {
        adding = listing.id
        Task {
            defer { adding = nil }
            do {
                let result = try await repos.download(listing, for: bundleId)
                onAdd(result)
                dismiss()
            } catch {
                addError = PortalModel.message(for: error) ?? error.localizedDescription
            }
        }
    }
}

/// Add and remove repos.
private struct RepoListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var repos = TweakRepos.shared
    @State private var newUrl = ""
    @State private var addingRepo = false
    @State private var addError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("https://repo.example.com", text: $newUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .onSubmit(addRepo)
                        if addingRepo {
                            ProgressView()
                        } else {
                            Button("Add", action: addRepo).disabled(newUrl.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                } header: {
                    Text("Add Repo")
                } footer: {
                    if let addError { Text(addError).foregroundStyle(.red) }
                }

                Section {
                    ForEach(repos.urls, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(repos.name(of: url)).font(.body.weight(.medium))
                                Spacer()
                                if repos.loading.contains(url) {
                                    ProgressView()
                                } else if let index = repos.indexes[url] {
                                    Text("\(index.packages.count)").foregroundStyle(.secondary)
                                }
                            }
                            Text(url).font(.caption).foregroundStyle(.secondary)
                            if let error = repos.errors[url] {
                                Text(error).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for url in offsets.map({ repos.urls[$0] }) { repos.remove(url) }
                    }
                } header: {
                    Text("Repos")
                } footer: {
                    Text("Numbers are free rootless packages. Paid tweaks can't be downloaded here.")
                }

                Section {
                    Button("Restore Default Repos") {
                        repos.restoreDefaults()
                        Task { await repos.loadAll() }
                    }
                }
            }
            .navigationTitle("Repos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func addRepo() {
        let url = newUrl.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty, !addingRepo else { return }
        addingRepo = true
        addError = nil
        Task {
            defer { addingRepo = false }
            do {
                try await repos.add(url)
                newUrl = ""
            } catch {
                addError = PortalModel.message(for: error) ?? error.localizedDescription
            }
        }
    }
}
