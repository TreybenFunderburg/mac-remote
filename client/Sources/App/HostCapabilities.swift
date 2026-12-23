import SwiftUI

/// Which machine a saved host is.
enum HostPlatform: String, Codable, Equatable {
    case windows, mac

    /// From helloOK's `os` ("windows", "macos") or a pairing link's `os`
    /// ("win", "mac"). Unknown values stay nil.
    init?(os: String?) {
        switch os?.lowercased() {
        case "windows", "win": self = .windows
        case "macos", "mac", "darwin": self = .mac
        default: return nil
        }
    }

    /// The short word the UI uses: "PC" or "Mac".
    var noun: String { self == .windows ? "PC" : "Mac" }
    var symbol: String { self == .windows ? "pc" : "laptopcomputer" }
}

/// What the connected host can do, from its helloOK. The Windows host gets
/// exactly what it always had (every tab, every Windows tool); any other
/// host gets only what its `features` list names, so a tab with nothing
/// behind it is never shown.
struct HostCapabilities: Equatable {
    var platform: HostPlatform
    var protocolVersion: Int
    var features: Set<String>

    init(platform: HostPlatform, protocolVersion: Int = 2, features: Set<String>) {
        self.platform = platform
        self.protocolVersion = protocolVersion
        self.features = features
    }

    /// nil (DEBUG mocks, or before helloOK) behaves like the Windows host.
    init(_ info: HostInfo?) {
        guard let info else {
            self.init(platform: .windows, features: ["actions", "status", "sessions", "accounts"])
            return
        }
        self.init(platform: HostPlatform(os: info.os) ?? .mac,
                  protocolVersion: info.protocolVersion ?? 1, features: Set(info.features ?? []))
    }

    var isWindows: Bool { platform == .windows }

    /// Protocol v2 hosts (Windows, and the Mac host in host-mac/) get the Pit
    /// Wall; the original v1 Mac host keeps the original remote view.
    var usesPitWall: Bool { isWindows || protocolVersion >= 2 }

    var tabs: [PitTab] {
        if isWindows { return PitTab.allCases }
        return PitTab.allCases.filter { tab in
            switch tab {
            case .wall, .screen: return true
            case .sessions: return features.contains("sessions")
            case .actions: return features.contains("actions")
            case .files: return features.contains("files")
            case .accounts: return features.contains("accounts")
            }
        }
    }

    func shows(_ tab: PitTab) -> Bool { tabs.contains(tab) }

    // Windows-only tools on the Screen.
    var secureAttention: Bool { isWindows }
    var taskbar: Bool { isWindows }
    var upright: Bool { isWindows }
    /// The modifier key on bit 16: Win on a PC, Command on a Mac.
    var superKeyLabel: String { isWindows ? "win" : "cmd" }
    var superKeySpoken: String { isWindows ? "Windows key" : "Command" }
    var noun: String { platform.noun }
}

extension HostCapabilities {
    /// Key-strip labels: the Windows names on a PC, the Mac names on a Mac.
    func label(_ m: WinModifier) -> String {
        guard !isWindows else { return m.label }
        switch m {
        case .win: return "cmd"
        case .alt: return "opt"
        default: return m.label
        }
    }

    func spoken(_ m: WinModifier) -> String {
        guard !isWindows else { return m.spoken }
        switch m {
        case .win: return "Command"
        case .alt: return "Option"
        default: return m.spoken
        }
    }
}

private struct HostCapsKey: EnvironmentKey {
    static let defaultValue = HostCapabilities(nil)
}

extension EnvironmentValues {
    /// What the host on screen can do; PitWallHost sets it.
    var hostCaps: HostCapabilities {
        get { self[HostCapsKey.self] }
        set { self[HostCapsKey.self] = newValue }
    }
}
