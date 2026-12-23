using System.Net.Http;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace WinRemote.Away;

/// Something worth telling the phone about. Kind is one of the push kinds
/// (README-away.md): claude, pcOffline, pcBack, hostDown, disk, account,
/// health, work, update, test.
sealed record Alert(string Kind, string Title, string Body, bool Urgent = false, string? Collapse = null,
    string? Subtitle = null, string Category = "cwbr.info", JsonObject? Extra = null);

/// Push settings from the phone (0x72), kept in away-settings.json.
sealed class AwaySettings
{
    public sealed class Quiet
    {
        [JsonPropertyName("on")] public bool On { get; set; }
        [JsonPropertyName("start")] public string Start { get; set; } = "22:00";
        [JsonPropertyName("end")] public string End { get; set; } = "07:00";
    }

    [JsonPropertyName("quietHours")] public Quiet QuietHours { get; set; } = new();
    [JsonPropertyName("urgentInQuiet")] public bool UrgentInQuiet { get; set; } = true;
    [JsonPropertyName("kinds")] public Dictionary<string, bool> Kinds { get; set; } = DefaultKinds();
    [JsonPropertyName("tz")] public string Tz { get; set; } = "";
    /// Send the APNs key to the Mac watchdog (so it can push "PC offline").
    /// Off until Trey says yes; set only in the PC's settings file, never by the phone.
    [JsonPropertyName("syncApnsToMac")] public bool SyncApnsToMac { get; set; }

    public static readonly string[] KindGroups = ["claude", "pc", "disk", "account", "health", "work"];
    static Dictionary<string, bool> DefaultKinds() => KindGroups.ToDictionary(k => k, _ => true);

    /// The settings group an alert kind belongs to; null = always sent (a test).
    public static string? Group(string kind) => kind switch
    {
        "claude" => "claude",
        "pcOffline" or "pcBack" or "hostDown" or "update" or "pc" => "pc",
        "disk" => "disk",
        "account" => "account",
        "health" => "health",
        "test" => null,
        _ => "work",
    };

    static bool ValidTime(string s) => s.Length == 5 && TimeOnly.TryParseExact(s, "HH:mm", out _);

    /// Parsed and checked settings from the phone, or null + why.
    public static AwaySettings? FromPhone(byte[] json, out string? error)
    {
        error = null;
        AwaySettings? s;
        try { s = JsonSerializer.Deserialize<AwaySettings>(json); }
        catch (JsonException) { error = "settings are not valid JSON"; return null; }
        if (s is null) { error = "no settings"; return null; }
        s.SyncApnsToMac = false;   // the phone can't turn this on; AwayHub keeps the PC's value
        if (!ValidTime(s.QuietHours.Start) || !ValidTime(s.QuietHours.End)) { error = "quiet hours must be HH:mm"; return null; }
        if (s.Tz.Length > 64 || s.Tz.Any(c => !(char.IsAsciiLetterOrDigit(c) || c is '/' or '_' or '-' or '+'))) { error = "bad time zone"; return null; }
        var kinds = DefaultKinds();
        foreach (var (k, v) in s.Kinds ?? []) if (kinds.ContainsKey(k)) kinds[k] = v;
        s.Kinds = kinds;
        return s;
    }

    TimeZoneInfo Zone()
    {
        if (Tz.Length > 0)
            try { return TimeZoneInfo.FindSystemTimeZoneById(Tz); }
            catch (Exception e) when (e is TimeZoneNotFoundException or InvalidTimeZoneException) { }
        return TimeZoneInfo.Local;
    }

    public bool InQuiet(DateTimeOffset nowUtc)
    {
        if (!QuietHours.On) return false;
        var local = TimeOnly.FromDateTime(TimeZoneInfo.ConvertTime(nowUtc, Zone()).DateTime);
        var a = TimeOnly.ParseExact(QuietHours.Start, "HH:mm");
        var b = TimeOnly.ParseExact(QuietHours.End, "HH:mm");
        if (a == b) return false;
        return a < b ? local >= a && local < b : local >= a || local < b;   // over midnight
    }

    /// Whether to push this alert now, and how loud.
    public (bool send, string level, bool sound) Delivery(Alert a, DateTimeOffset nowUtc)
    {
        var g = Group(a.Kind);
        if (g is not null && Kinds.TryGetValue(g, out var on) && !on) return (false, "passive", false);
        string level = a.Urgent || a.Kind == "claude" ? "time-sensitive" : "active";
        if (InQuiet(nowUtc) && !(a.Urgent && UrgentInQuiet)) return (true, "passive", false);
        return (true, level, true);
    }

    public static string DefaultPath =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "away-settings.json");

    public static AwaySettings Load(string path)
    {
        try { if (File.Exists(path)) return FromPhone(File.ReadAllBytes(path), out _) ?? new(); }
        catch (IOException) { }
        return new();
    }

    public void Save(string path) => AtomicFile.Write(path, JsonSerializer.SerializeToUtf8Bytes(this));
}

static class AtomicFile
{
    public static void Write(string path, byte[] bytes)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var tmp = path + ".tmp";
        File.WriteAllBytes(tmp, bytes);
        File.Move(tmp, path, overwrite: true);
    }
}

/// The phones that registered for pushes (0x70), in push-devices.json.
sealed class PushRegistry
{
    readonly string _path;
    readonly object _lock = new();
    List<PushDevice> _devices = [];
    /// The newest phones are kept when more than this many registered (old tokens die quietly).
    public const int Keep = 20;

    public PushRegistry(string path)
    {
        _path = path;
        try { if (File.Exists(path)) _devices = JsonSerializer.Deserialize<List<PushDevice>>(File.ReadAllBytes(path)) ?? []; }
        catch (Exception e) when (e is IOException or JsonException) { _devices = []; }
        _devices = _devices.Where(d => Check(d) is null).ToList();
    }

    public static string DefaultPath =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "push-devices.json");

    public List<PushDevice> All { get { lock (_lock) return [.. _devices]; } }

    public static string? Check(PushDevice d)
    {
        if (d.Token.Length is < 64 or > 200 || d.Token.Length % 2 != 0 || !d.Token.All(Uri.IsHexDigit)) return "token must be hex";
        if (d.Env is not ("production" or "sandbox")) return "env must be production or sandbox";
        if (d.Topic.Length is < 3 or > 155 || !d.Topic.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '-') || !d.Topic.Contains('.')) return "bad topic";
        if (d.TeamId.Length != 10 || !d.TeamId.All(char.IsAsciiLetterOrDigit)) return "bad team id";
        if (d.Device is not ("iPhone" or "iPad")) return "device must be iPhone or iPad";
        return null;
    }

    /// Parses 0x70. Null + error when it is not acceptable.
    public static PushDevice? FromPhone(byte[] json, long nowMs, out string? error)
    {
        error = null;
        try
        {
            var o = JsonNode.Parse(json) as JsonObject;
            string S(string k) => o?[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
            var d = new PushDevice(S("token").ToLowerInvariant(), S("env"), S("topic"), S("teamId").ToUpperInvariant(), S("device"), nowMs);
            error = Check(d);
            return error is null ? d : null;
        }
        catch (JsonException) { error = "not JSON"; return null; }
    }

    /// True if this changed the list.
    public bool Register(PushDevice d)
    {
        lock (_lock)
        {
            var old = _devices.FirstOrDefault(x => x.Token == d.Token);
            if (old is not null && old with { RegisteredAt = d.RegisteredAt } == d) return false;
            _devices.RemoveAll(x => x.Token == d.Token);
            _devices.Add(d);
            if (_devices.Count > Keep) _devices = _devices.OrderByDescending(x => x.RegisteredAt).Take(Keep).ToList();
            Save();
            return true;
        }
    }

    public void Remove(string token)
    {
        lock (_lock) { if (_devices.RemoveAll(x => x.Token == token) > 0) Save(); }
    }

    void Save()
    {
        try { AtomicFile.Write(_path, JsonSerializer.SerializeToUtf8Bytes(_devices)); }
        catch (IOException) { }
    }
}

/// Sends alerts: to every registered phone through APNs, and to connected
/// phones as 0x75. Applies the phone's settings (kinds, quiet hours) and
/// skips repeats of the same alert within 10 minutes.
sealed class AlertCenter : IDisposable
{
    public interface ISender
    {
        Task<ApnsClient.Result> SendAsync(ApnsKey key, PushDevice d, PushMessage m, CancellationToken ct);
    }

    sealed class ApnsSender(ApnsClient c) : ISender
    {
        public Task<ApnsClient.Result> SendAsync(ApnsKey key, PushDevice d, PushMessage m, CancellationToken ct) => c.SendAsync(key, d, m, ct);
    }

    readonly PushRegistry _devices;
    readonly Func<ApnsKey?> _key;
    readonly ISender _sender;
    readonly Func<AwaySettings> _settings;
    readonly Func<DateTimeOffset> _now;
    readonly Action<string> _log;
    readonly Dictionary<string, (DateTimeOffset at, string text)> _recent = new();
    readonly Queue<DateTimeOffset> _sentTimes = new();
    readonly object _lock = new();
    readonly IDisposable? _ownedClient;

    public static readonly TimeSpan RepeatWindow = TimeSpan.FromMinutes(10);
    /// At most this many pushes an hour (a flapping check must not flood the phone).
    public const int PerHour = 40;

    /// Connected phones get every alert (toast), sent or not.
    public event Action<Alert>? Local;
    public long? LastSentAt { get; private set; }
    public string? LastError { get; private set; }
    public List<(Alert alert, string level, int sent)> History { get; } = [];

    public AlertCenter(PushRegistry devices, Func<ApnsKey?> key, Func<AwaySettings> settings, Action<string> log,
        ISender? sender = null, Func<DateTimeOffset>? now = null)
    {
        _devices = devices; _key = key; _settings = settings; _log = log;
        _now = now ?? (() => DateTimeOffset.UtcNow);
        if (sender is null)
        {
            var c = new ApnsClient(now: _now);
            _ownedClient = c;
            sender = new ApnsSender(c);
        }
        _sender = sender;
    }

    /// Posts an alert; returns how many phones APNs accepted it for.
    public async Task<int> Post(Alert a)
    {
        var now = _now();
        string collapse = a.Collapse ?? a.Kind;
        lock (_lock)
        {
            string text = a.Title + "\n" + a.Subtitle + "\n" + a.Body;
            if (a.Kind != "test" && _recent.TryGetValue(collapse, out var r) && r.text == text && now - r.at < RepeatWindow) return 0;
            _recent[collapse] = (now, text);
            foreach (var stale in _recent.Where(kv => now - kv.Value.at > TimeSpan.FromHours(6)).Select(kv => kv.Key).ToList()) _recent.Remove(stale);
        }
        try { Local?.Invoke(a); } catch (Exception e) { _log($"away: local alert failed: {e.Message}"); }

        var (send, level, sound) = _settings().Delivery(a, now);
        if (!send) { Record(a, "off", 0); return 0; }
        var devices = _devices.All;
        if (devices.Count == 0) { Record(a, level, 0); return 0; }
        var key = _key();
        if (key is null) { LastError = "no APNs key"; Record(a, level, 0); return 0; }
        lock (_lock)
        {
            while (_sentTimes.Count > 0 && now - _sentTimes.Peek() > TimeSpan.FromHours(1)) _sentTimes.Dequeue();
            if (_sentTimes.Count >= PerHour && a.Kind != "test")
            {
                _log($"away: push skipped ({PerHour} an hour already): {a.Kind}");
                Record(a, "throttled", 0);
                return 0;
            }
            _sentTimes.Enqueue(now);
        }
        var msg = new PushMessage(a.Title, a.Subtitle, a.Body, a.Category, a.Kind, level, sound,
            CollapseId(collapse), a.Extra);
        int ok = 0;
        foreach (var d in devices)
        {
            try
            {
                var r = await _sender.SendAsync(key, d, msg, CancellationToken.None);
                if (r.Status == 200) { ok++; continue; }
                LastError = $"APNs {r.Status} {r.Reason}";
                _log($"away: APNs refused a push to a {d.Device} ({r.Status} {r.Reason})");
                if (r.DropToken) { _devices.Remove(d.Token); _log($"away: removed a {d.Device}'s old push token"); }
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException)
            {
                LastError = "APNs unreachable: " + e.Message;
                _log($"away: APNs unreachable: {e.Message}");
            }
        }
        if (ok > 0) { LastSentAt = now.ToUnixTimeMilliseconds(); LastError = null; }
        Record(a, level, ok);
        _log($"away: pushed {a.Kind} ({level}) to {ok} of {devices.Count} phones");
        return ok;
    }

    static string CollapseId(string c) => c.Length <= 64 ? c : c[..64];

    void Record(Alert a, string level, int sent)
    {
        lock (History)
        {
            History.Add((a, level, sent));
            if (History.Count > 50) History.RemoveAt(0);
        }
    }

    public void Dispose() => _ownedClient?.Dispose();
}

/// Alerts from other tools: JSON files dropped into
/// %LOCALAPPDATA%\WinRemoteHost\alerts\inbox\ (README-away.md).
static class AlertInbox
{
    public static string DefaultDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "alerts", "inbox");

    static readonly HashSet<string> Kinds = ["work", "account", "disk", "health", "pc"];

    public static Alert? Parse(byte[] json, out string? error)
    {
        error = null;
        try
        {
            if (JsonNode.Parse(json) is not JsonObject o) { error = "not an object"; return null; }
            string? S(string k) => o[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
            var kind = S("kind") ?? "work";
            var title = S("title") ?? "";
            var body = S("body") ?? "";
            if (!Kinds.Contains(kind)) { error = "kind must be work, account, disk, health or pc"; return null; }
            if (title.Length is < 1 or > 80) { error = "title must be 1-80 characters"; return null; }
            if (body.Length > 300) { error = "body must be at most 300 characters"; return null; }
            if ((title + body).Any(c => char.IsControl(c) && c != '\n')) { error = "no control characters"; return null; }
            var collapse = S("collapse");
            if (collapse is not null && (collapse.Length > 40 || !collapse.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '-' or '_')))
            { error = "bad collapse"; return null; }
            bool urgent = o["urgent"] is JsonValue u && u.TryGetValue<bool>(out var b) && b;
            return new Alert(kind, title, body, urgent, collapse is null ? null : "tool." + collapse);
        }
        catch (JsonException) { error = "not JSON"; return null; }
    }

    /// Reads and deletes every *.json in `dir`. Bad files are deleted too (logged).
    public static List<Alert> Drain(string dir, Action<string> log)
    {
        var list = new List<Alert>();
        if (!Directory.Exists(dir)) return list;
        foreach (var f in new DirectoryInfo(dir).GetFiles("*.json").OrderBy(f => f.LastWriteTimeUtc).Take(50))
        {
            try
            {
                if ((f.Attributes & FileAttributes.ReparsePoint) == 0 && f.Length <= 4096)
                {
                    var a = Parse(File.ReadAllBytes(f.FullName), out var err);
                    if (a is not null) list.Add(a);
                    else log($"away: inbox file {f.Name} refused: {err}");
                }
                else log($"away: inbox file {f.Name} refused (a link or over 4 KB)");
                f.Delete();
            }
            catch (IOException) { }   // still being written: next round
            catch (UnauthorizedAccessException) { }
        }
        return list;
    }
}
