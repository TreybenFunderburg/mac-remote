import AppIntents

/// Siri and Shortcuts phrases. Each one that changes the PC opens the app to
/// confirm; "What's waiting" just answers.
struct CWBShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppIntents.AppShortcut] {
        AppIntents.AppShortcut(intent: RunAwayModeIntent(), phrases: [
            "Run Away mode in \(.applicationName)", "Away mode in \(.applicationName)",
        ], shortTitle: "Away mode", systemImageName: "figure.walk.departure")
        AppIntents.AppShortcut(intent: AnswerClaudeYesIntent(), phrases: [
            "Answer Claude yes in \(.applicationName)", "Tell Claude yes with \(.applicationName)",
        ], shortTitle: "Answer Claude yes", systemImageName: "checkmark.circle")
        AppIntents.AppShortcut(intent: LockPCIntent(), phrases: [
            "Lock PC with \(.applicationName)", "Lock my PC with \(.applicationName)",
        ], shortTitle: "Lock PC", systemImageName: "lock")
        AppIntents.AppShortcut(intent: WakePCIntent(), phrases: [
            "Wake PC with \(.applicationName)", "Wake my PC with \(.applicationName)",
        ], shortTitle: "Wake PC", systemImageName: "display")
        AppIntents.AppShortcut(intent: WhatsWaitingIntent(), phrases: [
            "What's waiting in \(.applicationName)", "What is waiting in \(.applicationName)",
        ], shortTitle: "What's waiting", systemImageName: "hourglass")
        AppIntents.AppShortcut(intent: RunRoutineIntent(), phrases: [
            "Run a routine in \(.applicationName)",
        ], shortTitle: "Run routine", systemImageName: "bolt")
    }
}
