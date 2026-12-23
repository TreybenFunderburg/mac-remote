import Foundation
import Security
import SwiftUI
import UIKit
import VisionKit

/// A saved host (plan 2, connect screen). The secret (a Windows pairing link,
/// or a Mac pairing code) lives in the Keychain, one item per favorite; the
/// rest is in UserDefaults.
struct Favorite: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case windowsV2 = "win-v2", macV1 = "mac-v1" }

    var id = UUID()
    var name: String
    /// MagicDNS name or address to connect to.
    var host: String
    var port: UInt16
    var kind: Kind
    /// The 100.x address that worked last time, tried if the name fails.
    var lastIP: String?
    /// helloOK's `os` ("windows", "macos"), or the pairing link's. Older saves
    /// have none: a v2 pairing then means the PC.
    var os: String?

    var platform: HostPlatform { HostPlatform(os: os) ?? (kind == .macV1 ? .mac : .windows) }
}

enum FavoritesStore {
    private static let key = "favorites.v1"

    static func load() -> [Favorite] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([Favorite].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [Favorite]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }

    static func secret(for id: UUID) -> String? { KeychainItem.load(account: "favorite.\(id)") }

    /// Adds a favorite, or updates the one for the same host and kind
    /// (re-pairing replaces the key). Returns its id.
    @discardableResult
    static func upsert(name: String, host: String, port: UInt16, kind: Favorite.Kind, secret: String,
                       os: String? = nil) -> UUID {
        var list = load()
        let id: UUID
        if let i = list.firstIndex(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.kind == kind }) {
            list[i].port = port
            if let os { list[i].os = os }
            id = list[i].id
        } else {
            let f = Favorite(name: name, host: host, port: port, kind: kind, os: os)
            list.append(f)
            id = f.id
        }
        save(list)
        KeychainItem.save(secret, account: "favorite.\(id)")
        return id
    }

    static func delete(_ id: UUID) {
        save(load().filter { $0.id != id })
        KeychainItem.delete(account: "favorite.\(id)")
    }

    /// Records which OS a saved host reported (helloOK), for its label.
    static func setOS(_ os: String?, for id: UUID) {
        guard let os, HostPlatform(os: os) != nil else { return }
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }), list[i].os != os else { return }
        list[i].os = os
        save(list)
    }

    static func rememberAddress(_ ip: String, for id: UUID) {
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }), list[i].lastIP != ip else { return }
        list[i].lastIP = ip
        save(list)
    }

    /// One-time move of the single saved pairing link (M1/M2) into a favorite.
    static func migrateIfNeeded() {
        guard load().isEmpty, let saved = WindowsPairingStore.load(),
              let link = PairingLink(saved) else { return }
        upsert(name: link.host, host: link.host, port: link.port, kind: .windowsV2, secret: saved, os: link.os)
    }
}

/// Generic-password Keychain items, readable only on this device while unlocked.
enum KeychainItem {
    static func save(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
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

    static func delete(account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
}

// MARK: - QR scanning

/// Scans the pairing QR a host (PC or Mac) writes (`--write-pairing-qr`). Needs a
/// camera; where there is none (the Simulator), the sheet offers pasting the
/// link instead.
struct PairingScannerSheet: View {
    let onLink: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScannerView { text in
                        guard PairingLink(text) != nil else { return }
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        onLink(text)
                        dismiss()
                    }
                    .ignoresSafeArea()
                } else {
                    ContentUnavailableView {
                        Label("No camera scanning here", systemImage: "qrcode.viewfinder")
                    } description: {
                        Text("Copy the pairing link from the PC or Mac instead, then paste it.")
                    } actions: {
                        Button("Paste link") {
                            if let s = UIPasteboard.general.string, PairingLink(s) != nil {
                                onLink(s.trimmingCharacters(in: .whitespacesAndNewlines))
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Scan pairing QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                if let s = code.payloadStringValue { onCode(s) }
            }
        }
    }
}
