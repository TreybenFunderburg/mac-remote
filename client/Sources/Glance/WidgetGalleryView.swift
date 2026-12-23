#if DEBUG
import SwiftUI
import WidgetKit

/// Debug only (`-widgetGallery YES`): every widget face at its real size on
/// made-up data, for simulator screenshots. The faces are the same views the
/// widget extension draws.
struct WidgetGalleryView: View {
    private let snap = WidgetSnapshot.sample
    private let offline: WidgetSnapshot = {
        var s = WidgetSnapshot.sample
        s.connected = false
        s.updatedAt = Date().addingTimeInterval(-47 * 60)
        s.waitingCount = 0
        s.waits = []
        s.disks[1].freeGiB = 21
        s.routine = WidgetSnapshot.Routine(label: "Away mode", done: 6, total: 6, state: "done")
        return s
    }()
    private let busy: WidgetSnapshot = {
        var s = WidgetSnapshot.sample
        s.routine = WidgetSnapshot.Routine(label: "Away mode", done: 3, total: 6, state: "running")
        s.top?.pct = 97
        s.gameMode = true
        return s
    }()

    // Point sizes of the iPhone 13 Pro Max's widgets.
    private let small = CGSize(width: 170, height: 170)
    private let medium = CGSize(width: 364, height: 170)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Widgets").font(.largeTitle.weight(.black)).foregroundStyle(.white)
                label("Home Screen · small")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 16)], spacing: 16) {
                    tile(WaitingWidgetView(snap: snap, family: .systemSmall), small)
                    tile(UsageWidgetView(snap: busy, family: .systemSmall), small)
                    tile(PCWidgetView(snap: busy, family: .systemSmall), small)
                    tile(PCWidgetView(snap: offline, family: .systemSmall), small)
                }
                label("Home Screen · medium")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 364), spacing: 16)], spacing: 16) {
                    tile(WaitingWidgetView(snap: snap, family: .systemMedium), medium)
                    tile(PCWidgetView(snap: snap, family: .systemMedium), medium)
                    tile(WaitingWidgetView(snap: offline, family: .systemMedium), medium)
                }
                label("Lock Screen")
                HStack(spacing: 18) {
                    lock(UsageWidgetView(snap: snap, family: .accessoryCircular), CGSize(width: 72, height: 72), circle: true)
                    lock(UsageWidgetView(snap: busy, family: .accessoryCircular), CGSize(width: 72, height: 72), circle: true)
                    lock(WaitingWidgetView(snap: snap, family: .accessoryRectangular), CGSize(width: 172, height: 76), circle: false)
                }
                label("Live Activity · routine running")
                PCTaskLockScreenView(attributes: PCTaskAttributes(kind: "routine", title: "Away mode", symbol: "bolt.fill"),
                                     state: .init(done: 3, total: 6, current: "Tailscale", state: "running", summary: nil))
                    .frame(maxWidth: 364).background(WPal.canvas, in: RoundedRectangle(cornerRadius: 22))
                label("Controls")
                HStack(spacing: 16) {
                    control("lock.fill", "Lock PC", on: false)
                    control("gamecontroller.fill", "Game mode", on: true)
                }
            }
            .padding(20)
            .padding(.bottom, 60)
        }
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.1, blue: 0.22), Color(red: 0.05, green: 0.08, blue: 0.16)],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func label(_ t: String) -> some View {
        Text(t.uppercased()).font(.caption.weight(.heavy)).foregroundStyle(.white.opacity(0.7))
    }

    private func tile<V: View>(_ v: V, _ size: CGSize) -> some View {
        v.padding(16)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(WPal.canvas, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func lock<V: View>(_ v: V, _ size: CGSize, circle: Bool) -> some View {
        v.foregroundStyle(.white)
            .frame(width: size.width, height: size.height)
            .padding(circle ? 0 : 6)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: circle ? size.width / 2 : 14))
            .environment(\.colorScheme, .dark)
    }

    private func control(_ symbol: String, _ title: String, on: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.title2)
                .foregroundStyle(on ? .black : .white)
                .frame(width: 64, height: 64)
                .background(on ? Color.white : Color.white.opacity(0.18), in: Circle())
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.white)
        }
    }
}
#endif
