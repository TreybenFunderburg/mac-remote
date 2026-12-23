import Foundation
import SwiftUI
import UIKit

// Away-ready view helpers (host-win/README-away.md). The wire shapes are in
// shared/Protocol.swift (AwaySnapshotWire and friends); these add what the
// screens need: colors, words, and what the phone remembers.

/// ok, warn, bad, unknown, manual -> a level the screens color.
enum AwayLevel: String {
    case ok, warn, bad, unknown, manual

    init(_ raw: String) { self = AwayLevel(rawValue: raw) ?? .unknown }

    var color: Color {
        switch self {
        case .ok: return Pit.go
        case .warn: return Pit.amber
        case .bad: return Pit.red
        case .unknown, .manual: return Pit.idle
        }
    }

    var ink: Color {
        switch self {
        case .ok: return Pit.goInk
        case .warn: return Pit.amberInk
        case .bad: return Pit.redInk
        case .unknown, .manual: return Pit.ink2
        }
    }

    var word: String {
        switch self {
        case .ok: return "OK"
        case .warn: return "Check"
        case .bad: return "Needs you"
        case .unknown: return "Unknown"
        case .manual: return "One-time step"
        }
    }

    /// Worst first when sorting.
    var rank: Int {
        switch self {
        case .bad: return 0
        case .warn: return 1
        case .manual: return 2
        case .unknown: return 3
        case .ok: return 4
        }
    }
}

/// The pages of the Away sheet.
enum AwayPage: String, CaseIterable, Identifiable, Hashable {
    case power, trip, alerts
    var id: String { rawValue }
    var title: String {
        switch self {
        case .power: return "Power"
        case .trip: return "Before trip"
        case .alerts: return "Alerts"
        }
    }
}

extension AwayHealthItem {
    var level: AwayLevel { AwayLevel(state) }
    var symbol: String {
        if id.hasPrefix("disk.") { return "internaldrive" }
        switch id {
        case "host": return "pc"
        case "wsl": return "terminal"
        case "tailscale": return "network"
        case "ram": return "memorychip"
        case "sessions": return "square.stack.3d.up"
        case "watchdog": return "laptopcomputer"
        default: return "circle.dashed"
        }
    }
}

extension AwayCheckItem {
    var level: AwayLevel { AwayLevel(state) }
}

extension AwaySnapshotWire {
    /// Checklist items that are done.
    var readyCount: Int { checklist.filter { $0.level == .ok }.count }
}

/// Push kinds as the Alerts page lists them.
enum AwayKind {
    static func title(_ kind: String) -> String {
        switch kind {
        case "claude": return "Claude needs you"
        case "pc": return "PC offline or back"
        case "disk": return "Disk low"
        case "account": return "Account switched"
        case "health": return "WSL, Tailscale, memory"
        case "work": return "Blasts, releases, other tools"
        default: return kind.capitalized
        }
    }
    static func detail(_ kind: String) -> String {
        switch kind {
        case "claude": return "A prompt waits. Yes and No right on the notification for safe ones."
        case "pc": return "Sent by the Mac watchdog when the PC stops answering, and when it is back."
        case "disk": return "M:, C: or Linux under the 25 GiB floor."
        case "account": return "Switched, maxed out, or needs signing in."
        case "health": return "WSL down, Tailscale down, memory nearly full."
        case "work": return "Messages other tools on the PC post."
        default: return ""
        }
    }
}

/// "22:00" <-> a Date today, for the time pickers.
enum ClockText {
    static func date(_ text: String, calendar: Calendar = .current) -> Date {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        let h = parts.first.map { min(max($0, 0), 23) } ?? 0
        let m = parts.count > 1 ? min(max(parts[1], 0), 59) : 0
        return calendar.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date()
    }
    static func text(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

/// Where the Mac watchdog answers, remembered from the last snapshot so Wake
/// works while the PC is off.
enum WatchdogStore {
    private static let hostKey = "awayWatchdogHost"
    private static let portKey = "awayWatchdogPort"

    static func save(host: String, port: Int, _ d: UserDefaults = .standard) {
        d.set(host, forKey: hostKey)
        d.set(port, forKey: portKey)
    }

    static func load(_ d: UserDefaults = .standard) -> (host: String, port: UInt16)? {
        guard let host = d.string(forKey: hostKey), !host.isEmpty else { return nil }
        let p = d.integer(forKey: portKey)
        return (host, UInt16(clamping: p > 0 ? p : 7789))
    }
}

/// This phone's APNs device token, and whether the PC has it.
@MainActor
final class PushRegistrar: ObservableObject {
    static let shared = PushRegistrar()
    private static let tokenKey = "apnsDeviceToken"

    /// Lowercase hex, or nil before iOS hands one over.
    @Published private(set) var token: String?

    init(defaults: UserDefaults = .standard) {
        token = defaults.string(forKey: Self.tokenKey)
    }

    func update(_ data: Data, defaults: UserDefaults = .standard) {
        let hex = data.hexString
        defaults.set(hex, forKey: Self.tokenKey)
        token = hex
    }

    /// The registration for this build and device.
    static func registration(token: String, bundle: Bundle = .main,
                             idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) -> PushRegisterWire {
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        return PushRegisterWire(token: token, env: env, topic: bundle.bundleIdentifier ?? "",
                                teamId: (bundle.object(forInfoDictionaryKey: "CWBTeamID") as? String) ?? "",
                                device: idiom == .pad ? "iPad" : "iPhone")
    }
}
