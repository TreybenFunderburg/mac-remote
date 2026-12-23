import Foundation
import ActivityKit
import Combine

/// Starts, updates and ends the Live Activity for routine runs and account
/// switches. Only local updates while the app runs; if iOS suspends the app
/// the activity shows the last step and ends on its own later.
@MainActor
final class LiveActivityController {
    static let shared = LiveActivityController()
    private var activities: [String: Activity<PCTaskAttributes>] = [:]
    private var bag: AnyCancellable?

    func attach(_ store: PitWallStore) {
        store.onRoutineRun = { [weak self] run in self?.routine(run) }
        bag = store.$switchPlans.sink { [weak self] plans in
            MainActor.assumeIsolated { for (tool, plan) in plans { self?.switchPlan(plan, tool: tool) } }
        }
    }

    func routine(_ run: RoutineRun) {
        let state = PCTaskAttributes.ContentState(done: run.doneCount, total: run.steps.count, current: run.current?.label,
                                                  state: run.state.rawValue, summary: run.summary ?? run.error)
        update(key: "routine." + run.id, attributes: PCTaskAttributes(kind: "routine", title: run.label, symbol: "bolt.fill"), state: state)
    }

    func switchPlan(_ plan: SwitchPlan, tool: AgentTool) {
        let done = plan.items.filter(\.isFinished).count
        let current = plan.items.first { $0.step == "moving" }?.name
        let finished = !plan.running
        let state = PCTaskAttributes.ContentState(done: done, total: plan.items.count, current: current,
                                                  state: finished ? (plan.state == "failed" ? "failed" : "done") : "running",
                                                  summary: finished ? "\(done) of \(plan.items.count) sessions moved" : nil)
        let title = "Moving to \(plan.toLabel ?? "another account")"
        update(key: "switch." + tool.rawValue, attributes: PCTaskAttributes(kind: "switch", title: title, symbol: "arrow.left.arrow.right"),
               state: state)
    }

    private func update(key: String, attributes: PCTaskAttributes, state: PCTaskAttributes.ContentState) {
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(10 * 60))
        if let a = activities[key] {
            Task {
                if state.finished {
                    await a.end(content, dismissalPolicy: .after(Date().addingTimeInterval(5 * 60)))
                } else {
                    await a.update(content)
                }
            }
            if state.finished { activities[key] = nil }
            return
        }
        // Nothing to start for a run we only saw finish.
        guard !state.finished, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activities[key] = try? Activity.request(attributes: attributes, content: content, pushType: nil)
    }
}
