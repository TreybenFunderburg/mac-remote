#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// The Live Activity (Lock Screen and Dynamic Island) while a routine or an
/// account switch runs on the PC. Updated locally by the app from the host's
/// progress messages; no push server.
struct PCTaskAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var done: Int
        var total: Int
        /// The step running now ("Disk floors", "api-refactor").
        var current: String?
        /// running, done, partial, failed, cancelled
        var state: String
        var summary: String?

        var finished: Bool { state != "running" }
        var progress: Double { total > 0 ? min(1, Double(done) / Double(total)) : (finished ? 1 : 0) }
    }

    /// "routine" or "switch".
    var kind: String
    var title: String
    var symbol: String
}
#endif
