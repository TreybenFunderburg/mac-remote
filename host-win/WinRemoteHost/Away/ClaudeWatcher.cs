using System.Text.Json;
using System.Text.Json.Nodes;

namespace WinRemote.Away;

enum PromptClass { NotWaiting, Safe, Risky, Question }

/// "Claude needs you": watches the session list for new waits and turns each
/// into a push. Also decides which prompts a lock-screen Yes may answer
/// (README-away.md, "Low-risk").
static class ClaudePrompts
{
    static readonly HashSet<string> SafeTools = ["Read", "Glob", "Grep", "LS", "WebFetch", "WebSearch", "TodoWrite",
        "Edit", "MultiEdit", "Write", "NotebookEdit"];

    static readonly HashSet<string> ReadOnlyCommands = ["ls", "cat", "head", "tail", "wc", "pwd", "echo", "grep", "rg",
        "which", "whoami", "date", "df", "du", "file", "stat", "tree", "uptime", "free", "nproc", "uname"];

    static readonly HashSet<string> ReadOnlyGit = ["status", "diff", "log", "show"];

    /// One plain read-only shell command: no ; | & > < $ ` ( ) or line breaks.
    public static bool ReadOnlyBash(string? command)
    {
        if (string.IsNullOrWhiteSpace(command) || command.Length > 200) return false;
        if (command.IndexOfAny([';', '|', '&', '>', '<', '$', '`', '(', ')', '\n', '\r', '\\', '{', '}']) >= 0) return false;
        var words = command.Trim().Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (words.Length == 0) return false;
        var first = words[0];
        if (ReadOnlyCommands.Contains(first)) return true;
        if (first == "git" && words.Length >= 2)
        {
            if (ReadOnlyGit.Contains(words[1])) return !words.Any(w => w.StartsWith("--output") || w == "-o");
            if (words[1] == "branch") return words.Skip(2).All(w => w is "-a" or "-v" or "-vv" or "--list" or "-r" or "--show-current");
        }
        return false;
    }

    static string? Str(JsonElement e, string k) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    static bool YesNoLabel(string label)
    {
        var l = label.Trim().TrimStart('❯', '>', ' ').ToLowerInvariant();
        return l.StartsWith("yes") || l.StartsWith("no") || l.Contains("always") || l.Contains("don't ask again") || l.StartsWith("allow");
    }

    public static PromptClass Classify(JsonElement s)
    {
        if (Str(s, "status") != "waiting") return PromptClass.NotWaiting;
        s.TryGetProperty("pending", out var p);
        var tool = Str(p, "tool");
        if (Str(s, "waitingFor") == "input needed" || tool == "AskUserQuestion" || Str(p, "question") is not null
            || (p.ValueKind == JsonValueKind.Object && p.TryGetProperty("options", out _)))
            return PromptClass.Question;
        if (Str(s, "waitingFor") is not ("permission prompt" or null) || tool is null) return PromptClass.Question;
        if (p.TryGetProperty("choices", out var ch) && ch.ValueKind == JsonValueKind.Array)
        {
            var labels = ch.EnumerateArray().Select(c => Str(c, "label") ?? "").ToList();
            if (labels.Count > 3 || labels.Any(l => !YesNoLabel(l))) return PromptClass.Risky;
        }
        if (SafeTools.Contains(tool)) return PromptClass.Safe;
        if (tool == "Bash" && ReadOnlyBash(Str(p, "preview"))) return PromptClass.Safe;
        return PromptClass.Risky;
    }

    public static string Category(PromptClass c) => c switch
    {
        PromptClass.Safe => "cwbr.claude",
        PromptClass.Risky => "cwbr.claudeRisky",
        _ => "cwbr.claudeOpen",
    };

    /// Null = this answer may come from a lock-screen action; else why not.
    public static string? PushAnswerAllowed(JsonElement session, string choice)
    {
        var c = Classify(session);
        if (c == PromptClass.NotWaiting) return "that session is not waiting any more";
        return choice switch
        {
            "yes" when c == PromptClass.Safe => null,
            "yes" => "this prompt needs the app (not a plain low-risk yes/no)",
            "no" when c is PromptClass.Safe or PromptClass.Risky => null,
            "no" => "this is a question; answer it in the app",
            _ => "only Yes or No can be answered from a notification",
        };
    }

    public static long? StatusAt(JsonElement s) =>
        s.TryGetProperty("statusUpdatedAt", out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out var n) ? n : null;

    /// The push for a session that just started waiting.
    public static Alert AlertFor(JsonElement s)
    {
        var c = Classify(s);
        s.TryGetProperty("pending", out var p);
        string name = Str(s, "name") is { Length: > 0 } n ? n : "a session";
        string body;
        if (c == PromptClass.Question)
            body = Str(p, "question") ?? "Input needed";
        else
        {
            var tool = Str(p, "tool") ?? "a tool";
            var preview = Str(p, "preview");
            body = preview is { Length: > 0 } ? $"{tool}: {preview}" : $"wants to use {tool}";
        }
        if (body.Length > 240) body = body[..239] + "…";
        string rf = Str(s, "ref") ?? "";
        var extra = new JsonObject { ["session"] = rf, ["sessionName"] = name };
        if (StatusAt(s) is { } at) extra["statusAt"] = at;
        return new Alert("claude", "Claude needs you", body, Collapse: "claude." + rf, Subtitle: name,
            Category: Category(c), Extra: extra);
    }
}

/// Polls the session list and posts one alert per new wait. The first list
/// after start only primes it, so a host restart does not repeat old alerts.
sealed class ClaudeWatcher
{
    readonly HashSet<string> _seen = new();
    bool _primed;

    /// Alerts for waits not seen before.
    public List<Alert> Update(JsonElement claudeList)
    {
        var alerts = new List<Alert>();
        var live = new HashSet<string>();
        if (claudeList.ValueKind != JsonValueKind.Array) return alerts;
        foreach (var s in claudeList.EnumerateArray())
        {
            if (ClaudePrompts.Classify(s) == PromptClass.NotWaiting) continue;
            var key = (s.TryGetProperty("ref", out var r) ? r.GetString() : "") + "@" + ClaudePrompts.StatusAt(s);
            live.Add(key);
            if (_seen.Add(key) && _primed) alerts.Add(ClaudePrompts.AlertFor(s));
        }
        _seen.IntersectWith(live);
        _primed = true;
        return alerts;
    }
}
