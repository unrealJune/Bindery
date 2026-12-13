#if os(iOS)
import ActivityKit

/// What the Dynamic Island and the Lock Screen show while books are arriving. Shared by
/// the app, which starts and updates it, and the widget extension, which draws it.
public struct DownloadActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var total: Int
        public var done: Int
        public var title: String
        public var fraction: Double
        public var finished: Bool

        public init(total: Int, done: Int, title: String, fraction: Double, finished: Bool = false) {
            self.total = total
            self.done = done
            self.title = title
            self.fraction = fraction
            self.finished = finished
        }

        /// 0–1 through the whole batch.
        public var overall: Double {
            guard total > 0 else { return 0 }
            return finished ? 1 : min(1, (Double(done) + fraction) / Double(total))
        }
    }

    public var serverName: String

    public init(serverName: String) {
        self.serverName = serverName
    }
}
#endif
