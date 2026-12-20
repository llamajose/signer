import SwiftUI

// MARK: - Sort + filters

enum SourceAppSort: String, CaseIterable, Identifiable {
    case recentlyAdded, recentlyUpdated, name, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyAdded: "Recently Added"
        case .recentlyUpdated: "Recently Updated"
        case .name: "Name"
        case .size: "Smallest First"
        }
    }

    var icon: String {
        switch self {
        case .recentlyAdded: "sparkles"
        case .recentlyUpdated: "clock.arrow.circlepath"
        case .name: "textformat"
        case .size: "arrow.down.circle"
        }
    }
}

struct SourceAppFilter: Hashable {
    var source: URL?
    var category: String?
    var updatesOnly = false
    var notInLibrary = false
    var compatibleOnly = false

    var isActive: Bool { source != nil || category != nil || updatesOnly || notInLibrary || compatibleOnly }

    /// Filters and sorts. `apps` comes in sorted by name.
    @MainActor
    func apply(to apps: [SourceApp], query: String, sort: SourceAppSort, sources: SourcesModel) -> [SourceApp] {
        let query = query.trimmed.lowercased()
        var result = apps.filter { app in
            if let source, app.sourceURL != source { return false }
            if let category, app.category != category { return false }
            if !app.matches(query) { return false }
            if compatibleOnly, app.latest?.supportsThisDevice == false { return false }
            if notInLibrary || updatesOnly {
                let installed = sources.libraryApp(for: app)
                if notInLibrary, installed != nil { return false }
                if updatesOnly {
                    guard let installed, let latest = app.latest, latest.isNewer(than: installed),
                          sources.isUpdateSource(app, for: installed) else { return false }
                }
            }
            return true
        }
        switch sort {
        case .name:
            break
        case .recentlyAdded:
            result.sort { ($0.addedDate ?? .distantPast) > ($1.addedDate ?? .distantPast) }
        case .recentlyUpdated:
            result.sort { ($0.updatedDate ?? .distantPast) > ($1.updatedDate ?? .distantPast) }
        case .size:
            result.sort { ($0.latest?.size ?? .max) < ($1.latest?.size ?? .max) }
        }
        return result
    }
}

extension String {
    /// "utilities" → "Utilities", "photo-video" → "Photo & Video".
    var categoryTitle: String {
        switch self {
        case "photo-video": "Photo & Video"
        case "social": "Social"
        default: split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
    }
}

/// Toolbar menu with the sort and every filter.
struct SourceAppFilterMenu: View {
    @Environment(SourcesModel.self) private var sources
    @Binding var sort: SourceAppSort
    @Binding var filter: SourceAppFilter
    var showsSourcePicker = true

    var body: some View {
        Menu {
            Picker("Sort", selection: $sort) {
                ForEach(SourceAppSort.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            Section("Show") {
                Toggle("Updates Available", systemImage: "arrow.down.app", isOn: $filter.updatesOnly)
                Toggle("Not in Library", systemImage: "square.dashed", isOn: $filter.notInLibrary)
                Toggle("Works on This \(Device.model)", systemImage: "iphone", isOn: $filter.compatibleOnly)
            }
            if showsSourcePicker, sources.urls.count > 1 {
                Picker("Source", selection: $filter.source) {
                    Text("All Sources").tag(URL?.none)
                    ForEach(sources.urls, id: \.self) { url in
                        Text(sources.sources[url]?.name ?? url.host() ?? url.absoluteString).tag(URL?.some(url))
                    }
                }
                .pickerStyle(.menu)
            }
            if !sources.categories.isEmpty {
                Picker("Category", selection: $filter.category) {
                    Text("All Categories").tag(String?.none)
                    ForEach(sources.categories, id: \.self) { Text($0.categoryTitle).tag(String?.some($0)) }
                }
                .pickerStyle(.menu)
            }
            if filter.isActive {
                Button("Clear Filters", systemImage: "xmark.circle", role: .destructive) { filter = SourceAppFilter() }
            }
        } label: {
            Image(systemName: filter.isActive
                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
    }
}

/// Active sort + filters as tappable chips; tapping a filter chip removes it.
struct SourceAppFilterChips: View {
    @Environment(SourcesModel.self) private var sources
    @Binding var sort: SourceAppSort
    @Binding var filter: SourceAppFilter
    let count: Int

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(SourceAppSort.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                } label: {
                    chip(sort.title, icon: "arrow.up.arrow.down", removable: false)
                }
                if let url = filter.source {
                    Button { filter.source = nil } label: {
                        chip(sources.sources[url]?.name ?? url.host() ?? "Source", icon: "tray.full")
                    }
                }
                if let category = filter.category {
                    Button { filter.category = nil } label: { chip(category.categoryTitle, icon: "square.grid.2x2") }
                }
                if filter.updatesOnly {
                    Button { filter.updatesOnly = false } label: { chip("Updates", icon: "arrow.down.app") }
                }
                if filter.notInLibrary {
                    Button { filter.notInLibrary = false } label: { chip("Not in Library", icon: "square.dashed") }
                }
                if filter.compatibleOnly {
                    Button { filter.compatibleOnly = false } label: { chip("Works on This \(Device.model)", icon: "iphone") }
                }
                Text("\(count) app\(count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private func chip(_ title: String, icon: String, removable: Bool = true) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).imageScale(.small)
            Text(title).lineLimit(1)
            if removable { Image(systemName: "xmark").imageScale(.small).foregroundStyle(.secondary) }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(removable ? Color.accentColor.opacity(0.16) : Color(.secondarySystemFill), in: Capsule())
        .foregroundStyle(removable ? Color.accentColor : Color.primary)
    }
}

/// Keeps a filtered list in state and recomputes it only when its inputs
/// change, not on every redraw.
struct FilteredSourceApps<Content: View>: View {
    @Environment(SourcesModel.self) private var sources
    @Environment(AppLibrary.self) private var library
    let apps: [SourceApp]
    let query: String
    let sort: SourceAppSort
    let filter: SourceAppFilter
    @ViewBuilder let content: ([SourceApp]) -> Content

    @State private var shown: [SourceApp] = []

    private struct Inputs: Equatable {
        var apps: [SourceApp]
        var query: String
        var sort: SourceAppSort
        var filter: SourceAppFilter
        var libraryVersions: [String]
    }

    var body: some View {
        let inputs = Inputs(apps: apps, query: query, sort: sort, filter: filter,
                            libraryVersions: (filter.updatesOnly || filter.notInLibrary)
                                ? library.apps.map { $0.originalBundleId + "@" + ($0.version ?? "") } : [])
        content(shown)
            .onChange(of: inputs, initial: true) { _, new in
                shown = new.filter.apply(to: new.apps, query: new.query, sort: new.sort, sources: sources)
            }
    }
}

// MARK: - All Apps page

struct SourceAppsView: View {
    @Environment(SourcesModel.self) private var sources
    @AppStorage("sourceAppsSort") private var sort: SourceAppSort = .recentlyAdded
    @State private var filter = SourceAppFilter()
    @State private var search = ""
    @State private var query = ""

    var body: some View {
        FilteredSourceApps(apps: sources.allApps, query: query, sort: sort, filter: filter) { apps in
            List {
                Section {
                    SourceAppFilterChips(sort: $sort, filter: $filter, count: apps.count)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(Color.clear)
                }
                Section {
                    ForEach(apps) { app in
                        NavigationLink(value: SourceRoute.app(app.id)) {
                            SourceAppRow(app: app, showsSource: filter.source == nil && sources.urls.count > 1)
                        }
                    }
                } footer: {
                    if apps.isEmpty {
                        Text(query.isEmpty ? "No apps match these filters." : "No apps match “\(query)”.")
                    } else if sort == .recentlyAdded {
                        Text("“Recently Added” uses each app's first version date. Apps without dates are listed last.")
                    }
                }
            }
        }
        .navigationTitle("All Apps")
        .searchable(text: $search, prompt: "Search apps")
        .task(id: search) {
            // Wait for a pause in typing before filtering.
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            query = search
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SourceAppFilterMenu(sort: $sort, filter: $filter)
            }
        }
        .refreshable { await sources.refreshAll(force: true) }
    }
}
