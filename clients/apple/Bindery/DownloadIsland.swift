#if os(iOS)
import ActivityKit
import BinderyKit
import Foundation

/// Books arriving, shown in the Dynamic Island and on the Lock Screen.
///
/// Only for downloads worth watching: several books, or one that is taking a while. A
/// single chapter's worth of bytes is over before the island could open.
final class DownloadIsland {
    private var activity: Activity<DownloadActivityAttributes>?
    private var began: Date?
    private var last: DownloadActivityAttributes.ContentState?

    func show(_ batch: DownloadBatch?, server: String, enabled: Bool) async {
        guard let batch else {
            await finish()
            return
        }

        let state = DownloadActivityAttributes.ContentState(total: batch.total, done: batch.done, title: batch.title, fraction: batch.fraction)
        last = state
        began = began ?? .now

        if let activity {
            // Activity is a handle to a system object; its methods are safe from anywhere.
            nonisolated(unsafe) let activity = activity
            await activity.update(ActivityContent(state: state, staleDate: .now + 120))
            return
        }

        let worthShowing = batch.total > 1 || Date.now.timeIntervalSince(began ?? .now) > 1.2
        guard enabled, worthShowing, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(
            attributes: DownloadActivityAttributes(serverName: server),
            content: ActivityContent(state: state, staleDate: .now + 120)
        )
    }

    private func finish() async {
        began = nil
        guard let held = activity else { return }
        nonisolated(unsafe) let activity = held
        self.activity = nil
        var final = last ?? .init(total: 1, done: 1, title: "", fraction: 1)
        final.finished = true
        final.done = final.total
        await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .after(.now + 4))
    }
}
#endif
