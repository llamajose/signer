import SwiftUI

/// Settings › Storage: what Signer keeps on disk, clean-up, and apps by size.
struct StorageView: View {
    @Environment(AppLibrary.self) private var library
    @State private var storage = StorageModel.shared
    @State private var removing: LibraryApp?

    var body: some View {
        Form {
            Section {
                LabeledContent("Total") {
                    if let usage = storage.usage {
                        Text(StorageModel.format(usage.total))
                    } else {
                        ProgressView()
                    }
                }
                .font(.headline)
                if let usage = storage.usage {
                    row("Original IPAs", usage.originals, "Kept to refresh and edit apps")
                    row("Signed IPAs", usage.signed, "Used to share and reinstall")
                    if usage.downloads > 0 { row("Downloads", usage.downloads, "Waiting to be signed") }
                    row("Other", usage.other, "Sources, certificates, caches, settings")
                }
            }

            Section {
                if let usage = storage.usage {
                    row("Unpacked apps", usage.unpacked, "Recreated from the signed IPA when needed")
                    row("Removed apps", usage.leftovers, "Folders left by removed apps and stopped refreshes")
                    row("Imported files", usage.imports, "Copies of IPAs you opened or shared to Signer")
                    row("Unfinished downloads", usage.staleDownloads, "Cancelled or failed downloads")
                }
                Button {
                    Task { await storage.cleanUp() }
                } label: {
                    HStack {
                        Label("Clean Up", systemImage: "sparkles")
                        Spacer()
                        if storage.cleaning {
                            ProgressView()
                        } else if let usage = storage.usage, usage.cleanable > 0 {
                            Text(StorageModel.format(usage.cleanable)).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(storage.cleaning || storage.busyReason != nil || (storage.usage?.cleanable ?? 0) == 0)
            } header: {
                Text("Safe to Delete")
            } footer: {
                if let reason = storage.busyReason {
                    Text(reason)
                } else if let freed = storage.lastFreed {
                    Text("Freed \(StorageModel.format(freed)). Signer also cleans these up each time it opens.")
                } else {
                    Text("Nothing here is needed: your apps keep working and can still be refreshed, reinstalled and shared. Signer also cleans these up each time it opens.")
                }
            }

            if let usage = storage.usage, !library.apps.isEmpty {
                Section {
                    ForEach(appsBySize(usage), id: \.app.id) { item in
                        HStack(spacing: 12) {
                            AppIconView(image: library.iconURL(for: item.app).flatMap { UIImage(contentsOfFile: $0.path) }, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.app.name).lineLimit(1)
                                if let version = item.app.version {
                                    Text(version).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(StorageModel.format(item.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { removing = item.app }
                        }
                    }
                } header: {
                    Text("Apps")
                } footer: {
                    Text("Swipe left to remove an app from Signer. It stays on your \(Device.model) until it expires, but Signer can't refresh it anymore.")
                }
            }
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .task { await storage.measure() }
        .refreshable { await storage.measure() }
        .confirmationDialog(
            "Remove \(removing?.name ?? "app") from Signer?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let app = removing {
                    library.remove(app)
                    Task { await storage.measure() }
                }
                removing = nil
            }
        } message: {
            Text("Deletes its original and signed IPAs. The installed app isn't deleted.")
        }
    }

    private func row(_ title: String, _ bytes: Int64, _ detail: String) -> some View {
        LabeledContent {
            Text(StorageModel.format(bytes)).monospacedDigit()
        } label: {
            Text(title)
            Text(detail)
        }
    }

    private func appsBySize(_ usage: StorageUsage) -> [(app: LibraryApp, size: Int64)] {
        library.apps.map { ($0, usage.perApp[$0.id] ?? 0) }.sorted { $0.1 > $1.1 }
    }
}
