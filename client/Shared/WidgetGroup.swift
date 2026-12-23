import Foundation

/// The App Group as the app and its widgets use it: group.<app bundle id>,
/// the same group as ShareCore's AppGroup (the widgets don't build ShareCore).
/// Its id comes from Info.plist (CWBAppGroup, filled in from CWB_APP_ID), so a
/// different bundle id in Local.xcconfig moves the group with it.
enum WidgetGroup {
    static var id: String {
        (Bundle.main.object(forInfoDictionaryKey: "CWBAppGroup") as? String).flatMap { $0.isEmpty || $0.contains("$(") ? nil : $0 }
            ?? "group.com.cjmiller.macremote.client"
    }

    /// The shared defaults; standard defaults when the group isn't
    /// provisioned (tests, an unsigned simulator build), so nothing crashes.
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

    /// Tests point the shared store at a throwaway suite.
    nonisolated(unsafe) static var override: UserDefaults?
    static var store: UserDefaults { override ?? defaults }
}
