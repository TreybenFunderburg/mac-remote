import Foundation
import Combine
import WidgetKit

/// Keeps the App Group snapshot in step with the store, so the widgets,
/// Lock Screen gauges and controls show what the app last saw. Writes at
/// most every few seconds, and only when something a widget shows changed.
@MainActor
final class WidgetBridge {
    static let shared = WidgetBridge()

    private var bag: AnyCancellable?
    private weak var store: PitWallStore?
    private var connected: () -> Bool = { false }
    private var last: WidgetSnapshot?
    private var lastWrite = Date.distantPast
    /// Tests swap the reload.
    var reload: () -> Void = {
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
    }

    func attach(_ store: PitWallStore, connected: @escaping () -> Bool) {
        self.store = store
        self.connected = connected
        bag = store.objectWillChange
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.write() } }
    }

    /// Writes now (on connect, disconnect and going to the background).
    func write(force: Bool = false) {
        guard let store else { return }
        let snap = store.widgetSnapshot(connected: connected())
        // Same content (ignoring the time) and written in the last 10 minutes: skip.
        if !force, var old = last {
            old.updatedAt = snap.updatedAt
            if old == snap, Date().timeIntervalSince(lastWrite) < 600 { return }
        }
        snap.save()
        last = snap
        lastWrite = Date()
        reload()
    }

    /// The connection dropped: keep the last numbers but mark them old.
    func markDisconnected() {
        guard var snap = last ?? WidgetSnapshot.load() else { return }
        guard snap.connected else { return }
        snap.connected = false
        snap.save()
        last = snap
        reload()
    }
}
