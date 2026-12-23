import SwiftUI
import Network
import Security

@main
struct MacRemoteApp: App {
    @StateObject private var client: RemoteClient
    /// Notification delegate before launch ends, and the APNs token.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Saved machines and switching between them; shares the one client.
    @StateObject private var switcher: HostSwitcher

    init() {
        let c = RemoteClient()
        _client = StateObject(wrappedValue: c)
        let s = HostSwitcher(client: c)
        s.reload()
        _switcher = StateObject(wrappedValue: s)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(client)
                .environmentObject(switcher)
                .preferredColorScheme(.dark)
                .persistentSystemOverlays(.hidden)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var switcher: HostSwitcher
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            #if DEBUG
            if Self.mockPitWall {
                // `-pitwallMock YES`: the Pit Wall tabs on made-up data, no PC.
                // `-pitMockOS macos` makes it a Mac; `-pitMockHosts YES` adds a
                // saved PC and Mac to the switcher.
                PitWallHost(mock: true, serial: 0)
            } else {
                live
            }
            #else
            live
            #endif
        }
        .onChange(of: client.status) { _, status in
            switcher.connectionChanged(status, favoriteID: client.favoriteID, info: client.hostInfo)
        }
        // Other machines are watched only while the app is on screen.
        .onChange(of: phase) { _, p in
            if p == .active, client.status.showsRemote { switcher.startPeeking() }
            if p == .background { switcher.stopPeeking() }
        }
        // Widget taps, controls and Siri: cwbremote:// links. They only open a
        // tab or a confirm sheet; nothing runs without a tap in the app.
        .onOpenURL { url in
            guard let link = DeepLink(url: url) else { return }
            if case .command(let c) = link { PendingCommand.post(c) } else { AppInbox.link = link }
            NotificationCenter.default.post(name: .cwbPendingCommand, object: nil)
        }
        #if DEBUG
        .overlay {
            if Self.widgetGallery { WidgetGalleryView() }
        }
        #endif
    }

    /// Protocol v2 hosts (the PC, and the Mac host in host-mac/) get the Pit
    /// Wall; the original Mac host keeps the original view. While switching
    /// machines the Pit Wall stays up with a banner.
    @ViewBuilder private var live: some View {
        if client.status.showsRemote || switcher.switchingTo != nil {
            if caps.usesPitWall {
                // A new Pit Wall (store, subscriptions) for each machine.
                PitWallHost(mock: false, serial: switcher.serial).id(switcher.serial)
            } else {
                RemoteView()
            }
        } else {
            ConnectView()
        }
    }

    private var caps: HostCapabilities {
        client.hostInfo != nil ? client.capabilities : (switcher.activeCaps ?? HostCapabilities(nil))
    }

    #if DEBUG
    /// `-widgetGallery YES`: the widgets drawn in the app, for screenshots.
    static var widgetGallery: Bool {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["widgetGallery"] != nil
    }

    static var mockPitWall: Bool {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["pitwallMock"] != nil
    }
    #endif
}

// MARK: - Connect

struct ConnectView: View {
    @EnvironmentObject var client: RemoteClient
    // Once you connect, the code is saved in the Keychain.
    @State private var token: String = Keychain.loadToken() ?? ""
    @State private var manualHost: String = UserDefaults.standard
        .string(forKey: "lastHost") ?? ""
    @State private var showManual = false
    // Windows PC (protocol v2). The link holds the key, so it is kept in the
    // Keychain; the host override is just a name or address.
    @State private var pairingLink: String = WindowsPairingStore.load() ?? ""
    @State private var windowsHost: String = UserDefaults.standard
        .string(forKey: "lastWindowsHost") ?? ""
    @State private var showWindows = false
    @State private var favorites: [Favorite] = []
    @State private var showScanner = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(favorites) { fav in
                        Button { connect(fav) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: fav.kind == .windowsV2 ? fav.platform.symbol : "desktopcomputer")
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fav.name).foregroundStyle(.primary)
                                    Text(fav.kind == .windowsV2 ? (fav.platform == .mac ? "Mac" : "Windows PC") : "Mac (original host)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                FavoritesStore.delete(fav.id)
                                favorites = FavoritesStore.load()
                            } label: { Label("Forget", systemImage: "trash") }
                        }
                    }
                    Button { showScanner = true } label: {
                        Label("Scan pairing QR", systemImage: "qrcode.viewfinder")
                    }
                } header: {
                    Text("Favorites")
                } footer: {
                    if favorites.isEmpty {
                        Text("Scan the QR code the PC shows, or connect once below; connected hosts are saved here.")
                    }
                }

                Section("Pairing code") {
                    TextField("ABCD-EFGH", text: $token)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Text("Shown in the MacRemote Host menubar icon on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Macs on this network") {
                    if client.hosts.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(client.hosts) { host in
                        Button {
                            commit(); client.connect(to: host.endpoint, token: token)
                        } label: {
                            Label(host.name, systemImage: "desktopcomputer")
                        }
                        .disabled(token.count < 4)
                    }
                }

                Section {
                    DisclosureGroup("Windows PC", isExpanded: $showWindows) {
                        TextField("Pairing link (mrw2://…)", text: $pairingLink)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                        TextField("Host name or IP (optional)", text: $windowsHost)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                        Button("Connect to PC") { connectWindows() }
                            .disabled(PairingLink(pairingLink) == nil)
                    }
                } footer: {
                    Text("Paste the link the PC host shows when pairing. Leave the host empty to use the name in the link, or type its Tailscale name or 100.x address.")
                }

                Section {
                    DisclosureGroup("Connect by host name or IP", isExpanded: $showManual) {
                        TextField("Host name or IP", text: $manualHost)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                        Button("Connect") {
                            commit()
                            let id = FavoritesStore.upsert(name: manualHost, host: manualHost, port: defaultPort,
                                                           kind: .macV1, secret: token)
                            favorites = FavoritesStore.load()
                            client.connect(toHost: manualHost, token: token)
                            client.favoriteID = id
                        }
                        .disabled(manualHost.isEmpty || token.count < 4)
                    }
                } footer: {
                    Text("Use this if Bonjour discovery is blocked on your network.")
                }

                if WatchdogStore.load() != nil, WindowsPairingStore.load() != nil {
                    Section {
                        WakeControl(prominent: true)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    } footer: {
                        Text("PC off or asleep? The Mac watchdog sends it a Wake-on-LAN packet. Face ID first.")
                    }
                }

                if case .failed(let message) = client.status {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("MacRemote")
        }
        .sheet(isPresented: $showScanner) {
            PairingScannerSheet { scanned in
                pairingLink = scanned
                windowsHost = ""
                connectWindows()
            }
        }
        .onAppear {
            FavoritesStore.migrateIfNeeded()
            favorites = FavoritesStore.load()
            client.startDiscovery()
            #if DEBUG
            // Simulator/test hook: `-mrw2AutoConnect <link> [-mrw2Host <host>]`
            // as launch arguments (the volatile argument domain, never saved).
            // Debug builds only.
            let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            if let auto = args["mrw2AutoConnect"] as? String, PairingLink(auto) != nil {
                pairingLink = auto
                windowsHost = args["mrw2Host"] as? String ?? ""
                connectWindows()
            }
            #endif
        }
        .onDisappear { client.stopDiscovery() }
        // Opening an mrw2:// link fills in the form; it never connects by itself,
        // so a link from elsewhere can't silently point the app at another host.
        .onOpenURL { url in
            guard url.scheme == "mrw2", PairingLink(url.absoluteString) != nil else { return }
            pairingLink = url.absoluteString
            windowsHost = ""
            showWindows = true
        }
    }

    private func connectWindows() {
        let text = pairingLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = PairingLink(text) else { return }
        let typed = windowsHost.trimmingCharacters(in: .whitespaces)
        let host = typed.isEmpty ? link.host : typed
        WindowsPairingStore.save(text)
        UserDefaults.standard.set(typed, forKey: "lastWindowsHost")
        let id = FavoritesStore.upsert(name: link.host, host: host, port: link.port,
                                       kind: .windowsV2, secret: text, os: link.os)
        favorites = FavoritesStore.load()
        client.connect(toHost: host, link: link)
        client.favoriteID = id
    }

    private func connect(_ fav: Favorite) {
        guard let secret = FavoritesStore.secret(for: fav.id) else { return }
        switch fav.kind {
        case .windowsV2:
            guard let link = PairingLink(secret) else { return }
            client.connect(toHost: fav.host, link: link, fallbackIP: fav.lastIP)
        case .macV1:
            client.connect(toHost: fav.host, port: fav.port, token: secret)
        }
        client.favoriteID = fav.id
    }

    private func commit() {
        token = token.uppercased().trimmingCharacters(in: .whitespaces)
        Keychain.saveToken(token)
        UserDefaults.standard.set(manualHost, forKey: "lastHost")
    }
}

// MARK: - Keychain

/// The pairing token grants full control of the Mac, so it belongs in the
/// Keychain rather than UserDefaults (which lands in unencrypted backups).
enum Keychain {
    private static let account = "macremote.pairing"

    static func saveToken(_ token: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)

        var add = query
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func loadToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
