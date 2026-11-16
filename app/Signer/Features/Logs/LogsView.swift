import SwiftUI
import UIKit

struct LogsView: View {
    @Environment(LogStore.self) private var logs

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case warnings = "Warnings"
        case errors = "Errors"
        var id: Self { self }

        var minimumSeverity: Int {
            switch self {
            case .all: LogLevel.trace.severity
            case .warnings: LogLevel.warn.severity
            case .errors: LogLevel.error.severity
            }
        }
    }

    @State private var filter: Filter = .all

    private var visible: [LogEntry] {
        logs.entries.filter { $0.level.severity >= filter.minimumSeverity }
    }

    var body: some View {
        NavigationStack {
            Group {
                if visible.isEmpty {
                    ContentUnavailableView(
                        "No logs",
                        systemImage: "text.alignleft",
                        description: Text(filter == .all ? "Activity from signing and installs shows up here." : "Nothing at this level."))
                } else {
                    ScrollViewReader { proxy in
                        List(visible) { entry in
                            LogRow(entry: entry)
                                .id(entry.id)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                        }
                        .listStyle(.plain)
                        .onChange(of: visible.last?.id) { _, last in
                            if let last { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("Level", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
            }
            .navigationTitle("Logs")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Copy", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = logs.exportText()
                    }
                    .disabled(logs.entries.isEmpty)
                    Button("Clear", systemImage: "trash", role: .destructive) {
                        logs.clear()
                    }
                    .disabled(logs.entries.isEmpty)
                }
            }
        }
    }
}

private struct LogRow: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.date, format: .dateTime.hour().minute().second())
                .foregroundStyle(.secondary)
            Text(entry.level.label)
                .fontWeight(.semibold)
                .foregroundStyle(color)
                .frame(width: 44, alignment: .leading)
            Text(entry.message)
                .foregroundStyle(entry.level.severity >= LogLevel.warn.severity ? color : .primary)
                .textSelection(.enabled)
        }
        .font(.system(.caption, design: .monospaced))
    }

    private var color: Color {
        switch entry.level {
        case .trace, .debug: .secondary
        case .info: .blue
        case .warn: .orange
        case .error: .red
        }
    }
}
