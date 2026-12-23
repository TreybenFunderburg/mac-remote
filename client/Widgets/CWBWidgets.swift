import SwiftUI
import WidgetKit
import ActivityKit
import AppIntents

// The widget extension: Home Screen and Lock Screen widgets that read the
// snapshot the app leaves in the App Group, two Control Center controls,
// and the Live Activity for routines and account switches.

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snap: WidgetSnapshot?
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry { SnapshotEntry(date: Date(), snap: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(SnapshotEntry(date: Date(), snap: context.isPreview ? (WidgetSnapshot.load() ?? .sample) : WidgetSnapshot.load()))
    }

    /// The app reloads the timelines when its numbers change; these extra
    /// entries only move the "seen N min ago" line along.
    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let snap = WidgetSnapshot.load()
        let now = Date()
        let entries = [0, 16, 31, 61].map { SnapshotEntry(date: now.addingTimeInterval(Double($0) * 60), snap: snap) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(2 * 3600))))
    }
}

struct WaitingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cwb.waiting", provider: SnapshotProvider()) { entry in
            WaitingFace(entry: entry)
        }
        .configurationDisplayName("Waiting sessions")
        .description("Claude sessions on the PC that need you.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

private struct WaitingFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry
    var body: some View {
        WaitingWidgetView(snap: entry.snap, family: family, now: entry.date)
            .containerBackground(WPal.canvas, for: .widget)
            .widgetURL(WidgetLinks.waiting)
    }
}

struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cwb.usage", provider: SnapshotProvider()) { entry in
            UsageFace(entry: entry)
        }
        .configurationDisplayName("Account usage")
        .description("How much of the active Claude account is used.")
        .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

private struct UsageFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry
    var body: some View {
        UsageWidgetView(snap: entry.snap, family: family, now: entry.date)
            .containerBackground(WPal.canvas, for: .widget)
            .widgetURL(WidgetLinks.accounts)
    }
}

struct PCWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cwb.pc", provider: SnapshotProvider()) { entry in
            PCFace(entry: entry)
        }
        .configurationDisplayName("PC")
        .description("Online, disk space, game mode and what's waiting.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct PCFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry
    var body: some View {
        PCWidgetView(snap: entry.snap, family: family, now: entry.date)
            .containerBackground(WPal.canvas, for: .widget)
            .widgetURL(WidgetLinks.wall)
    }
}

// MARK: Controls (Control Center, Lock Screen, Action button)

struct LockPCControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "cwb.control.lock") {
            ControlWidgetButton(action: LockPCIntent()) {
                Label("Lock PC", systemImage: "lock.fill")
            }
        }
        .displayName("Lock PC")
        .description("Opens CWB Remote to confirm locking the PC.")
    }
}

struct GameModeValue: ControlValueProvider {
    var previewValue: Bool { false }
    func currentValue() async throws -> Bool { WidgetSnapshot.load()?.gameMode ?? false }
}

struct GameModeControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "cwb.control.gamemode", provider: GameModeValue()) { on in
            ControlWidgetToggle("Game mode", isOn: on, action: SetGameModeIntent()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: isOn ? "gamecontroller.fill" : "gamecontroller")
            }
        }
        .displayName("Game mode")
        .description("Opens CWB Remote to confirm turning the PC's game mode on or off.")
    }
}

// MARK: Live Activity

struct PCTaskLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PCTaskAttributes.self) { ctx in
            PCTaskLockScreenView(attributes: ctx.attributes, state: ctx.state)
                .activityBackgroundTint(WPal.canvas)
                .activitySystemActionForegroundColor(WPal.ink)
                .widgetURL(DeepLink.tab(ctx.attributes.kind == "switch" ? .accounts : .actions).url)
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: ctx.attributes.symbol).foregroundStyle(WPal.red).font(.title3)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(ctx.state.done)/\(ctx.state.total)").font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(ctx.attributes.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: ctx.state.progress).tint(WPal.go)
                        Text(ctx.state.finished ? (ctx.state.summary ?? ctx.state.state.capitalized) : (ctx.state.current.map { "Now: \($0)" } ?? "Starting"))
                            .font(.caption).foregroundStyle(WPal.ink2).lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: ctx.attributes.symbol).foregroundStyle(WPal.red)
            } compactTrailing: {
                Text("\(ctx.state.done)/\(ctx.state.total)").monospacedDigit()
            } minimal: {
                Gauge(value: ctx.state.progress) { EmptyView() }.gaugeStyle(.accessoryCircularCapacity).tint(WPal.go)
            }
            .widgetURL(DeepLink.tab(ctx.attributes.kind == "switch" ? .accounts : .actions).url)
        }
    }
}

@main
struct CWBWidgetBundle: WidgetBundle {
    var body: some Widget {
        WaitingWidget()
        UsageWidget()
        PCWidget()
        LockPCControl()
        GameModeControl()
        PCTaskLiveActivity()
    }
}
