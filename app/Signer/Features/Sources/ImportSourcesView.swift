import SwiftUI
import UniformTypeIdentifiers

/// Sources › ••• › Import Sources: paste or pick another signer's source list,
/// check each source, add the ones you keep.
struct ImportSourcesView: View {
    @Environment(SourcesModel.self) private var sources
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var pickingFile = false
    @State private var items: [Item] = []
    @State private var reviewing = false
    @State private var message: String?

    struct Item: Identifiable {
        enum Status {
            case checking
            case ready(AltSource)
            case failed(String)
            case added
        }

        let url: URL
        var status: Status = .checking
        var selected = true
        var id: URL { url }
    }

    var body: some View {
        NavigationStack {
            Group {
                if reviewing { review } else { input }
            }
            .navigationTitle("Import Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if reviewing {
                        Button("Add \(selectedCount)") { addSelected() }
                            .disabled(selectedCount == 0)
                    } else {
                        Button("Find") { find(in: text) }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .fileImporter(isPresented: $pickingFile,
                          allowedContentTypes: [.plainText, .json, .propertyList, .xml, .data]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    message = "Couldn't read that file."
                    return
                }
                start(SourceImport.links(inFile: data))
            }
            .onAppear {
                if text.isEmpty, let clip = UIPasteboard.general.string, !SourceImport.links(in: clip).isEmpty {
                    text = clip
                }
            }
        }
    }

    // MARK: Input

    private var input: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .frame(minHeight: 180)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack {
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        text = UIPasteboard.general.string ?? text
                    }
                    Spacer()
                    Button("Choose File", systemImage: "folder") { pickingFile = true }
                }
                .buttonStyle(.borderless)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let message { Text(message).foregroundStyle(.red) }
                    Text("Paste links from Feather, KSign, ESign (its base64 codes), SideStore or anywhere else, or pick a backup file. Signer finds the source links in it.")
                }
            }
            Section {
                Text("**Feather / KSign:** Sources › + › Export.\n**ESign:** its base64 share codes work; encrypted `source[…]` codes can't be read, so copy the links instead.\n**SideStore:** it has no export, so copy each source's link.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("Getting Your List")
            }
        }
    }

    // MARK: Review

    private var review: some View {
        List {
            Section {
                ForEach($items) { $item in
                    Button {
                        if case .ready = item.status { item.selected.toggle() }
                    } label: {
                        row(item)
                    }
                    .tint(.primary)
                }
            } footer: {
                Text(summary)
            }
        }
    }

    private func row(_ item: Item) -> some View {
        HStack(spacing: 12) {
            switch item.status {
            case .checking:
                ProgressView().frame(width: 24)
            case .ready:
                Image(systemName: item.selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(item.selected ? Color.accentColor : .secondary)
                    .frame(width: 24)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 24)
            case .added:
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
                switch item.status {
                case .ready(let source):
                    Text(source.name).lineLimit(1)
                    Text("\(source.apps.count) apps · \(item.url.host() ?? "")").font(.caption).foregroundStyle(.secondary)
                case .failed(let error):
                    Text(item.url.absoluteString).lineLimit(1).truncationMode(.middle)
                    Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
                case .added:
                    Text(item.url.absoluteString).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Text("Already added").font(.caption).foregroundStyle(.secondary)
                case .checking:
                    Text(item.url.absoluteString).lineLimit(1).truncationMode(.middle)
                    Text("Checking…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var selectedCount: Int {
        items.filter { if case .ready = $0.status { $0.selected } else { false } }.count
    }

    private var summary: String {
        let failed = items.filter { if case .failed = $0.status { true } else { false } }.count
        let existing = items.filter { if case .added = $0.status { true } else { false } }.count
        var parts = ["Found \(items.count)"]
        if existing > 0 { parts.append("\(existing) already added") }
        if failed > 0 { parts.append("\(failed) didn't load") }
        return parts.joined(separator: " · ") + ". Tap a source to skip it."
    }

    // MARK: Actions

    private func find(in text: String) {
        let links = SourceImport.links(in: text)
        if links.isEmpty, text.contains("source[") {
            message = "That's an encrypted ESign code, which Signer can't read. Share your sources from ESign as plain links instead."
            return
        }
        start(links)
    }

    private func start(_ links: [URL]) {
        guard !links.isEmpty else {
            message = "No source links found."
            return
        }
        message = nil
        items = links.map { url in
            sources.urls.contains(url) ? Item(url: url, status: .added, selected: false) : Item(url: url)
        }
        reviewing = true
        let toCheck = items.filter { if case .checking = $0.status { true } else { false } }.map(\.url)
        Task {
            await withTaskGroup(of: (URL, Result<AltSource, Error>).self) { group in
                var pending = toCheck.makeIterator()
                for _ in 0..<4 {
                    guard let url = pending.next() else { break }
                    group.addTask { (url, await sources.check(url)) }
                }
                while let (url, result) = await group.next() {
                    if let index = items.firstIndex(where: { $0.url == url }) {
                        switch result {
                        case .success(let source): items[index].status = .ready(source)
                        case .failure(let error):
                            items[index].status = .failed(error.localizedDescription)
                            items[index].selected = false
                        }
                    }
                    if let next = pending.next() {
                        group.addTask { (next, await sources.check(next)) }
                    }
                }
            }
        }
    }

    private func addSelected() {
        let chosen: [(URL, AltSource)] = items.compactMap { item in
            if case .ready(let source) = item.status, item.selected { (item.url, source) } else { nil }
        }
        sources.add(checked: chosen)
        LogStore.shared.append(level: .info, target: "sources", message: "Imported \(chosen.count) sources")
        dismiss()
    }
}
