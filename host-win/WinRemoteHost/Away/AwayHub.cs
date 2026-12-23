using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using WinRemote.Power;

namespace WinRemote.Away;

/// Away-ready, the user's host side (README-away.md): push registration and
/// settings (0x70-0x72), the away snapshot (0x74), alerts (pushes and 0x75),
/// the health monitor, the Claude watcher, the before-trip checklist, the
/// alert inbox, the Mac watchdog sync and the service operations.
sealed class AwayHub : IDisposable
{
    public sealed record Options(
        string ApnsDir, string SettingsPath, string DevicesPath, string InboxDir, int HostPort,
        string? UpdateStatusPath = null, bool StartLoops = true)
    {
        public static Options Default(int port) => new(ApnsKey.DefaultDir, AwaySettings.DefaultPath, PushRegistry.DefaultPath,
            AlertInbox.DefaultDir, port,
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "update", "status.json"));
    }

    static readonly JsonSerializerOptions Wire = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull };

    readonly PowerConfig _cfg;
    readonly Options _opt;
    readonly Action<string> _log;
    readonly Func<WslHelper?> _helper;
    readonly AccountsBridge? _accounts;
    readonly byte[] _wakeKey;
    readonly Func<DateTimeOffset> _now;
    readonly object _lock = new();
    readonly Dictionary<IPowerClient, string?> _subs = new();
    readonly CancellationTokenSource _cts = new();
    readonly HealthMonitor _health;
    readonly ClaudeWatcher _claude = new();
    AwaySettings _settings;
    ApnsKey? _key;
    string? _keyProblem = "not checked yet";
    JsonNode? _accountsSnap;
    List<ChecklistItem> _checklist = [];
    JsonObject? _watchdog;
    long? _watchdogSyncAt;
    string? _lastSyncHash;
    JsonObject? _update;
    bool? _updateService;
    int? _sessions, _waiting;
    long? _linuxFree;
    // Slow checklist facts (PowerShell, powercfg), refreshed every 10 minutes.
    (AwayOps.PowerState? power, bool? rdpTsOnly, long at) _slow;

    /// The Mac watchdog's key (README-away.md): HKDF-SHA256(pairing key, no
    /// salt, info "cwb-wake", 32 bytes); never the Face ID confirm key.
    public static byte[] WakeKey(byte[] pairingKey) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256, pairingKey, 32, salt: [], info: Encoding.ASCII.GetBytes("cwb-wake"));

    public PushRegistry Devices { get; }
    public AlertCenter Alerts { get; }
    /// Sends to every connected phone (the server sets it).
    public Action<MessageType, byte[]>? Broadcast { get; set; }
    /// For tests: replace what the checks read.
    public Func<HealthInputs>? HealthOverride { get; init; }
    public Func<ChecklistInputs, ChecklistInputs>? ChecklistOverride { get; init; }
    public Func<object, Task<JsonObject>> ServiceCall { get; init; }

    public AwayHub(PowerConfig cfg, Func<WslHelper?> helper, AccountsBridge? accounts, byte[] pairingKey, Options opt,
        Action<string> log, AlertCenter.ISender? sender = null, Func<DateTimeOffset>? now = null)
    {
        _cfg = cfg; _opt = opt; _log = log; _helper = helper; _accounts = accounts;
        _now = now ?? (() => DateTimeOffset.UtcNow);
        _wakeKey = WakeKey(pairingKey);
        _settings = AwaySettings.Load(opt.SettingsPath);
        _health = new HealthMonitor(cfg.DiskFloorGiB);
        Devices = new PushRegistry(opt.DevicesPath);
        Alerts = new AlertCenter(Devices, () => _key, () => _settings, log, sender, _now);
        Alerts.Local += a => Broadcast?.Invoke(MessageType.AwayAlert,
            JsonSerializer.SerializeToUtf8Bytes(new { kind = a.Kind, title = a.Title, body = a.Subtitle is null ? a.Body : $"{a.Subtitle}: {a.Body}", at = _now().ToUnixTimeMilliseconds() }));
        var ops = new SvcOpsClient();
        ServiceCall = req => ops.CallAsync(req);
        ReloadKey();
        if (accounts is not null)
            accounts.Outgoing += OnAccounts;
        if (opt.StartLoops)
        {
            _ = Loop("health", TimeSpan.FromSeconds(60), RunHealth, TimeSpan.FromSeconds(20));
            _ = Loop("claude", TimeSpan.FromSeconds(5), PollClaude, TimeSpan.FromSeconds(10));
            _ = Loop("inbox", TimeSpan.FromSeconds(5), DrainInbox, TimeSpan.FromSeconds(5));
            _ = Loop("key", TimeSpan.FromSeconds(60), () => { ReloadKey(); return Task.CompletedTask; }, TimeSpan.FromSeconds(60));
            _ = Loop("checklist", TimeSpan.FromSeconds(60), RefreshChecklist, TimeSpan.FromSeconds(30));
            _ = Loop("macsync", TimeSpan.FromMinutes(5), MacSync, TimeSpan.FromSeconds(45));
            _ = Loop("push", TimeSpan.FromSeconds(2), PushSnapshots, TimeSpan.FromSeconds(2));
        }
        log($"away: ready ({(_key is null ? "no push key: " + _keyProblem : "push key " + _key.KeyId)}, {Devices.All.Count} phones registered)");
    }

    async Task Loop(string name, TimeSpan every, Func<Task> body, TimeSpan first)
    {
        try { await Task.Delay(first, _cts.Token); } catch (OperationCanceledException) { return; }
        while (!_cts.IsCancellationRequested)
        {
            try { await body(); }
            catch (Exception e) { _log($"away: {name} failed: {e.GetType().Name}: {e.Message}"); }
            try { await Task.Delay(every, _cts.Token); } catch (OperationCanceledException) { return; }
        }
    }

    void ReloadKey()
    {
        var k = ApnsKey.Load(_opt.ApnsDir, out var problem);
        lock (_lock)
        {
            if (k is not null && _key is not null && k.KeyId == _key.KeyId && k.Pem == _key.Pem) { k.Dispose(); return; }
            var old = _key;
            _key = k;
            _keyProblem = k is null ? problem : null;
            if (k is not null) _log($"away: push key {k.KeyId} loaded");
            old?.Dispose();
        }
    }

    // ------------------------------------------------------------ messages

    public void Handle(IPowerClient c, MessageType type, byte[] payload)
    {
        try
        {
            switch (type)
            {
                case MessageType.PushRegister:
                    {
                        var d = PushRegistry.FromPhone(payload, _now().ToUnixTimeMilliseconds(), out var err);
                        if (d is null) { _log($"{c.Who}: push registration refused: {err}"); return; }
                        if (Devices.Register(d))
                        {
                            _log($"{c.Who}: push registered ({d.Device}, {d.Env})");
                            _lastSyncHash = null;   // the Mac needs the new token
                        }
                        SendSnapshot(c, force: true);
                        break;
                    }
                case MessageType.AwaySubscribe:
                    {
                        bool on = false;
                        try { on = JsonNode.Parse(payload)?["on"]?.GetValue<bool>() == true; } catch (Exception e) when (e is JsonException or InvalidOperationException) { }
                        lock (_lock) { if (on) _subs[c] = null; else _subs.Remove(c); }
                        if (on) SendSnapshot(c, force: true);
                        break;
                    }
                case MessageType.AwaySettings:
                    {
                        var s = AwaySettings.FromPhone(payload, out var err);
                        if (s is null) { _log($"{c.Who}: away settings refused: {err}"); return; }
                        s.SyncApnsToMac = _settings.SyncApnsToMac;
                        _settings = s;
                        try { s.Save(_opt.SettingsPath); } catch (IOException e) { _log($"away: settings not saved: {e.Message}"); }
                        _lastSyncHash = null;
                        _log($"{c.Who}: away settings saved (quiet {(s.QuietHours.On ? s.QuietHours.Start + "-" + s.QuietHours.End : "off")})");
                        SendSnapshot(c, force: true);
                        break;
                    }
            }
        }
        catch (Exception e) { _log($"{c.Who}: {type} refused: {e.GetType().Name}: {e.Message}"); }
    }

    public void Detach(IPowerClient c) { lock (_lock) _subs.Remove(c); }

    void SendSnapshot(IPowerClient c, bool force)
    {
        var json = SnapshotJson();
        lock (_lock)
        {
            if (!force && _subs.TryGetValue(c, out var last) && last == json) return;
            if (_subs.ContainsKey(c)) _subs[c] = json;
        }
        c.Send(MessageType.AwaySnapshot, Encoding.UTF8.GetBytes(json));
    }

    Task PushSnapshots()
    {
        List<IPowerClient> subs;
        lock (_lock) subs = _subs.Keys.ToList();
        foreach (var c in subs) SendSnapshot(c, force: false);
        return Task.CompletedTask;
    }

    public string SnapshotJson()
    {
        var o = new JsonObject
        {
            ["health"] = new JsonObject
            {
                ["checkedAt"] = _health.CheckedAt,
                ["worst"] = _health.Worst,
                ["items"] = new JsonArray(_health.Items.Select(i => (JsonNode)JsonSerializer.SerializeToNode(i, Wire)!).ToArray()),
            },
            ["checklist"] = new JsonArray(_checklist.Select(i => (JsonNode)i.ToJson()).ToArray()),
            ["push"] = new JsonObject
            {
                ["keyPresent"] = _key is not null,
                ["keyId"] = _key?.KeyId,
                ["keyProblem"] = _keyProblem,
                ["devices"] = Devices.All.Count,
                ["lastSentAt"] = Alerts.LastSentAt,
                ["lastError"] = Alerts.LastError,
            },
            ["settings"] = JsonSerializer.SerializeToNode(_settings),
            ["watchdog"] = new JsonObject
            {
                ["host"] = _watchdog?["ip"]?.DeepClone(),
                ["port"] = _watchdog?["port"]?.DeepClone() ?? 7789,
                ["installed"] = _watchdog?["installed"]?.DeepClone() ?? false,
                ["lastSyncAt"] = _watchdogSyncAt,
                ["keyExpiry"] = _watchdog?["keyExpiry"]?.DeepClone(),
            },
            ["update"] = _update?.DeepClone() ?? new JsonObject { ["available"] = _updateService == true },
        };
        // No "at": the snapshot is sent only when something in it changed.
        return o.ToJsonString();
    }

    // ------------------------------------------------------------ loops

    void OnAccounts(MessageType type, byte[] payload)
    {
        try
        {
            if (type == MessageType.AccountsSnapshot) { _accountsSnap = JsonNode.Parse(payload); return; }
            if (type != MessageType.AccountsAlert) return;
            var o = JsonNode.Parse(payload) as JsonObject;
            var kind = o?["kind"]?.GetValue<string>();
            var msg = o?["message"]?.GetValue<string>() ?? "";
            string? title = kind switch
            {
                "switchDone" => "Account switched",
                "maxed" => "Account maxed out",
                "noTarget" => "No account left to switch to",
                "switchStarted" => null,   // the done alert follows
                _ => null,
            };
            if (title is not null) _ = Alerts.Post(new Alert("account", title, msg, Urgent: kind == "noTarget", Collapse: "account." + kind));
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { }
    }

    async Task PollClaude()
    {
        var h = _helper();
        if (h is null || h.State != "up") return;
        var r = await h.CallAsync("sessions.list");
        if (!r.TryGetProperty("claude", out var list)) return;
        _sessions = list.GetArrayLength();
        _waiting = list.EnumerateArray().Count(s => ClaudePrompts.Classify(s) != PromptClass.NotWaiting);
        foreach (var a in _claude.Update(list)) await Alerts.Post(a);
    }

    async Task DrainInbox()
    {
        foreach (var a in AlertInbox.Drain(_opt.InboxDir, _log)) await Alerts.Post(a);
    }

    HealthInputs GatherHealth()
    {
        var h = _helper();
        var (found, backend, online, _) = WindowsProbes.Tailscale();
        var (used, total) = WindowsProbes.Ram();
        long? age = _watchdogSyncAt is { } at ? (_now().ToUnixTimeMilliseconds() - at) / 1000 : null;
        return new HealthInputs(Environment.TickCount64 / 1000, WindowsProbes.Drives(_cfg.Drives), _linuxFree,
            h?.State ?? "off", found ? backend ?? "unknown" : null, online, used, total, h is null ? null : _sessions, _waiting,
            age, _cfg.MacHost.Length > 0);
    }

    public async Task RunHealth()
    {
        var h = _helper();
        if (h is not null && h.State == "up")
        {
            try
            {
                var st = await h.CallAsync("stats");
                if (st.TryGetProperty("rootFreeBytes", out var rf) && rf.TryGetInt64(out var lf)) _linuxFree = lf;
            }
            catch (HelperException) { }
        }
        var inputs = HealthOverride?.Invoke() ?? GatherHealth();
        foreach (var a in _health.Check(inputs, _now())) await Alerts.Post(a);
    }

    /// One push per finished update (applied or rolled back), also after the
    /// host itself was replaced: the last one told is kept next to the settings.
    async Task UpdateNews(DateTimeOffset now)
    {
        if (_update?["last"] is not JsonObject last) return;
        long at = last["at"]?.GetValue<long>() ?? 0;
        string result = last["result"]?.GetValue<string>() ?? "";
        if (result is not ("applied" or "rolledBack") || at == 0) return;
        var seenPath = Path.Combine(Path.GetDirectoryName(_opt.SettingsPath)!, "update-told.txt");
        long told = 0;
        try { long.TryParse(File.ReadAllText(seenPath).Trim(), out told); } catch (IOException) { }
        if (at <= told) return;
        try { AtomicFile.Write(seenPath, System.Text.Encoding.ASCII.GetBytes(at.ToString())); } catch (IOException) { return; }
        if (told == 0 && now.ToUnixTimeMilliseconds() - at > 3_600_000) return;   // first run: old news
        string version = last["version"]?.GetValue<string>() ?? "?";
        await Alerts.Post(result == "applied"
            ? new Alert("update", "PC remote updated", $"Version {version} is installed and running.", Collapse: "update")
            : new Alert("update", "PC remote update undone", $"Version {version} did not start, so the previous version is back.", Urgent: true, Collapse: "update"));
    }

    public async Task RefreshChecklist()
    {
        var now = _now();
        // Service status (update support).
        try
        {
            var s = await ServiceCall(new { op = "status" });
            _updateService = true;
            if (s["result"]?["update"] is JsonObject u) { u["available"] = true; _update = u; }
        }
        catch (InvalidOperationException) { _updateService = null; _update = null; }
        await UpdateNews(now);
        var adapter = WindowsProbes.WiredAdapter();
        if (now.ToUnixTimeMilliseconds() - _slow.at > 10 * 60_000 || _slow.at == 0)
            _slow = (WindowsProbes.PowerSettings(adapter?.name), WindowsProbes.RdpTailscaleOnly(), now.ToUnixTimeMilliseconds());
        var (wuUntil, reboot) = WindowsProbes.WindowsUpdate();
        var (tsFound, backend, _, pcExpiry) = WindowsProbes.Tailscale();
        var (rdpOn, nla) = WindowsProbes.Rdp();
        var (maker, model) = WindowsProbes.Board();
        var disks = WindowsProbes.Drives(_cfg.Drives).Select(d => (d.drive, d.free)).ToList();
        disks.Add(("Linux", _linuxFree));
        long? age = _watchdogSyncAt is { } at ? (now.ToUnixTimeMilliseconds() - at) / 1000 : null;
        var x = new ChecklistInputs(now, wuUntil, reboot, tsFound, backend, pcExpiry,
            _watchdog is not null, _watchdog?["keyExpiry"]?.GetValue<string>(),
            rdpOn, nla, _slow.rdpTsOnly, _slow.power, _accountsSnap ?? (_accounts?.LastSnapshot is { } snap ? JsonNode.Parse(snap) : null),
            _accounts is not null, disks, _cfg.DiskFloorGiB, _key is not null, _keyProblem, Devices.All.Count,
            _cfg.MacHost.Length > 0, _watchdog?["installed"]?.GetValue<bool>() == true, age, _updateService, maker, model);
        if (ChecklistOverride is not null) x = ChecklistOverride(x);
        _checklist = Checklist.Build(x);
    }

    /// The Mac watchdog's copy: device tokens, the push key (only with
    /// syncApnsToMac, off by default), how to reach and
    /// wake the PC, the wake key and the settings (README-away.md).
    public JsonObject? SyncDocument()
    {
        var devices = Devices.All;
        var adapter = WindowsProbes.WiredAdapter();
        var doc = new JsonObject
        {
            ["v"] = 1,
            ["teamId"] = devices.FirstOrDefault()?.TeamId,
            ["devices"] = new JsonArray(devices.Select(d => (JsonNode)new JsonObject { ["token"] = d.Token, ["env"] = d.Env, ["topic"] = d.Topic }).ToArray()),
            // The push key goes to the Mac only when the PC's settings allow it.
            ["apns"] = _key is null || !_settings.SyncApnsToMac ? null : new JsonObject { ["keyId"] = _key.KeyId, ["p8"] = _key.Pem },
            ["pc"] = new JsonObject
            {
                ["tailscaleIp"] = WindowsProbes.TailscaleIp(),
                ["hostPort"] = _opt.HostPort,
                ["wolMac"] = adapter?.mac,
                ["broadcast"] = adapter?.broadcast,
            },
            ["wakeKey"] = Convert.ToHexStringLower(_wakeKey),
            ["settings"] = JsonSerializer.SerializeToNode(_settings),
        };
        return doc;
    }

    async Task MacSync()
    {
        var h = _helper();
        if (_cfg.MacHost.Length == 0 || h is null || h.State != "up") return;
        var doc = SyncDocument()!;
        var hash = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(doc.ToJsonString())));
        bool due = _watchdogSyncAt is null || _now().ToUnixTimeMilliseconds() - _watchdogSyncAt > 10 * 60_000;
        if (hash == _lastSyncHash && !due) return;
        var r = await h.CallAsync("away.macsync", new { sync = doc, install = true }, 120_000);
        if (r.TryGetProperty("watchdog", out var w)) _watchdog = JsonNode.Parse(w.GetRawText()) as JsonObject;
        _watchdogSyncAt = _now().ToUnixTimeMilliseconds();
        if (hash != _lastSyncHash) _log($"away: Mac watchdog synced ({Devices.All.Count} phones, push key {(_key is null ? "missing" : "included")})");
        _lastSyncHash = hash;
    }

    // ------------------------------------------------------------ actions

    public async Task<object?> Execute(string action, Func<string, long?> intParam, bool dry)
    {
        switch (action)
        {
            case "push.test":
                {
                    if (_key is null) throw new InvalidOperationException("no push key yet: " + _keyProblem);
                    if (Devices.All.Count == 0) throw new InvalidOperationException("no phone has registered for pushes yet");
                    int n = await Alerts.Post(new Alert("test", "Test from your PC", "Push alerts work. You'll hear from the PC here when something needs you."));
                    if (n == 0) throw new InvalidOperationException("APNs did not accept it: " + (Alerts.LastError ?? "unknown"));
                    return new { sent = n };
                }
            case "health.check":
                await RunHealth();
                await RefreshChecklist();
                return new { worst = _health.Worst };
            case "wu.pause":
                {
                    int days = (int)(intParam("days") ?? AwayOps.MaxPauseDays);
                    if (dry) return new { dryRun = true, would = $"pause Windows Update {days} days" };
                    var r = await ServiceCall(new { op = "wu.pause", days });
                    await RefreshChecklist();
                    return r["result"];
                }
            case "power.fix":
            case "rdp.fix":
            case "update.apply":
                {
                    string op = action switch { "power.fix" => "power.apply", "rdp.fix" => "rdp.enable", _ => "update.apply" };
                    if (dry) return new { dryRun = true, would = op };
                    var r = await ServiceCall(new { op });
                    _slow = default;   // read the settings again
                    await RefreshChecklist();
                    return r["result"];
                }
        }
        throw new InvalidOperationException("action not implemented");
    }

    public void Dispose()
    {
        _cts.Cancel();
        if (_accounts is not null) _accounts.Outgoing -= OnAccounts;
        Alerts.Dispose();
        _key?.Dispose();
    }
}
