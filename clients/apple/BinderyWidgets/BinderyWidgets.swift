import ActivityKit
import BinderyKit
import SwiftUI
import WidgetKit

@main
struct BinderyWidgets: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
    }
}

/// Books arriving from the server, in the Dynamic Island and on the Lock Screen.
struct DownloadLiveActivity: Widget {
    private static let tint = Color(red: 0.659, green: 0.867, blue: 0.824)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            // Lock Screen and banner.
            HStack(spacing: 14) {
                Ring(state: context.state).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline(context.state)).font(.headline)
                    Text(context.state.finished ? context.attributes.serverName : context.state.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .activityBackgroundTint(.black.opacity(0.55))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Ring(state: context.state).frame(width: 36, height: 36).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(count(context.state))
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Self.tint)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(headline(context.state)).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.state.finished ? "Ready to read offline" : context.state.title)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        ProgressView(value: context.state.overall).tint(Self.tint)
                    }
                    .padding(.horizontal, 6)
                }
            } compactLeading: {
                Image(systemName: context.state.finished ? "checkmark.circle.fill" : "book.pages.fill").foregroundStyle(Self.tint)
            } compactTrailing: {
                Ring(state: context.state, glyph: false).frame(width: 18, height: 18)
            } minimal: {
                Ring(state: context.state, glyph: false).frame(width: 18, height: 18)
            }
            .keylineTint(Self.tint)
        }
    }

    private func headline(_ state: DownloadActivityAttributes.ContentState) -> String {
        if state.finished { return state.total == 1 ? "Book downloaded" : "\(state.total) books downloaded" }
        return state.total == 1 ? "Downloading a book" : "Downloading \(state.total) books"
    }

    private func count(_ state: DownloadActivityAttributes.ContentState) -> String {
        state.finished ? "\(state.total)" : "\(min(state.done + 1, state.total))/\(state.total)"
    }

    private struct Ring: View {
        let state: DownloadActivityAttributes.ContentState
        var glyph = true

        var body: some View {
            ZStack {
                Circle().stroke(.white.opacity(0.2), lineWidth: glyph ? 4 : 3)
                Circle()
                    .trim(from: 0, to: state.overall)
                    .stroke(DownloadLiveActivity.tint, style: StrokeStyle(lineWidth: glyph ? 4 : 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if glyph {
                    Image(systemName: state.finished ? "checkmark" : "arrow.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DownloadLiveActivity.tint)
                }
            }
        }
    }
}
