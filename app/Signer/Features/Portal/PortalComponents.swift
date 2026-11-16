import SwiftUI
import UIKit

/// Label/value row; tap or long-press to copy the value.
struct CopyRow: View {
    let title: String
    let value: String
    var monospaced = true

    @State private var copied = false

    var body: some View {
        Button {
            copy()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if copied {
                        Label("Copied", systemImage: "checkmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .transition(.opacity)
                    }
                }
                Text(value)
                    .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
            }
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: copy)
        }
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
    }

    private func copy() {
        UIPasteboard.general.string = value
        withAnimation { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { copied = false }
        }
    }
}

struct Badge: View {
    let text: String
    var color: Color = .accentColor

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}

enum PortalFormat {
    static func date(_ unix: Int64?) -> String? {
        unix.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .omitted) }
    }

    static func isPast(_ unix: Int64?) -> Bool {
        unix.map { Date(timeIntervalSince1970: TimeInterval($0)) < .now } ?? false
    }

    static func matches(_ query: String, _ fields: String?...) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return fields.contains { $0?.localizedCaseInsensitiveContains(q) ?? false }
    }
}

/// Shows the portal's action error as an alert.
struct PortalErrorAlert: ViewModifier {
    @Bindable var portal: DevPortalModel

    func body(content: Content) -> some View {
        content.alert(
            "Apple returned an error",
            isPresented: Binding(get: { portal.actionError != nil }, set: { if !$0 { portal.actionError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(portal.actionError ?? "")
        }
    }
}

extension View {
    func portalErrorAlert(_ portal: DevPortalModel) -> some View {
        modifier(PortalErrorAlert(portal: portal))
    }
}
