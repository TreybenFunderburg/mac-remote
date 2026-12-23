import AppIntents
import Foundation

// Shortcuts, Siri and Control Center. Every intent that changes the PC only
// opens the app with the request waiting: the app shows what will happen and
// runs it after a tap there (and Face ID where the action needs it). Nothing
// is sent from a widget, a control or Siri by itself.
//
// This file is in both the app and the widget extension (controls name these
// intents); with openAppWhenRun the system performs them in the app.

/// Leaves the command for the app and asks it to look now if it's running.
private func handOff(_ c: PendingCommand) {
    PendingCommand.post(c)
    DispatchQueue.main.async { NotificationCenter.default.post(name: .cwbPendingCommand, object: nil) }
}

struct RunAwayModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Away mode"
    static let description = IntentDescription("Turns game mode off, checks disks, sessions, Tailscale and accounts, then locks the PC. CWB Remote asks you to confirm first.")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        handOff(.runRoutine("away"))
        return .result(dialog: "Confirm Away mode in CWB Remote.")
    }
}

struct RunRoutineIntent: AppIntent {
    static let title: LocalizedStringResource = "Run a PC routine"
    static let description = IntentDescription("Opens CWB Remote to run one of the PC's routines after you confirm.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Routine", default: .morning)
    var routine: RoutineChoice

    func perform() async throws -> some IntentResult & ProvidesDialog {
        handOff(.runRoutine(routine.rawValue))
        return .result(dialog: "Confirm it in CWB Remote.")
    }
}

/// The built-in routines (the PC's routines.json may rename or drop them;
/// the app says so if the PC doesn't list the one picked).
enum RoutineChoice: String, AppEnum {
    case away, game, morning, cleanup, wake
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Routine"
    static let caseDisplayRepresentations: [RoutineChoice: DisplayRepresentation] = [
        .away: "Away mode", .game: "Game mode", .morning: "Morning check", .cleanup: "Clean up", .wake: "Wake screen",
    ]
}

struct LockPCIntent: AppIntent {
    static let title: LocalizedStringResource = "Lock PC"
    static let description = IntentDescription("Locks the PC. CWB Remote asks you to confirm first.")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        handOff(.lockPC)
        return .result(dialog: "Confirm the lock in CWB Remote.")
    }
}

struct WakePCIntent: AppIntent {
    static let title: LocalizedStringResource = "Wake PC"
    static let description = IntentDescription("Nudges the PC's screen awake. It can't turn on a PC that is asleep or off.")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        handOff(.wakePC)
        return .result(dialog: "Confirm in CWB Remote.")
    }
}

struct AnswerClaudeYesIntent: AppIntent {
    static let title: LocalizedStringResource = "Answer Claude yes"
    static let description = IntentDescription("Shows the oldest waiting session and answers Yes after you confirm in CWB Remote.")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        handOff(.answerYes)
        return .result(dialog: "Check what it wants in CWB Remote, then confirm.")
    }
}

struct WhatsWaitingIntent: AppIntent {
    static let title: LocalizedStringResource = "What's waiting"
    static let description = IntentDescription("Says which Claude sessions on the PC are waiting for you, from what CWB Remote last saw.")
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: IntentDialog(stringLiteral: WidgetSnapshot.spoken(WidgetSnapshot.load())))
    }
}

/// The Control Center toggle's intent: on = game mode (no WSL memory cap).
struct SetGameModeIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Game mode"
    static let description = IntentDescription("Turns the PC's game mode on or off after you confirm in CWB Remote.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Game mode on")
    var value: Bool

    init() {}
    init(on: Bool) { value = on }

    func perform() async throws -> some IntentResult {
        handOff(.gameMode(value))
        return .result()
    }
}
