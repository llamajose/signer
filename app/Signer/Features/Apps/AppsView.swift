import SwiftUI

struct AppsView: View {
    @Environment(AppLibrary.self) private var library
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            Group {
                if library.apps.isEmpty {
                    ContentUnavailableView {
                        Label("No apps yet", systemImage: "app.dashed")
                    } description: {
                        Text("Apps you sign show up here with their days left.")
                    } actions: {
                        Button("Import an IPA") { model.selectedTab = .import }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        ForEach(library.apps) { app in
                            AppRow(app: app)
                                .swipeActions {
                                    Button("Remove", systemImage: "trash", role: .destructive) {
                                        library.remove(app)
                                    }
                                }
                                .contextMenu {
                                    ShareLink(item: library.signedIPAURL(for: app)) {
                                        Label("Share Signed IPA", systemImage: "square.and.arrow.up")
                                    }
                                    Button("Remove", systemImage: "trash", role: .destructive) {
                                        library.remove(app)
                                    }
                                }
                        }
                    }
                }
            }
            .navigationTitle("Apps")
        }
    }
}

private struct AppRow: View {
    @Environment(AppLibrary.self) private var library
    let app: LibraryApp

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(image: library.iconURL(for: app).flatMap { UIImage(contentsOfFile: $0.path) }, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.headline)
                Text(app.bundleId).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    DaysLeftPill(days: app.daysLeft)
                    Text(app.installed ? "Installed" : "Not installed")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct DaysLeftPill: View {
    let days: Int

    private var color: Color {
        switch days {
        case ..<1: .red
        case 1...3: .orange
        default: .green
        }
    }

    private var text: String {
        switch days {
        case ..<1: "Expired"
        case 1: "1 day left"
        case 2...60: "\(days) days left"
        default: "\(days / 30) months left"
        }
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}
