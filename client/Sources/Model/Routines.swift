import Foundation

/// One of the host's routines (Away mode, Morning check, ...), as the
/// Actions tab shows it. Steps come from the host; the phone only names the
/// routine and fills its declared params.
struct RoutineItem: Identifiable, Hashable {
    struct Param: Hashable { var name: String; var type: String; var label: String }
    struct Step: Identifiable, Hashable {
        enum State: String { case pending, running, ok, warn, failed, skipped }
        var id: String
        var type: String
        var label: String
        var risk: ActionRisk
        var state: State = .pending
        var detail: String?
        var lines: [String] = []
    }

    var id: String
    var label: String
    var summary: String
    var symbol: String
    var risk: ActionRisk
    var params: [Param]
    var steps: [Step]
    var available: Bool
    var reason: String?

    /// What the Face ID proof covers.
    var proofAction: String { "routine." + id }
}

/// A run of a routine on the PC, with live step states.
struct RoutineRun: Identifiable, Hashable {
    enum State: String { case needsConfirm, running, done, partial, failed, cancelled }
    var id: String
    var routineId: String
    var label: String
    var state: State
    var summary: String?
    var error: String?
    var steps: [RoutineItem.Step]

    var isFinished: Bool { state != .running && state != .needsConfirm }
    var doneCount: Int { steps.filter { $0.state != .pending && $0.state != .running }.count }
    var warnCount: Int { steps.filter { $0.state == .warn }.count }
    var failCount: Int { steps.filter { $0.state == .failed }.count }
    /// 0...1 for the progress bar and the Live Activity.
    var progress: Double { steps.isEmpty ? (isFinished ? 1 : 0) : Double(doneCount) / Double(steps.count) }
    var current: RoutineItem.Step? { steps.first { $0.state == .running } }
}

extension ActionRisk {
    /// Host risk words; anything unknown is treated as high.
    init(word: String?) {
        switch word { case "low": self = .low; case "medium": self = .medium; default: self = .high }
    }
}

enum RoutineCoding {
    static func step(_ w: RoutineStepWire) -> RoutineItem.Step {
        RoutineItem.Step(id: w.id, type: w.type, label: w.label, risk: ActionRisk(word: w.risk ?? "low"),
                         state: w.state.flatMap(RoutineItem.Step.State.init(rawValue:)) ?? .pending,
                         detail: w.detail, lines: w.lines)
    }

    static func routine(_ w: RoutineWire) -> RoutineItem {
        RoutineItem(id: w.id, label: w.label, summary: w.summary, symbol: w.symbol, risk: ActionRisk(word: w.risk),
                    params: w.params.map { .init(name: $0.name, type: $0.type, label: $0.label) },
                    steps: w.steps.map(step), available: w.available, reason: w.reason)
    }

    static func run(_ u: RoutineUpdateWire, id: String, fallbackLabel: String?) -> RoutineRun {
        RoutineRun(id: id, routineId: u.routine ?? "", label: u.label ?? fallbackLabel ?? u.routine ?? "Routine",
                   state: RoutineRun.State(rawValue: u.state) ?? .failed, summary: u.summary, error: u.error,
                   steps: u.steps.map(step))
    }
}
