using System.Text.Json;
using System.Text.Json.Serialization;

namespace WinRemote.Power;

enum Risk { Low, Medium, High }

/// One parameter. Types: text, int, bool, enum, dirRef, sessionRef, accountRef, appRef.
sealed record ParamDef(string Name, string Type, bool Required = true, int MaxLen = 200, long Min = 0, long Max = 0,
    string[]? Options = null, bool Secret = false);

/// One catalog action. Ids are stable; the phone shows Label.
sealed record ActionDef(string Id, string Label, string Group, Risk Risk, ParamDef[] Params, string? Needs = null)
{
    public object ToWire() => new
    {
        id = Id, label = Label, group = Group,
        risk = Risk.ToString().ToLowerInvariant(),
        @params = Params.Select(p => new
        {
            name = p.Name, type = p.Type, required = p.Required,
            maxLen = p.Type == "text" ? p.MaxLen : (int?)null,
            min = p.Type == "int" ? p.Min : (long?)null,
            max = p.Type == "int" ? p.Max : (long?)null,
            options = p.Options,
        }),
    };
}

static class Catalog
{
    static ParamDef Session => new("session", "sessionRef");
    static ParamDef Dir => new("dir", "dirRef");

    /// Every action the host knows. "Needs" = "wsl" hides it when there is no helper.
    public static readonly ActionDef[] All =
    [
        // Sessions (P2)
        new("claude.new", "New Claude", "sessions", Risk.Low,
            [Dir, new("name", "text", false, 40), new("account", "accountRef", false), new("prompt", "text", false, 4000, Secret: true)], "wsl"),
        new("claude.resume", "Resume Claude", "sessions", Risk.Low,
            [new("sessionId", "text", true, 36), new("account", "accountRef", false), new("dir", "dirRef", false), new("name", "text", false, 40)], "wsl"),
        new("claude.recent", "Recent sessions", "sessions", Risk.Low, [new("account", "accountRef", false)], "wsl"),
        new("claude.focus", "Show on PC", "sessions", Risk.Low, [Session], "wsl"),
        new("claude.answer", "Answer", "sessions", Risk.Low,
            [Session, new("statusAt", "int", true, Min: 0, Max: long.MaxValue),
             new("choice", "enum", true, Options: ["yes", "always", "no", "option", "text"]),
             new("option", "int", false, Min: 1, Max: 9), new("text", "text", false, 2000, Secret: true),
             // "push": a lock-screen Yes/No (README-away.md); the host re-checks the prompt is low-risk.
             new("via", "enum", false, Options: ["push"])], "wsl"),
        new("claude.send", "Send to session", "sessions", Risk.Low,
            [Session, new("text", "text", true, 4000, Secret: true), new("enter", "bool", false)], "wsl"),
        new("claude.tail", "Last lines", "sessions", Risk.Low, [Session, new("n", "int", false, Min: 1, Max: 40)], "wsl"),
        new("claude.stop", "Stop session", "sessions", Risk.Medium, [Session], "wsl"),
        // The session's "Reopen after restart" switch (~/.cwb/reopen-skip.tsv).
        new("session.reopen", "Reopen after restart", "sessions", Risk.Low, [Session, new("on", "bool", true)], "wsl"),
        new("term.open", "New WSL terminal", "sessions", Risk.Low, [Dir], "wsl"),
        new("upright.on", "Upright", "screen", Risk.Low, [new("session", "sessionRef", false)]),
        new("upright.off", "Restore window", "screen", Risk.Low, []),
        // WSL
        new("wsl.mode", "WSL memory mode", "wsl", Risk.Low, [new("mode", "enum", true, Options: ["game", "night"])], "wsl"),
        new("wsl.restart", "Restart WSL", "wsl", Risk.High, []),
        new("proc.top", "Top processes", "wsl", Risk.Low, [], "wsl"),
        new("proc.kill", "Stop process", "wsl", Risk.High,
            [new("pid", "int", true, Min: 2, Max: 4_194_304), new("start", "text", true, 20)], "wsl"),
        // PC (P1, P3)
        new("text.send", "Text box", "pc", Risk.Low, [new("text", "text", true, 65536, Secret: true), new("enter", "bool", false)]),
        new("clip.pull", "Get PC clipboard", "pc", Risk.Low, []),
        new("clip.push", "Set PC clipboard", "pc", Risk.Low, [new("text", "text", true, 65536, Secret: true)]),
        new("app.open", "Open app", "pc", Risk.Low, [new("app", "appRef")]),
        new("pc.lock", "Lock PC", "power", Risk.Low, []),
        new("pc.signout", "Sign out", "power", Risk.High, []),
        new("pc.restart", "Restart PC", "power", Risk.High, []),
        new("pc.shutdown", "Shut down PC", "power", Risk.High, [new("word", "enum", true, Options: ["shutdown"])]),
        new("host.restart", "Restart host", "power", Risk.High, []),
        // Away-ready (README-away.md): fixes on the before-trip page, run by the secure service.
        new("wu.pause", "Pause Windows Update", "away", Risk.Medium, [new("days", "int", true, Min: 1, Max: AwayOps.MaxPauseDays)]),
        new("power.fix", "Fix power settings", "away", Risk.Medium, []),
        new("rdp.fix", "Remote Desktop (Tailscale only)", "away", Risk.High, []),
        new("update.apply", "Apply host update", "away", Risk.High, []),
        new("push.test", "Send a test push", "away", Risk.Low, []),
        new("health.check", "Check health now", "away", Risk.Low, []),
        new("mac.check", "Check Mac", "status", Risk.Low, [], "wsl"),
        new("audit.tail", "Recent actions", "status", Risk.Low, [new("n", "int", false, Min: 1, Max: 200)]),
    ];

    public static ActionDef? Find(string id) => All.FirstOrDefault(a => a.Id == id);

    /// Typed parameter values, or an error. Unknown parameters are refused.
    public static (Dictionary<string, object?> values, string? error) Validate(ActionDef def, JsonElement? parameters)
    {
        var values = new Dictionary<string, object?>();
        var given = new Dictionary<string, JsonElement>();
        if (parameters is { ValueKind: JsonValueKind.Object } obj)
            foreach (var p in obj.EnumerateObject()) given[p.Name] = p.Value;
        else if (parameters is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) })
            return (values, "params must be an object");
        foreach (var name in given.Keys)
            if (def.Params.All(p => p.Name != name)) return (values, $"unknown parameter '{name}'");
        foreach (var p in def.Params)
        {
            if (!given.TryGetValue(p.Name, out var v) || v.ValueKind == JsonValueKind.Null)
            {
                if (p.Required) return (values, $"'{p.Name}' is required");
                continue;
            }
            switch (p.Type)
            {
                case "int":
                    if (v.ValueKind != JsonValueKind.Number || !v.TryGetInt64(out var n)) return (values, $"'{p.Name}' must be an integer");
                    if (n < p.Min || n > p.Max) return (values, $"'{p.Name}' must be {p.Min}..{p.Max}");
                    values[p.Name] = n;
                    break;
                case "bool":
                    if (v.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return (values, $"'{p.Name}' must be true or false");
                    values[p.Name] = v.GetBoolean();
                    break;
                default:
                    if (v.ValueKind != JsonValueKind.String) return (values, $"'{p.Name}' must be a string");
                    var s = v.GetString()!;
                    int max = p.Type == "text" ? p.MaxLen : 1024;
                    if (s.Length == 0 || s.Length > max) return (values, $"'{p.Name}' must be 1..{max} characters");
                    if (s.Contains('\0')) return (values, $"'{p.Name}' contains a NUL");
                    if (p.Type == "enum" && !(p.Options ?? []).Contains(s)) return (values, $"'{p.Name}' must be one of {string.Join(", ", p.Options ?? [])}");
                    values[p.Name] = s;
                    break;
            }
        }
        if (ShellEscape(def.Id, values) is { } bang) return (values, bang);
        return (values, null);
    }

    /// Text typed into a Claude session that starts with "!" runs as a shell
    /// command there (bash mode). The phone sends text, never commands.
    /// Control characters are refused too: Ctrl+A ("x\u0001!") would move the
    /// cursor to the start of the line and type the "!" there, and Esc starts
    /// key sequences. A first prompt (argv, never typed) may have line breaks.
    static string? ShellEscape(string action, Dictionary<string, object?> values)
    {
        string? key = action switch { "claude.send" or "claude.answer" => "text", "claude.new" => "prompt", _ => null };
        if (key is null || !values.TryGetValue(key, out var v) || v is not string t) return null;
        bool lines = action == "claude.new";
        if (t.Any(c => char.IsControl(c) && !(lines && c == '\n')))
            return $"'{key}' may contain only plain text (no control characters)";
        return t.TrimStart().StartsWith('!')
            ? $"'{key}' may not start with \"!\" (it would run a shell command in the session)"
            : null;
    }

    /// A session name usable as a tab title and `claude -n` value. No leading
    /// "-" or space, so wt.exe and claude never read it as an option.
    public static bool ValidName(string s) =>
        s.Length is >= 1 and <= 40 && s[0] is not ('-' or ' ')
        && s.All(c => char.IsAsciiLetterOrDigit(c) || c is ' ' or '.' or '_' or '-');

    public static bool ValidUuid(string s) =>
        s.Length == 36 && Guid.TryParseExact(s, "D", out _) && s == s.ToLowerInvariant();
}

/// What the phone sends (0x40).
sealed class ActionRequestMsg
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("action")] public string Action { get; set; } = "";
    [JsonPropertyName("params")] public JsonElement? Params { get; set; }
    [JsonPropertyName("confirm")] public bool Confirm { get; set; }
    [JsonPropertyName("nonce")] public string? Nonce { get; set; }
    [JsonPropertyName("proof")] public string? Proof { get; set; }
}
