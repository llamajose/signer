import SwiftUI

/// Settings › Report a Problem: a redacted diagnostics report to share or
/// attach to a GitHub issue.
struct ReportProblemView: View {
    @State private var note = ""
    @State private var udid: Diagnostics.UDIDMode = .last4
    @State private var report = ""
    @State private var file: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                TextField("What were you doing, and what went wrong?", text: $note, axis: .vertical)
                    .lineLimit(3...8)
            } header: {
                Text("What Happened")
            }

            Section {
                Picker("UDID", selection: $udid) {
                    ForEach(Diagnostics.UDIDMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("UDID")
            } footer: {
                Text("Last 4 is enough to tell your devices apart. Full helps with device registration and profile problems.")
            }

            Section {
                if let file {
                    ShareLink(item: file) {
                        Label("Share Diagnostics", systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    openURL(Diagnostics.issueURL(note: note))
                } label: {
                    Label("Open GitHub Issue", systemImage: "exclamationmark.bubble")
                }
            } footer: {
                Text("Open the issue, describe the problem, then attach the diagnostics file. Your Apple ID email and name, device name, team ID, certificate details, keys, tokens and passwords are always removed.")
            }

            Section {
                Text(report.isEmpty ? "Building report…" : report)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } header: {
                Text("Exactly What Gets Sent")
            }
        }
        .navigationTitle("Report a Problem")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(note)|\(udid.rawValue)") {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            report = Diagnostics.report(note: note, udid: udid)
            file = Diagnostics.file(report)
        }
    }
}
