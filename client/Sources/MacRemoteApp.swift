import SwiftUI
import Network
import Security

@main
struct MacRemoteApp: App {
    @StateObject private var client = RemoteClient()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(client)
                .preferredColorScheme(.dark)
                .persistentSystemOverlays(.hidden)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        Group {
            if client.status == .connected {
                RemoteView()
            } else {
                ConnectView()
            }
        }
    }
}

// MARK: - Connect

struct ConnectView: View {
    @EnvironmentObject var client: RemoteClient
    // Once you connect, the code is saved in the Keychain.
    @State private var token: String = Keychain.loadToken() ?? ""
    @State private var manualHost: String = UserDefaults.standard
        .string(forKey: "lastHost") ?? ""
    @State private var showManual = false

    var body: some View {
        NavigationStack {
            Form {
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
                    DisclosureGroup("Connect by IP address", isExpanded: $showManual) {
                        TextField("192.168.1.50", text: $manualHost)
                            .keyboardType(.decimalPad)
                            .font(.system(.body, design: .monospaced))
                        Button("Connect") {
                            commit()
                            client.connect(toHost: manualHost, token: token)
                        }
                        .disabled(manualHost.isEmpty || token.count < 4)
                    }
                } footer: {
                    Text("Use this if Bonjour discovery is blocked on your network.")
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
        .onAppear { client.startDiscovery() }
        .onDisappear { client.stopDiscovery() }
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
