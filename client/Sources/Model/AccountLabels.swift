import Foundation

/// Names shown for accounts: "Claude 1" ... "Claude 11" and "Codex 1" ...
/// "Codex 3" by default. The host config can name one, and a name typed on
/// this device wins over both. Labels are never emails.
struct AccountLabels {
    private let defaults: UserDefaults
    private static let key = "accountLabels"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func defaultLabel(tool: AgentTool, index: Int) -> String {
        "\(tool.title) \(max(index, 1))"
    }

    private var overrides: [String: String] {
        defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func label(for account: AgentAccount) -> String {
        if let mine = overrides[account.id], !mine.isEmpty { return mine }
        if let host = account.label?.trimmingCharacters(in: .whitespaces), !host.isEmpty,
           !host.contains("@") {
            return host
        }
        return Self.defaultLabel(tool: account.tool, index: account.index)
    }

    /// Empty or whitespace clears the local name.
    func rename(_ accountId: String, to name: String) {
        var o = overrides
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
        if trimmed.isEmpty || trimmed.contains("@") { o.removeValue(forKey: accountId) } else { o[accountId] = trimmed }
        defaults.set(o, forKey: Self.key)
    }
}
