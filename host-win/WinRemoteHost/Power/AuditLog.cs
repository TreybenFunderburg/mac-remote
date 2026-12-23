using System.IO;
using System.Text.Json;

namespace WinRemote.Power;

/// One JSON line per finished action in <dir>\YYYY-MM.jsonl
/// (%LOCALAPPDATA%\WinRemoteHost\audit by default). Secret params (typed text,
/// prompts, clipboard) are written as their length only. No network sink.
sealed class AuditLog
{
    readonly string _dir;
    readonly object _lock = new();
    readonly Func<DateTime> _now;
    // Readable on disk ("<5 chars>", not "\u003C5 chars\u003E"); it never leaves the PC.
    static readonly JsonSerializerOptions Json = new() { Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public AuditLog(string dir, Func<DateTime>? now = null)
    {
        _dir = dir;
        _now = now ?? (() => DateTime.UtcNow);
    }

    public static string DefaultDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "audit");

    public string FileFor(DateTime t) => Path.Combine(_dir, $"{t:yyyy-MM}.jsonl");

    public void Write(string who, string id, string action, IReadOnlyDictionary<string, object?> parameters,
        ActionDef? def, string state, string? error, long ms)
    {
        var redacted = new Dictionary<string, object?>();
        foreach (var (k, v) in parameters)
        {
            var p = def?.Params.FirstOrDefault(x => x.Name == k);
            redacted[k] = p is { Secret: true } && v is string s ? $"<{s.Length} chars>" : v;
        }
        var now = _now();
        var line = JsonSerializer.Serialize(new
        {
            ts = now.ToString("O"), who, id, action, @params = redacted, state, error, ms,
        }, Json);
        lock (_lock)
        {
            Directory.CreateDirectory(_dir);
            File.AppendAllText(FileFor(now), line + "\n");
        }
    }

    /// The last n lines across this month and last month.
    public List<JsonElement> Tail(int n)
    {
        var now = _now();
        var lines = new List<string>();
        lock (_lock)
        {
            foreach (var f in new[] { FileFor(now.AddMonths(-1)), FileFor(now) })
                if (File.Exists(f)) lines.AddRange(File.ReadAllLines(f));
        }
        return lines.TakeLast(n).Select(l => { try { return JsonDocument.Parse(l).RootElement.Clone(); } catch { return default; } })
                    .Where(e => e.ValueKind == JsonValueKind.Object).ToList();
    }
}
