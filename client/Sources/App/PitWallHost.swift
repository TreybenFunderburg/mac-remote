import SwiftUI
import AVFoundation

/// Owns the Pit Wall store and wires it to a source: the live control
/// channel (Windows host), or the DEBUG mock for previews and screenshots.
struct PitWallHost: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var switcher: HostSwitcher
    @StateObject private var store = PitWallStore()
    @StateObject private var files = FilesModel()
    let mock: Bool
    /// The switcher's connection serial this Pit Wall was made for.
    let serial: Int
    @State private var source: PitWallSource?
    @ObservedObject private var push = PushRegistrar.shared
    @State private var channel: FileTransferChannel?

    var body: some View {
        PitWallRoot(videoLayer: videoLayer, grabber: grabber, contentSize: contentSize)
            .environmentObject(store)
            .environment(\.hostCaps, caps)
            .environmentObject(files)
            .onAppear(perform: attach)
            .onAppear { if !mock { switcher.startPeeking() } }
            // After a switch the connection belongs to another machine: an
            // unsubscribe from this (old) Pit Wall would reach the new one.
            .onDisappear { if mock || switcher.serial == serial { store.send(.subscribe(false)) } }
            // The host forgets the subscription with the connection: ask
            // again after every reconnect.
            .onChange(of: client.status) { _, status in
                store.connectionChanged(connected: status == .connected)
                if status == .connected {
                    store.send(.subscribe(true))
                    store.resubscribeAway()
                    registerPush()
                    WidgetBridge.shared.write(force: true)
                } else {
                    WidgetBridge.shared.markDisconnected()
                }
                filesConnection()
            }
            .onChange(of: scenePhase) { _, phase in
                // Leaving the app: the widgets keep what it saw last.
                if phase == .background { WidgetBridge.shared.write(force: true) }
            }
            // The token can arrive after the connection.
            .onChange(of: push.token) { _, _ in registerPush() }
            .onChange(of: client.hasFiles) { _, _ in filesConnection() }
            .onChange(of: scenePhase) { _, phase in if phase == .active && files.available { files.processOutbox() } }
            // The Share Extension offers these sessions.
            .onReceive(store.$sessions) { files.saveSessionSnapshot($0) }
    }

    /// Files run on their own connection while the PC is connected and its
    /// host has them; paused transfers resume, shared items go out.
    private func filesConnection() {
        guard !mock else { return }
        let on = client.status == .connected && client.hasFiles
        if !on {
            channel?.close()
            files.connectionLost()
        }
        files.setAvailable(on)
        if on {
            files.resumeWaiting()
            files.processOutbox()
        }
    }

    private func attachFiles() {
        files.store = store
        files.gate = LocalAuthGate()
        #if DEBUG
        if mock {
            files.attach(FilesClient(transport: MockFilesHost.demo()), available: true)
            return
        }
        #endif
        let ch = FileTransferChannel(client: client)
        ch.onLost = { [weak files] in files?.connectionLost() }
        ch.busy = { [weak files] in files?.hasActive == true }
        channel = ch
        files.pairingKey = { [weak client] in client?.pairingKey }
        files.attach(FilesClient(transport: ch), available: false)
        filesConnection()
    }

    private func attach() {
        guard source == nil else { return }
        PitNotifier.shared.setUp()
        // Waits notify by default, so ask once now (iOS shows the prompt only
        // the first time); the Settings switch only asks when turned on.
        if UserDefaults.standard.object(forKey: "notifyWaits") as? Bool ?? true {
            PitNotifier.shared.requestPermission()
        }
        // Once the PC pushes waits itself, the app's own notifications would double up.
        store.onNewWait = { [weak store] session in
            if store?.shouldPostLocalWait ?? true { PitNotifier.shared.post(session) }
        }
        store.gate = LocalAuthGate()
        attachFiles()
        PitNotifierHook.clear = { PitNotifier.shared.clear($0) }
        PitNotifierHook.notSent = { PitNotifier.shared.postNotSent($0) }
        store.onBanner = { PitNotifier.shared.postSwitch($0) }
        LiveActivityController.shared.attach(store)
        #if DEBUG
        if mock {
            let m = MockPitWallSource()
            // `-pitStepDelay <seconds>`: slower mock routine steps for screenshots.
            if let d = Double(UserDefaults.standard.string(forKey: "pitStepDelay") ?? "") { m.stepDelay = d }
            client.rttMs = 18   // made up, so the health pill looks live
            source = m
            store.attach(m)
            WidgetBridge.shared.attach(store) { true }
            return
        }
        #endif
        let live = LiveControlSource(client: client)
        source = live
        store.attach(live)
        WidgetBridge.shared.attach(store) { [weak client] in client?.status == .connected }
        // PitWallRoot's onAppear runs before this one, while the store has no
        // source yet, so its subscribe is dropped: send it here.
        store.send(.subscribe(true))
        store.resubscribeAway()
        registerPush()
    }

    private func registerPush() {
        guard !mock, let token = push.token else { return }
        store.registerPush(PushRegistrar.registration(token: token))
    }

    /// What the machine on screen can do (tabs, Windows-only tools).
    private var caps: HostCapabilities {
        #if DEBUG
        if mock { return Self.mockCaps }
        #endif
        if client.hostInfo != nil { return client.capabilities }
        return switcher.activeCaps ?? HostCapabilities(nil)
    }

    #if DEBUG
    /// `-pitMockOS macos`: the mock behaves like the Mac host.
    static var mockCaps: HostCapabilities {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if HostPlatform(os: args["pitMockOS"] as? String) == .mac {
            return HostCapabilities(platform: .mac, features: ["actions", "status", "sessions"])
        }
        return HostCapabilities(nil)
    }
    #endif

    private var videoLayer: CALayer {
        #if DEBUG
        if mock { return MockDesktop.layer }
        #endif
        return client.decoder.layer
    }

    private var grabber: FrameGrabber? {
        #if DEBUG
        if mock { return Self.mockGrabber }
        #endif
        return Self.liveGrabber(client.decoder.layer)
    }

    private var contentSize: CGSize {
        #if DEBUG
        if mock { return MockDesktop.size }
        #endif
        guard let info = client.hostInfo, info.displayWidth > 0 else { return CGSize(width: 1920, height: 1080) }
        return CGSize(width: info.displayWidth, height: info.displayHeight)
    }

    #if DEBUG
    @MainActor private static let mockGrabber = StillFrameGrabber(image: MockDesktop.image)
    #endif
    @MainActor private static var live: LiveFrameGrabber?
    @MainActor private static func liveGrabber(_ layer: AVSampleBufferDisplayLayer) -> LiveFrameGrabber {
        if let live, live.layer === layer { return live }
        let g = LiveFrameGrabber(layer: layer)
        live = g
        return g
    }
}
