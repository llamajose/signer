import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SignerWidgetBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
    }
}

private typealias Attributes = DownloadActivityAttributes
private let violet = Color(red: 0.62, green: 0.52, blue: 1.0)

struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenView(context: context)
                .padding(16)
                .activityBackgroundTint(Color.black.opacity(0.4))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(link(context))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StatusIcon(state: context.state, size: 36)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    TrailingStatus(state: context.state)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.appName).font(.headline).lineLimit(1)
                        Text(subtitle(context)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressBar(state: context.state)
                        DetailLine(state: context.state)
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: context.attributes.isUpdate ? "arrow.down.circle.fill" : "shippingbox.fill")
                    .foregroundStyle(violet)
            } compactTrailing: {
                ProgressRing(state: context.state)
                    .frame(width: 18, height: 18)
            } minimal: {
                ProgressRing(state: context.state)
                    .frame(width: 18, height: 18)
            }
            .widgetURL(link(context))
            .keylineTint(violet)
        }
    }

    private func link(_ context: ActivityViewContext<Attributes>) -> URL? {
        URL(string: "signer://download?id=\(context.attributes.jobID)")
    }

    private func subtitle(_ context: ActivityViewContext<Attributes>) -> String {
        switch context.state.phase {
        case .ready: return "Ready to sign. Tap to open Signer."
        case .failed: return context.state.message ?? "Download failed"
        case .downloading:
            let what = context.attributes.isUpdate ? "Downloading update" : "Downloading"
            return context.attributes.version.isEmpty ? what : "\(what) · \(context.attributes.version)"
        }
    }
}

// MARK: - Pieces

private struct LockScreenView: View {
    let context: ActivityViewContext<Attributes>

    var body: some View {
        HStack(spacing: 14) {
            StatusIcon(state: context.state, size: 44)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(context.attributes.appName).font(.headline).lineLimit(1)
                    Spacer()
                    TrailingStatus(state: context.state)
                }
                if context.state.phase == .downloading {
                    ProgressBar(state: context.state)
                    DetailLine(state: context.state)
                } else if context.state.phase == .ready {
                    Text("Downloaded. Tap to sign in Signer.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(context.state.message ?? "Download failed").font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
        }
        .foregroundStyle(.white)
    }
}

private struct StatusIcon: View {
    let state: Attributes.ContentState
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                .fill(color.opacity(0.22))
            Image(systemName: symbol)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }

    private var symbol: String {
        switch state.phase {
        case .downloading: "arrow.down"
        case .ready: "checkmark"
        case .failed: "exclamationmark"
        }
    }

    private var color: Color {
        switch state.phase {
        case .downloading: violet
        case .ready: .green
        case .failed: .red
        }
    }
}

private struct TrailingStatus: View {
    let state: Attributes.ContentState

    var body: some View {
        switch state.phase {
        case .ready:
            Text("Ready").font(.subheadline.weight(.semibold)).foregroundStyle(.green)
        case .failed:
            Text("Failed").font(.subheadline.weight(.semibold)).foregroundStyle(.red)
        case .downloading:
            if let end = state.estimateEnd, end > .now {
                Text(timerInterval: Date.now...end, countsDown: true)
                    .font(.subheadline.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .frame(width: 72, alignment: .trailing)
            } else {
                Text("\(Int(state.fraction * 100))%").font(.subheadline.monospacedDigit())
            }
        }
    }
}

private struct ProgressBar: View {
    let state: Attributes.ContentState

    var body: some View {
        Group {
            if state.phase == .downloading, let start = state.estimateStart, let end = state.estimateEnd, end > start {
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: state.phase == .ready ? 1 : state.fraction)
            }
        }
        .progressViewStyle(.linear)
        .tint(state.phase == .ready ? .green : violet)
    }
}

private struct ProgressRing: View {
    let state: Attributes.ContentState

    var body: some View {
        switch state.phase {
        case .ready:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .downloading:
            if let start = state.estimateStart, let end = state.estimateEnd, end > start {
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.circular)
                .tint(violet)
            } else {
                ProgressView(value: state.fraction)
                    .progressViewStyle(.circular)
                    .tint(violet)
            }
        }
    }
}

private struct DetailLine: View {
    let state: Attributes.ContentState

    var body: some View {
        HStack {
            Text(bytesText)
            Spacer()
            if state.bytesPerSecond > 1 {
                Text(ByteCountFormatter.string(fromByteCount: Int64(state.bytesPerSecond), countStyle: .file) + "/s")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var bytesText: String {
        let done = ByteCountFormatter.string(fromByteCount: state.written, countStyle: .file)
        guard state.total > 0 else { return done }
        return "\(done) of \(ByteCountFormatter.string(fromByteCount: state.total, countStyle: .file))"
    }
}
