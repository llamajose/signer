import SwiftUI

enum SourceRoute: Hashable {
    case source(URL)
    case app(String)
    case allApps
}

struct SourcesView: View {
    @Environment(SourcesModel.self) private var sources
    @State private var path: [SourceRoute] = []
    @State private var search = ""
    @State private var query = ""
    @State private var adding = false
    @State private var newURL = ""
    @State private var isAdding = false
    @State private var addError: String?
    @State private var importing = false


    var body: some View {
        @Bindable var sources = sources
        NavigationStack(path: $path) {
            List {
                if !sources.queue.jobs.isEmpty {
                    Section {
                        ForEach(sources.queue.jobs) { job in
                            DownloadRow(job: job)
                                .swipeActions {
                                    Button(job.state == .downloading ? "Cancel" : "Remove", systemImage: "xmark",
                                           role: .destructive) {
                                        sources.queue.remove(job.id)
                                    }
                                }
                        }
                    } header: {
                        Text("Downloads")
                    } footer: {
                        Text("Downloads continue in the background. Signing and installing need Signer open.")
                    }
                }

                if search.trimmed.isEmpty {
                    Section {
                        ForEach(sources.urls, id: \.self) { url in
                            NavigationLink(value: SourceRoute.source(url)) {
                                SourceRow(url: url)
                            }
                            .swipeActions(edge: .leading) {
                                Button("Copy Link", systemImage: "doc.on.doc") { Self.copy([url]) }
                                    .tint(.accentColor)
                            }
                            .contextMenu {
                                Button("Copy Link", systemImage: "doc.on.doc") { Self.copy([url]) }
                                ShareLink(item: url) { Label("Share Link", systemImage: "square.and.arrow.up") }
                                Button("Remove Source", systemImage: "trash", role: .destructive) { sources.remove(url) }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets { sources.remove(sources.urls[index]) }
                        }
                        .onMove { sources.move(from: $0, to: $1) }
                        if isAdding {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Adding source…").foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Sources")
                    } footer: {
                        if sources.urls.isEmpty {
                            Text("Tap + to add an AltStore or SideStore source, or ••• › Import Sources to bring them over from another signer.")
                        }
                    }

                    if !sources.allApps.isEmpty {
                        Section {
                            NavigationLink(value: SourceRoute.allApps) {
                                HStack(spacing: 12) {
                                    Image(systemName: "square.grid.2x2.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 40, height: 40)
                                        .background(Color.accentColor.opacity(0.15),
                                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("All Apps").font(.headline)
                                        Text("\(sources.allApps.count) apps · sort and filter")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    if !sources.recentlyAdded.isEmpty {
                        Section {
                            ForEach(sources.recentlyAdded.prefix(10)) { app in
                                NavigationLink(value: SourceRoute.app(app.id)) {
                                    SourceAppRow(app: app, showsDate: true)
                                }
                            }
                        } header: {
                            Text("Recently Added")
                        }
                    }
                } else {
                    FilteredSourceApps(apps: sources.allApps, query: query, sort: .name,
                                       filter: SourceAppFilter()) { results in
                        Section {
                            ForEach(results) { app in
                                NavigationLink(value: SourceRoute.app(app.id)) {
                                    SourceAppRow(app: app)
                                }
                            }
                        } footer: {
                            if results.isEmpty, !query.isEmpty { Text("No apps match “\(query.trimmed)”.") }
                        }
                    }
                }
            }
            .navigationTitle("Sources")
            .searchable(text: $search, prompt: "Search apps")
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
                guard !Task.isCancelled else { return }
                query = search
            }
            .refreshable { await sources.refreshAll(force: true) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Source", systemImage: "plus") {
                        newURL = UIPasteboard.general.hasURLs ? (UIPasteboard.general.url?.absoluteString ?? "") : ""
                        adding = true
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Import Sources…", systemImage: "square.and.arrow.down") { importing = true }
                        Button("Copy All Links", systemImage: "doc.on.doc") { Self.copy(sources.urls) }
                            .disabled(sources.urls.isEmpty)
                        if !sources.urls.isEmpty {
                            ShareLink(item: sources.urls.map(\.absoluteString).joined(separator: "\n")) {
                                Label("Share All Links", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
            }
            .alert("Add Source", isPresented: $adding) {
                TextField("https://…/source.json", text: $newURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") { add(newURL) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Paste an AltStore or SideStore source URL.")
            }
            .alert("Couldn't Add Source", isPresented: Binding(
                get: { addError != nil || sources.linkError != nil },
                set: { if !$0 { addError = nil; sources.linkError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(addError ?? sources.linkError ?? "")
            }
            .sheet(isPresented: $importing) { ImportSourcesView() }
            .navigationDestination(for: SourceRoute.self) { route in
                switch route {
                case .source(let url): SourceDetailView(url: url)
                case .app(let id): SourceAppDetailView(appID: id)
                case .allApps: SourceAppsView()
                }
            }
            .task { await sources.refreshAll(force: false) }
            .onChange(of: sources.openAppRequest) { _, id in
                guard let id else { return }
                path = [.app(id)]
                sources.openAppRequest = nil
            }
            .onChange(of: sources.openRequest) { _, url in
                guard let url else { return }
                path = [.source(url)]
                sources.openRequest = nil
            }
        }
    }

    /// One link per line: what Feather, KSign and ESign import.
    static func copy(_ urls: [URL]) {
        UIPasteboard.general.string = urls.map(\.absoluteString).joined(separator: "\n")
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func add(_ text: String) {
        guard !text.trimmed.isEmpty else { return }
        isAdding = true
        Task {
            defer { isAdding = false }
            do {
                let url = try await sources.add(text)
                path = [.source(url)]
            } catch {
                addError = error.localizedDescription
            }
        }
    }
}

// MARK: - Rows

private struct SourceRow: View {
    @Environment(SourcesModel.self) private var sources
    let url: URL

    var body: some View {
        let source = sources.sources[url]
        HStack(spacing: 12) {
            RemoteIcon(url: source?.iconURL, size: 40, placeholder: "tray.full")
            VStack(alignment: .leading, spacing: 2) {
                Text(source?.name ?? url.host() ?? url.absoluteString).font(.headline).lineLimit(1)
                if let error = sources.errors[url] {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                } else if let source {
                    Text("\(source.apps.count) app\(source.apps.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if sources.loading.contains(url) { ProgressView() }
        }
    }
}

struct SourceAppRow: View {
    @Environment(SourcesModel.self) private var sources
    let app: SourceApp
    var showsSource = false
    var showsDate = false

    var body: some View {
        HStack(spacing: 12) {
            RemoteIcon(url: app.iconURL, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let subtitle = app.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            status
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        var parts = [app.developerName, app.latest?.version].compactMap { $0 }
        if showsDate, let date = app.addedDate {
            parts.append(date.formatted(.relative(presentation: .named)))
        }
        if showsSource { parts.append(app.sourceName) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var status: some View {
        // Only the downloading row reads progress, so ticks don't redraw the list.
        if sources.isDownloading(app.id) {
            DownloadProgress(key: app.id).frame(width: 44)
        } else if let installed = sources.libraryApp(for: app) {
            if let latest = app.latest, latest.isNewer(than: installed), sources.isUpdateSource(app, for: installed) {
                Badge(text: "Update", color: .accentColor)
            } else {
                Badge(text: "In Library", color: .secondary)
            }
        }
    }
}

/// A progress bar that's the only view watching one download's progress.
struct DownloadProgress: View {
    @Environment(SourcesModel.self) private var sources
    let key: String

    var body: some View {
        ProgressView(value: sources.downloadFraction(key) ?? 0)
    }
}

struct DownloadRow: View {
    @Environment(SourcesModel.self) private var sources
    let job: DownloadJob

    var body: some View {
        HStack(spacing: 12) {
            RemoteIcon(url: job.iconURL, size: 40, placeholder: job.kind == .link ? "link" : "app.dashed")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(job.appName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(job.version).font(.caption).foregroundStyle(.secondary)
                    if job.kind == .update { Badge(text: "Update", color: .accentColor) }
                    if job.kind == .link { Badge(text: "Link", color: .secondary) }
                }
                switch job.state {
                case .downloading:
                    ProgressView(value: sources.queue.fraction(job))
                    Text(sizeText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                case .ready:
                    Text(job.kind == .update ? "Downloaded, ready to install" : "Downloaded, ready to sign")
                        .font(.caption).foregroundStyle(.green)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            switch job.state {
            case .downloading:
                EmptyView()
            case .ready:
                Button(job.kind == .update ? "Install" : "Sign") {
                    Task { await sources.process(jobID: job.id) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .failed:
                Button("Retry") { sources.queue.retry(job.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var sizeText: String {
        let written = sources.queue.bytes[job.id]?.written ?? 0
        let expected = sources.queue.bytes[job.id].map(\.expected).flatMap { $0 > 0 ? $0 : nil } ?? job.expectedBytes
        var parts = [ByteCountFormatter.string(fromByteCount: written, countStyle: .file)]
        if let expected {
            parts[0] += " of " + ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
        }
        if let speed = sources.queue.speeds[job.id], speed > 1 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s")
        }
        if let left = sources.queue.timeLeft(job) {
            parts.append(Self.timeLeftText(left))
        }
        return parts.joined(separator: " · ")
    }

    static func timeLeftText(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<60: return "\(max(1, Int(seconds))) s left"
        case ..<3600: return "\(Int((seconds / 60).rounded())) min left"
        default: return String(format: "%.1f h left", seconds / 3600)
        }
    }
}

struct RemoteIcon: View {
    let url: URL?
    var size: CGFloat = 48
    var placeholder = "app.dashed"

    @State private var image: UIImage?

    init(url: URL?, size: CGFloat = 48, placeholder: String = "app.dashed") {
        self.url = url
        self.size = size
        self.placeholder = placeholder
        // Already-loaded icons show on the first frame, so scrolling back doesn't flash.
        _image = State(initialValue: IconCache.shared.cached(url, points: size))
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: placeholder)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.22)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .task(id: url) {
            guard let url else { image = nil; return }
            if let cached = IconCache.shared.cached(url, points: size) { image = cached; return }
            image = nil
            image = await IconCache.shared.load(url, points: size)
        }
    }
}

// MARK: - One source

private struct SourceDetailView: View {
    @Environment(SourcesModel.self) private var sources
    @Environment(\.dismiss) private var dismiss
    let url: URL
    @AppStorage("sourceAppsSort") private var sort: SourceAppSort = .recentlyAdded
    @State private var filter = SourceAppFilter()
    @State private var search = ""
    @State private var query = ""

    /// This source's apps in the same name order as `allApps`.
    private var apps: [SourceApp] { sources.allApps.filter { $0.sourceURL == url } }

    var body: some View {
        let source = sources.sources[url]
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteIcon(url: source?.iconURL, size: 60, placeholder: "tray.full")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source?.name ?? url.host() ?? "Source").font(.title3.weight(.semibold))
                        if let subtitle = source?.subtitle {
                            Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                }
                .padding(.vertical, 4)
                if let error = sources.errors[url] {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }

            FilteredSourceApps(apps: apps, query: query, sort: sort, filter: filter) { shown in
                Section {
                    ForEach(shown) { app in
                        NavigationLink(value: SourceRoute.app(app.id)) {
                            SourceAppRow(app: app)
                        }
                    }
                } header: {
                    SourceAppFilterChips(sort: $sort, filter: $filter, count: shown.count)
                        .textCase(nil)
                        .padding(.horizontal, -16)
                } footer: {
                    if shown.isEmpty, !apps.isEmpty { Text("No apps match.") }
                }
            }

            Section {
                Button("Copy Link", systemImage: "doc.on.doc") { SourcesView.copy([url]) }
                ShareLink(item: url) { Label("Share Link", systemImage: "square.and.arrow.up") }
                if let website = source?.website {
                    Link(destination: website) { Label("Website", systemImage: "safari") }
                }
                Button("Remove Source", systemImage: "trash", role: .destructive) {
                    sources.remove(url)
                    dismiss()
                }
            } footer: {
                Text(url.absoluteString).textSelection(.enabled)
            }
        }
        .navigationTitle(source?.name ?? "Source")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search this source")
        .task(id: search) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            query = search
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SourceAppFilterMenu(sort: $sort, filter: $filter, showsSourcePicker: false)
            }
        }
        .refreshable { await sources.refresh(url) }
    }
}
