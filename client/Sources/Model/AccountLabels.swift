import Foundation

/// Names shown for accounts: "Claude 1" ... "Claude 11" and "Codex 1" ...
/// "Codex 3" by default. The host config can name one (often the account's
/// email, up to 64 characters), and a name typed on this device wins over both.
struct AccountLabels {
    private let defaults: UserDefaults
    private static let key = "accountLabels"
    /// The host allows 1-64 characters; a name typed here has the same limit.
    static let maxLength = 64

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func defaultLabel(tool: AgentTool, index: Int) -> String {
        "\(tool.title) \(max(index, 1))"
    }

    /// Trimmed, control characters dropped, at most `maxLength` characters.
    static func clean(_ raw: String) -> String {
        let kept = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        return String(kept.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
    }

    private var overrides: [String: String] {
        defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func label(for account: AgentAccount) -> String {
        if let mine = overrides[account.id], !mine.isEmpty { return mine }
        if let host = account.label.map(Self.clean), !host.isEmpty { return host }
        return Self.defaultLabel(tool: account.tool, index: account.index)
    }

    /// Empty or whitespace clears the local name.
    func rename(_ accountId: String, to name: String) {
        var o = overrides
        let cleaned = Self.clean(name)
        if cleaned.isEmpty { o.removeValue(forKey: accountId) } else { o[accountId] = cleaned }
        defaults.set(o, forKey: Self.key)
    }
}
