import SwiftUI

/// What opens the routine sheet: a routine, and whether the user already
/// confirmed elsewhere (a widget, Siri or Shortcuts command sheet).
struct RoutineSheetTarget: Identifiable, Equatable {
    var routine: RoutineItem
    /// A run already started for it (the sheet shows its progress).
    var runId: String?
    var id: String { routine.id + (runId ?? "") }
}

/// A command from a widget, control, Shortcut or Siri, waiting for a tap.
struct CommandTarget: Identifiable, Equatable {
    var command: PendingCommand
    var id: String { "\(command)" }
}

/// Where links and intents leave work for the app until the Pit Wall is up.
@MainActor
enum AppInbox {
    static var link: DeepLink?
}

/// The Routines row at the top of Actions.
struct RoutinesSection: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter

    var body: some View {
        if !store.routines.isEmpty {
            SectionHeader(title: "Routines")
            if let run = store.runningRoutine ?? store.currentRun {
                RunBanner(run: run) {
                    if let r = store.routine(run.routineId) { router.routineSheet = RoutineSheetTarget(routine: r, runId: run.id) }
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(store.routines) { RoutineTile(routine: $0) }
            }
            if !store.routineErrors.isEmpty {
                Label("Skipped in the PC's routines file: " + store.routineErrors.joined(separator: " · "), systemImage: "exclamationmark.triangle")
                    .font(.pitFootnote).foregroundStyle(Pit.amberInk)
            }
        }
    }
}

struct RoutineTile: View {
    @EnvironmentObject var router: PitRouter
    let routine: RoutineItem

    var body: some View {
        Button { router.routineSheet = RoutineSheetTarget(routine: routine) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: routine.symbol).font(.title3)
                        .foregroundStyle(routine.available ? Pit.onRed : Pit.ink3)
                        .frame(width: 40, height: 40)
                        .background(routine.available ? Pit.red : Pit.surface3, in: RoundedRectangle(cornerRadius: 12))
                    Spacer()
                    if routine.risk != .low { RiskChip(risk: routine.risk) }
                }
                Text(routine.label).font(.pitTitle).foregroundStyle(routine.available ? Pit.ink : Pit.ink2).lineLimit(2)
                Text(routine.available ? routine.summary : (routine.reason ?? "Not available on this PC"))
                    .font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(3)
                Text("\(routine.steps.count) step\(routine.steps.count == 1 ? "" : "s")").font(.pitLabel).foregroundStyle(Pit.ink3)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
        }
        .buttonStyle(PressStyle(fill: Pit.surface1, radius: Pit.rContainer))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer).strokeBorder(Pit.hairline))
        .accessibilityHint(routine.available ? "Shows its steps before it runs" : (routine.reason ?? "Not available"))
    }
}

/// One line while a routine runs (or just finished): tap to see the steps.
struct RunBanner: View {
    let run: RoutineRun
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    RunStateIcon(state: run.state)
                    Text(run.isFinished ? "\(run.label): \(run.state.word)" : "\(run.label): \(run.current?.label ?? "starting")")
                        .font(.pitTitle).foregroundStyle(Pit.ink).lineLimit(1)
                    Spacer()
                    Text("\(run.doneCount)/\(run.steps.count)").font(.pitMono).foregroundStyle(Pit.ink2)
                }
                ProgressView(value: run.progress).tint(run.failCount > 0 ? Pit.amber : Pit.go)
            }
            .padding(14)
        }
        .buttonStyle(PressStyle(fill: Pit.surface2, radius: Pit.rControl))
    }
}

extension RoutineRun.State {
    var word: String {
        switch self {
        case .needsConfirm: return "waiting for Face ID"
        case .running: return "running"
        case .done: return "done"
        case .partial: return "done with problems"
        case .failed: return "stopped"
        case .cancelled: return "cancelled"
        }
    }
}

struct RunStateIcon: View {
    let state: RoutineRun.State
    var body: some View {
        switch state {
        case .running, .needsConfirm: ProgressView().controlSize(.small).tint(Pit.ink)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Pit.go)
        case .partial: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Pit.amber)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Pit.redInk)
        case .cancelled: Image(systemName: "stop.circle.fill").foregroundStyle(Pit.ink2)
        }
    }
}

struct StepStateIcon: View {
    let state: RoutineItem.Step.State
    var body: some View {
        Group {
            switch state {
            case .pending: Image(systemName: "circle").foregroundStyle(Pit.ink3)
            case .running: ProgressView().controlSize(.small).tint(Pit.ink)
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Pit.go)
            case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Pit.amber)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Pit.redInk)
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(Pit.ink3)
            }
        }
        .font(.title3)
        .frame(width: 28)
        .accessibilityLabel(state.rawValue)
    }
}

/// Before a run: what it does, its steps, its params and the confirm the
/// risk asks for (tap, slide, or slide + Face ID). During and after: each
/// step's live state, detail and lines, then the summary.
struct RoutineSheet: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @Environment(\.dismiss) private var dismiss
    let target: RoutineSheetTarget
    @State private var runId: String?
    @State private var params: [String: String] = [:]
    @State private var failed: String?
    @State private var expanded: Set<String> = []

    private var routine: RoutineItem { target.routine }
    private var run: RoutineRun? { (runId ?? target.runId).flatMap { store.routineRuns[$0] } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let run {
                    progress(run)
                } else {
                    if !routine.available {
                        Label(routine.reason ?? "This PC can't run it yet.", systemImage: "info.circle")
                            .font(.pitBody).foregroundStyle(Pit.amberInk)
                    }
                    ForEach(routine.params, id: \.name) { p in paramField(p) }
                    stepList(routine.steps)
                    if let failed { Label(failed, systemImage: "exclamationmark.triangle").font(.pitFootnote).foregroundStyle(Pit.amberInk) }
                    confirmControl
                }
                Button(run.map { $0.isFinished ? "Close" : "Hide" } ?? "Cancel") { dismiss() }
                    .font(.pitTitle).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(20)
        }
        .presentationDetents([.large])
        .presentationBackground(Pit.surface1)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: routine.symbol).font(.title2).foregroundStyle(Pit.onRed)
                .frame(width: 48, height: 48).background(Pit.red, in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text(routine.label).font(.pitHeadline).foregroundStyle(Pit.ink)
                Text(routine.summary).font(.pitSubhead).foregroundStyle(Pit.ink2)
            }
            Spacer()
            if routine.risk != .low { RiskChip(risk: routine.risk) }
        }
    }

    private var ready: Bool { routine.available && routine.params.allSatisfy { !(params[$0.name] ?? "").isEmpty } }

    @ViewBuilder private var confirmControl: some View {
        if routine.risk == .low {
            Button { start() } label: { Label("Run", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 52) }
                .buttonStyle(RedButtonStyle()).disabled(!ready).opacity(ready ? 1 : 0.4)
        } else {
            SlideToConfirm(title: Self.slideTitle(routine.label), faceID: routine.risk == .high) { start() }
                .disabled(!ready).opacity(ready ? 1 : 0.4)
        }
    }

    /// "Slide to run away mode"; long labels just "Slide to run" (the title
    /// above names it) so the text fits beside the Face ID mark on a phone.
    /// Only the first word is lowercased, and not when it is an acronym.
    static func slideTitle(_ label: String) -> String {
        guard label.count <= 16 else { return "Slide to run" }
        let first = label.prefix { $0 != " " }
        let word = first.count > 1 && first == first.uppercased() ? String(first) : first.lowercased()
        return "Slide to run " + word + label.dropFirst(first.count)
    }

    private func start() {
        guard ready else { return }
        Task {
            if let id = await store.runRoutine(routine, params: params) {
                runId = id
                Haptics.success()
            } else {
                failed = "Face ID didn't confirm. Nothing was sent."
                Haptics.error()
            }
        }
    }

    @ViewBuilder private func paramField(_ p: RoutineItem.Param) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(p.label).font(.pitCaption).foregroundStyle(Pit.ink2)
            let options: [(String, String)] = p.type == "sessionRef"
                ? store.sessions.compactMap { s in s.ref.map { ($0, s.name + (s.isWaiting ? " · waiting" : s.isBusy ? " · busy" : "")) } }
                : []
            Menu {
                ForEach(options, id: \.0) { id, label in Button(label) { params[p.name] = id } }
            } label: {
                HStack {
                    Text(options.first { $0.0 == params[p.name] }?.1 ?? (options.isEmpty ? "No sessions listed by the PC" : "Choose"))
                        .font(.pitBody).foregroundStyle(params[p.name] == nil ? Pit.ink3 : Pit.ink)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").foregroundStyle(Pit.ink3)
                }
                .padding(.horizontal, 14).frame(minHeight: 48)
                .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(options.isEmpty || !routine.available)
        }
    }

    private func stepList(_ steps: [RoutineItem.Step]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { i, s in
                if i > 0 { Divider().overlay(Pit.hairline) }
                stepRow(s)
            }
        }
        .padding(.horizontal, 14)
        .pitCard(radius: Pit.rControl)
    }

    private func stepRow(_ s: RoutineItem.Step) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard !s.lines.isEmpty else { return }
                if expanded.contains(s.id) { expanded.remove(s.id) } else { expanded.insert(s.id) }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    StepStateIcon(state: s.state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.label).font(.pitTitle).foregroundStyle(s.state == .skipped ? Pit.ink3 : Pit.ink)
                        if let d = s.detail, !d.isEmpty { Text(d).font(.pitFootnote).foregroundStyle(Pit.ink2).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer()
                    if s.risk == .high { Image(systemName: "faceid").foregroundStyle(Pit.redInk) }
                    if !s.lines.isEmpty {
                        Image(systemName: expanded.contains(s.id) ? "chevron.up" : "chevron.down").font(.footnote).foregroundStyle(Pit.ink3)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded.contains(s.id) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(s.lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.pitMono).foregroundStyle(Pit.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 38).padding(.bottom, 8)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private func progress(_ run: RoutineRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                RunStateIcon(state: run.state)
                Text(run.isFinished ? run.state.word.prefix(1).uppercased() + run.state.word.dropFirst() : "Running on the PC")
                    .font(.pitTitle).foregroundStyle(Pit.ink)
                Spacer()
                Text("\(run.doneCount) of \(run.steps.count)").font(.pitMono).foregroundStyle(Pit.ink2)
            }
            ProgressView(value: run.progress).tint(run.failCount > 0 ? Pit.amber : Pit.go)
                .animation(Motion.std, value: run.progress)
            if let summary = run.summary ?? run.error, run.isFinished {
                Text(summary).font(.pitBody).foregroundStyle(Pit.ink).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .pitCard(radius: Pit.rControl)
        stepList(run.steps)
            .onAppear { expanded = Set(run.steps.filter { $0.state == .warn || $0.state == .failed }.map(\.id)) }
            .onChange(of: run.steps.map(\.state)) { _, _ in
                for s in run.steps where (s.state == .warn || s.state == .failed) && !s.lines.isEmpty { expanded.insert(s.id) }
            }
        if !run.isFinished {
            Button { store.cancelRoutine(run) } label: { Label("Stop after this step", systemImage: "stop.fill").frame(maxWidth: .infinity, minHeight: 48) }
                .buttonStyle(PressStyle(fill: Pit.surface2, radius: Pit.rControl))
                .foregroundStyle(Pit.ink)
        }
    }
}

/// A widget, control, Shortcut or Siri asked for this: say exactly what will
/// happen on the PC, then do it only after a tap (or slide, or Face ID).
struct CommandConfirmSheet: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @Environment(\.dismiss) private var dismiss
    let target: CommandTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(target.command.title, systemImage: symbol).font(.pitHeadline).foregroundStyle(Pit.ink)
            Text("Asked from a widget, Control Center, Shortcuts or Siri.").font(.pitFootnote).foregroundStyle(Pit.ink3)
            Text(explanation).font(.pitBody).foregroundStyle(Pit.ink).fixedSize(horizontal: false, vertical: true)
            if let problem {
                Label(problem, systemImage: "info.circle").font(.pitBody).foregroundStyle(Pit.amberInk)
            } else if needsSlide {
                SlideToConfirm(title: "Slide to confirm", faceID: false) { go() }
            } else {
                Button { go() } label: { Text(buttonTitle).frame(maxWidth: .infinity, minHeight: 52) }
                    .buttonStyle(RedButtonStyle())
            }
            Button("Cancel") { dismiss() }
                .font(.pitTitle).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationBackground(Pit.surface1)
    }

    private var symbol: String {
        switch target.command {
        case .runRoutine(let id): return store.routine(id)?.symbol ?? "bolt"
        case .lockPC: return "lock"
        case .wakePC: return "display"
        case .answerYes: return "checkmark.circle"
        case .gameMode: return "gamecontroller"
        }
    }

    private var waitingYes: AgentSession? {
        store.waiting.first { $0.waiting?.kind == .permission && $0.waiting?.option(.yes) != nil }
    }

    private var explanation: String {
        switch target.command {
        case .runRoutine(let id):
            guard let r = store.routine(id) else { return "Runs the PC's \(id) routine." }
            return r.summary + ". Steps: " + r.steps.map(\.label).joined(separator: ", ") + "."
        case .lockPC: return "Locks the PC. Sessions keep running; this app stays connected."
        case .wakePC: return "Nudges the PC's screen awake. It can't turn on a PC that's asleep or off."
        case .answerYes:
            guard let s = waitingYes else { return "Answers Yes to the oldest waiting permission prompt." }
            return "\(s.name) wants to run: \(s.waiting?.summary ?? "something"). This answers Yes once."
        case .gameMode(let on):
            return on ? "Turns game mode on: WSL's memory cap comes off, so games get less memory pressure from Linux."
                      : "Turns game mode off: WSL goes back to its night-time memory cap."
        }
    }

    /// Why it can't run now, in words.
    private var problem: String? {
        switch target.command {
        case .runRoutine(let id):
            guard let r = store.routine(id) else { return "The PC doesn't list a routine called \(id)." }
            return r.available ? nil : (r.reason ?? "The PC can't run it yet.")
        case .lockPC: return store.actions.contains { $0.id == "pc.lock" } ? nil : "The PC hasn't listed Lock PC."
        case .wakePC: return store.routine("wake") == nil ? "The PC doesn't list the Wake screen routine." : nil
        case .answerYes: return waitingYes == nil ? "Nothing is waiting for a Yes right now." : nil
        case .gameMode(let on):
            if store.actions.contains(where: { $0.id == "wsl.mode" }) || (on && store.routine("game") != nil) { return nil }
            return "The PC hasn't listed WSL memory mode."
        }
    }

    private var needsSlide: Bool {
        if case .runRoutine(let id) = target.command { return store.routine(id)?.risk != .low }
        return false
    }

    private var buttonTitle: String {
        switch target.command {
        case .answerYes: return "Answer Yes"
        case .lockPC: return "Lock PC"
        default: return "Confirm"
        }
    }

    private func go() {
        switch target.command {
        case .runRoutine(let id):
            guard let r = store.routine(id) else { return }
            dismiss()
            // Params (restart session) are picked in the routine sheet.
            if !r.params.isEmpty {
                router.routineSheet = RoutineSheetTarget(routine: r)
                return
            }
            Task {
                if let runId = await store.runRoutine(r) {
                    router.routineSheet = RoutineSheetTarget(routine: r, runId: runId)
                } else {
                    router.toast = "Face ID didn't confirm. Nothing was sent."
                }
            }
        case .lockPC:
            if let a = store.actions.first(where: { $0.id == "pc.lock" }) { store.run(a) }
            router.toast = "Lock PC: sent"
            dismiss()
        case .wakePC:
            dismiss()
            if let r = store.routine("wake") { Task { _ = await store.runRoutine(r) } }
            router.toast = "Wake screen: sent"
        case .answerYes:
            if let s = waitingYes { store.answer(s, .yes); router.toast = "\(s.name): answered Yes" }
            dismiss()
        case .gameMode(let on):
            if let a = store.actions.first(where: { $0.id == "wsl.mode" }) {
                store.run(a, params: ["mode": .string(on ? "game" : "night")])
            } else if on, let r = store.routine("game") {
                Task { _ = await store.runRoutine(r) }
            }
            router.toast = on ? "Game mode on: sent" : "Game mode off: sent"
            dismiss()
        }
        Haptics.success()
    }
}
