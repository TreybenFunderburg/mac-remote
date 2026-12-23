using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace WinRemote.Power;

/// A connection that can use the power tools (a video session or a control channel).
interface IPowerClient
{
    string Who { get; }
    void Send(MessageType type, byte[] payload);
    /// SendInput for this connection (honors --dry-input).
    InputInjector Input { get; }
}

/// The gatekeeper (plan 3.1, 3.2): loads the catalog, checks every
/// parameter, asks for confirmation, checks the Face ID proof, writes the
/// audit log, and runs the action itself or through the WSL helper.
sealed partial class PowerTools : IDisposable
{
    public sealed record Options(bool DryActions, string AuditDir);

    static readonly JsonSerializerOptions Wire = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull };
    const int RememberIds = 200;
    /// How long a needsConfirm nonce stays valid (tests shorten it).
    internal static TimeSpan NonceLifetime = TimeSpan.FromSeconds(90);

    readonly PowerConfig _cfg;
    readonly byte[] _confirmKey;
    readonly Options _opt;
    readonly Action<string> _log;
    readonly AuditLog _audit;
    readonly WslHelper? _helper;
    readonly StatusCollector _status;
    readonly Upright _upright = new();
    readonly SemaphoreSlim _highRisk = new(1, 1);
    readonly object _lock = new();
    // Idempotency: the last update per request id, and who gets later updates.
    readonly Dictionary<string, (IPowerClient owner, byte[] last, bool needsConfirm)> _ids = new();
    readonly LinkedList<string> _idOrder = new();
    readonly Dictionary<string, (byte[] nonce, string action, string paramsKey, DateTime until)> _confirms = new();
    readonly Dictionary<IPowerClient, (bool status, bool sessions, string? lastStatus, string? lastSessions)> _subs = new();
    Dictionary<string, JsonElement> _sessionsByRef = new();
    /// Session ids with a Resume still starting (not registered yet).
    readonly HashSet<string> _resuming = new();
    readonly CancellationTokenSource _cts = new();

    /// Away-ready (push, health, checklist fixes); null = not set up.
    public WinRemote.Away.AwayHub? Away { get; set; }
    public WslHelper? WslHelperOrNull => _helper;
    public PowerConfig Config => _cfg;

    /// Called with the window a focused session lives in, so the video can follow it.
    public Action<IntPtr>? WindowFocused { get; set; }

    public PowerTools(PowerConfig cfg, byte[] pairingKey, Options opt, Action<string> log)
    {
        _cfg = cfg; _opt = opt; _log = log;
        _confirmKey = ConfirmProof.DeriveKey(pairingKey);
        _audit = new AuditLog(opt.AuditDir);
        if (cfg.HelperPath.Length > 0)
        {
            _helper = new WslHelper(cfg.Distro, cfg.HelperPath, cfg.HelperConfig(), log) { RestartInProgress = RestartLogBusy };
            _helper.Start();
        }
        _status = new StatusCollector(cfg, () => _helper, log);
        _ = Task.Run(() => PushLoop(_cts.Token));
        if (opt.DryActions) log("power tools: DRY-RUN for PC, power, WSL and app actions (logged, not run)");
    }

    /// The WSL user's home folder, from the helper (null while WSL is down).
    public async Task<string?> WslHomeAsync()
    {
        if (_cfg.WslHome.Length > 0) return _cfg.WslHome;
        if (_helper is null) return null;
        try
        {
            var r = await _helper.CallAsync("ping", null, 10_000);
            return r.TryGetProperty("home", out var h) && h.GetString() is { } home && home.StartsWith('/') ? home : null;
        }
        catch (HelperException) { return null; }
    }

    public List<string> Features => _helper is null ? ["actions", "status"] : ["actions", "status", "sessions"];

    // ------------------------------------------------------------ connections

    public void Attach(IPowerClient c)
    {
        var actions = Catalog.All.Where(a => a.Needs != "wsl" || _helper is not null).Select(a => a.ToWire());
        var catalog = new
        {
            version = 1,
            actions,
            quickGrid = _cfg.QuickGrid,
            dirs = _cfg.Dirs.Select(d => new { id = d.Id, label = d.Label, path = d.Path }),
            accounts = _cfg.ClaudeRoots.Select(r => new { id = r.Id, label = r.Label, provider = "claude" }),
            apps = _cfg.Apps.Select(a => new { id = a.Id, label = a.Label }),
        };
        c.Send(MessageType.ActionCatalog, JsonSerializer.SerializeToUtf8Bytes(catalog, Wire));
        AttachRoutines(c);
    }

    public void Detach(IPowerClient c)
    {
        lock (_lock) _subs.Remove(c);
        DetachRoutines(c);
    }

    public void Handle(IPowerClient c, MessageType type, byte[] payload)
    {
        // One malformed message must not end the connection (the session's
        // reader would drop it on an unexpected exception).
        try
        {
            switch (type)
            {
                case MessageType.ActionRequest: OnRequest(c, payload); break;
                case MessageType.StatusSubscribe: OnSubscribe(c, payload); break;
                case MessageType.ActionInput: break;   // no interactive actions yet (sign-in comes with accounts)
                case MessageType.RoutineRequest: OnRoutineRequest(c, payload); break;
            }
        }
        catch (Exception e) { _log($"{c.Who}: {type} refused: {e.GetType().Name}: {e.Message}"); }
    }

    void OnSubscribe(IPowerClient c, byte[] payload)
    {
        bool on = false, status = false, sessions = false;
        try
        {
            using var doc = JsonDocument.Parse(payload);
            var r = doc.RootElement;
            on = r.TryGetProperty("on", out var o) && o.ValueKind == JsonValueKind.True;
            if (r.TryGetProperty("sections", out var s) && s.ValueKind == JsonValueKind.Array)
                foreach (var e in s.EnumerateArray())
                {
                    if (e.ValueKind != JsonValueKind.String) continue;
                    if (e.GetString() == "status") status = true;
                    if (e.GetString() == "sessions") sessions = true;
                }
            else status = sessions = true;
        }
        catch (JsonException) { return; }
        lock (_lock)
        {
            if (on) _subs[c] = (status, sessions, null, null);
            else _subs.Remove(c);
        }
        _log($"{c.Who}: status {(on ? $"on ({(status ? "status " : "")}{(sessions ? "sessions" : "")})" : "off")}");
    }

    async Task PushLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try { await Task.Delay(2000, ct); } catch (OperationCanceledException) { return; }
            List<KeyValuePair<IPowerClient, (bool status, bool sessions, string? lastStatus, string? lastSessions)>> subs;
            lock (_lock) subs = _subs.ToList();
            if (subs.Count == 0) continue;
            string? statusJson = null, sessionsJson = null;
            if (subs.Any(s => s.Value.status))
            {
                try { statusJson = JsonSerializer.Serialize(_status.Collect(), Wire); }
                catch (Exception e) { _log($"status failed: {e.Message}"); }
            }
            if (subs.Any(s => s.Value.sessions) && _helper is not null) sessionsJson = await SessionsJson();
            foreach (var (c, s) in subs)
            {
                var (st, se, ls, lse) = s;
                if (st && statusJson is not null && statusJson != ls)
                {
                    c.Send(MessageType.StatusSnapshot, Encoding.UTF8.GetBytes(statusJson));
                    ls = statusJson;
                }
                if (se && sessionsJson is not null && sessionsJson != lse)
                {
                    c.Send(MessageType.SessionList, Encoding.UTF8.GetBytes(sessionsJson));
                    lse = sessionsJson;
                }
                lock (_lock) if (_subs.ContainsKey(c)) _subs[c] = (st, se, ls, lse);
            }
        }
    }

    async Task<string> SessionsJson()
    {
        string state = _helper!.State;
        object claude = Array.Empty<object>(), codex = Array.Empty<object>();
        if (state == "up")
        {
            try
            {
                var r = await RefreshSessions();
                claude = r.GetProperty("claude");
                codex = r.GetProperty("codex");
            }
            catch (HelperException) { }
        }
        // No timestamp: the list is sent only when something in it changed.
        return JsonSerializer.Serialize(new { wsl = state, claude, codex }, Wire);
    }

    async Task<JsonElement> RefreshSessions()
    {
        var r = await _helper!.CallAsync("sessions.list");
        var map = new Dictionary<string, JsonElement>();
        foreach (var s in r.GetProperty("claude").EnumerateArray())
            if (s.TryGetProperty("ref", out var rf) && rf.GetString() is { } key) map[key] = s;
        lock (_lock) _sessionsByRef = map;
        return r;
    }

    // ------------------------------------------------------------ requests

    void SendUpdate(IPowerClient fallback, string id, object update, bool needsConfirm = false)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(update, Wire);
        IPowerClient target;
        lock (_lock)
        {
            target = _ids.TryGetValue(id, out var e) ? e.owner : fallback;
            if (!_ids.ContainsKey(id))
            {
                _idOrder.AddLast(id);
                while (_idOrder.Count > RememberIds) { _ids.Remove(_idOrder.First!.Value); _idOrder.RemoveFirst(); }
            }
            _ids[id] = (target, bytes, needsConfirm);
        }
        target.Send(MessageType.ActionUpdate, bytes);
    }

    static bool ValidId(string id) => id.Length is >= 1 and <= 64 && id.All(ch => ch > ' ' && ch < 0x7F);

    void OnRequest(IPowerClient c, byte[] payload)
    {
        ActionRequestMsg? req;
        try { req = JsonSerializer.Deserialize<ActionRequestMsg>(payload); }
        catch (JsonException) { req = null; }
        if (req is null || req.Id is null || !ValidId(req.Id))
        {
            c.Send(MessageType.ActionUpdate, JsonSerializer.SerializeToUtf8Bytes(new { id = req?.Id, state = "failed", error = "bad request" }, Wire));
            return;
        }
        lock (_lock)
        {
            if (_ids.TryGetValue(req.Id, out var seen) && !(seen.needsConfirm && req.Proof is not null))
            {
                // A retry after a reconnect: never run twice, just repeat where it is.
                _ids[req.Id] = (c, seen.last, seen.needsConfirm);
                c.Send(MessageType.ActionUpdate, seen.last);
                return;
            }
            if (_ids.TryGetValue(req.Id, out var s2)) _ids[req.Id] = (c, s2.last, s2.needsConfirm);
        }
        var def = Catalog.Find(req.Action);
        if (def is null || (def.Needs == "wsl" && _helper is null))
        {
            SendUpdate(c, req.Id, new { id = req.Id, action = req.Action, state = "failed", error = "unknown action" });
            return;
        }
        var (values, error) = Catalog.Validate(def, req.Params);
        if (error is not null) { SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "failed", error }); return; }

        if (RiskGate(def, req.Confirm) is { } gate)
        {
            SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "failed", error = gate });
            return;
        }
        if (def.Risk == Risk.High && !CheckProof(c, def, req)) return;
        _ = RunAsync(c, def, req.Id, values);
    }

    /// Medium risk needs the phone's slide-to-confirm flag.
    internal static string? RiskGate(ActionDef def, bool confirm) =>
        def.Risk == Risk.Medium && !confirm ? "this action needs confirm:true (slide to confirm)" : null;

    /// High risk: first answer needsConfirm with a nonce; the retry must carry
    /// HMAC(confirmKey, nonce, id, action, params). False = stop here.
    bool CheckProof(IPowerClient c, ActionDef def, ActionRequestMsg req)
    {
        var canonical = ConfirmProof.Canonical(req.Params);
        if (canonical is null) { SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "failed", error = "params can't be confirmed" }); return false; }
        string paramsKey = string.Join("\n", canonical.Select(kv => kv.Key + "=" + kv.Value));
        if (req.Proof is null)
        {
            var nonce = RandomNumberGenerator.GetBytes(32);
            lock (_lock)
            {
                // Nonces nobody answered would pile up for the life of the host: drop expired ones.
                var now = DateTime.UtcNow;
                foreach (var stale in _confirms.Where(kv => kv.Value.until <= now).Select(kv => kv.Key).ToList()) _confirms.Remove(stale);
                _confirms[req.Id] = (nonce, def.Id, paramsKey, now + NonceLifetime);
            }
            SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "needsConfirm", nonce = Convert.ToHexStringLower(nonce), summary = Summary(def) }, needsConfirm: true);
            return false;
        }
        (byte[] nonce, string action, string paramsKey, DateTime until) pending;
        lock (_lock)
        {
            if (!_confirms.Remove(req.Id, out pending))
            {
                SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "failed", error = "no confirmation pending for this id" });
                return false;
            }
        }
        byte[] proof, nonceGiven;
        try { proof = Convert.FromHexString(req.Proof); nonceGiven = Convert.FromHexString(req.Nonce ?? ""); }
        catch (FormatException) { proof = []; nonceGiven = []; }
        bool ok = pending.until > DateTime.UtcNow && pending.action == def.Id && pending.paramsKey == paramsKey
                  && CryptographicOperations.FixedTimeEquals(nonceGiven, pending.nonce)
                  && ConfirmProof.Verify(_confirmKey, pending.nonce, req.Id, def.Id, canonical, proof);
        if (!ok)
        {
            _log($"{c.Who}: {def.Id}: Face ID proof refused");
            _audit.Write(c.Who, req.Id, def.Id, new Dictionary<string, object?>(), def, "refused", "bad or expired proof", 0);
            SendUpdate(c, req.Id, new { id = req.Id, action = def.Id, state = "failed", error = "confirmation refused (bad or expired proof)" });
            return false;
        }
        return true;
    }

    static string Summary(ActionDef def) => def.Id switch
    {
        "wsl.restart" => "Restart WSL: every Claude session stops and is reopened.",
        "proc.kill" => "Stop a WSL process.",
        "pc.signout" => "Sign out of Windows: the host, every terminal, WSL and every session end.",
        "pc.restart" => "Restart the PC: this app is gone until someone signs in again.",
        "pc.shutdown" => "Shut down the PC: there is no way to turn it back on from the phone.",
        "host.restart" => "Restart the remote host: the app disconnects for a few seconds and reconnects.",
        "rdp.fix" => "Turn on Windows Remote Desktop, reachable from Tailscale addresses only, with Network Level Authentication.",
        "update.apply" => "Install the staged host build now. If it doesn't come back within 60 s, the old one is put back.",
        _ => def.Label,
    };

    sealed class Ctx(PowerTools pt, IPowerClient c, ActionDef def, string id, Dictionary<string, object?> values)
    {
        public IPowerClient Client => c;
        public Dictionary<string, object?> Values => values;
        public string? Str(string k) => values.TryGetValue(k, out var v) ? v as string : null;
        public long? Int(string k) => values.TryGetValue(k, out var v) && v is long n ? n : null;
        public bool Bool(string k) => values.TryGetValue(k, out var v) && v is true;
        public void Progress(params string[] lines) =>
            pt.SendUpdate(c, id, new { id, action = def.Id, state = "progress", lines });
    }

    async Task RunAsync(IPowerClient c, ActionDef def, string id, Dictionary<string, object?> values)
    {
        bool high = def.Risk == Risk.High;
        if (high && !await _highRisk.WaitAsync(0))
        {
            SendUpdate(c, id, new { id, action = def.Id, state = "failed", error = "another high-risk action is running" });
            return;
        }
        var sw = Stopwatch.StartNew();
        string state = "done";
        string? error = null;
        try
        {
            SendUpdate(c, id, new { id, action = def.Id, state = "accepted" });
            var result = await Execute(new Ctx(this, c, def, id, values), def);
            SendUpdate(c, id, new { id, action = def.Id, state = "done", result });
        }
        catch (Exception e) when (e is HelperException or InvalidOperationException or ArgumentException or IOException or System.ComponentModel.Win32Exception)
        {
            state = "failed"; error = e.Message;
            SendUpdate(c, id, new { id, action = def.Id, state = "failed", error });
        }
        catch (Exception e)
        {
            state = "failed"; error = e.GetType().Name + ": " + e.Message;
            SendUpdate(c, id, new { id, action = def.Id, state = "failed", error });
        }
        finally
        {
            if (high) _highRisk.Release();
            _audit.Write(c.Who, id, def.Id, values, def, state, error, sw.ElapsedMilliseconds);
            _log($"{c.Who}: action {def.Id} {state}{(error is null ? "" : ": " + error)} ({sw.ElapsedMilliseconds} ms)");
        }
    }

    WslHelper Helper => _helper ?? throw new InvalidOperationException("no WSL helper configured");

    async Task<object?> Execute(Ctx x, ActionDef def)
    {
        bool dry = _opt.DryActions;
        switch (def.Id)
        {
            case "claude.recent":
                return await Helper.CallAsync("sessions.recent", new { account = AccountLabel(x.Str("account")), limit = 30 });
            case "claude.new": return await ClaudeNew(x, resume: null);
            case "claude.resume": return await ClaudeResume(x);
            case "claude.focus": return await Focus(x);
            case "claude.answer": return await Answer(x);
            case "claude.send": return await Send(x);
            case "claude.tail":
                {
                    var s = await ResolveSession(x.Str("session")!);
                    return await Helper.CallAsync("session.tail", new { pid = s.GetProperty("pid").GetInt64(), procStart = s.GetProperty("procStart").GetString(), n = x.Int("n") ?? 20 });
                }
            case "session.reopen":
                {
                    var s = await ResolveSession(x.Str("session")!);
                    return await Helper.CallAsync("reopen.set", new { sessionId = s.GetProperty("sessionId").GetString(), on = x.Bool("on"), name = s.TryGetProperty("name", out var nm) ? nm.GetString() : null });
                }
            case "claude.stop":
                {
                    var s = await ResolveSession(x.Str("session")!);
                    return await Helper.CallAsync("session.stop", new { pid = s.GetProperty("pid").GetInt64(), procStart = s.GetProperty("procStart").GetString(), sessionId = s.GetProperty("sessionId").GetString() }, 20_000);
                }
            case "term.open":
                {
                    var dir = await ResolveDir(x.Str("dir")!);
                    string title = TitleFor("WSL " + Path.GetFileName(dir.TrimEnd('/')));
                    WindowsTerminal.Run(WindowsTerminal.NewTabArgs(_cfg.WtWindow, title, _cfg.Distro, _cfg.HelperPath, "shell", new { dir }), _log, false);
                    return new { dir, title, window = _cfg.WtWindow };
                }
            case "upright.on":
                {
                    if (x.Str("session") is not { } sref) return _upright.On(_cfg.UprightAspect);
                    var s = await ResolveSession(sref);
                    var tab = await UniqueTab(s.GetProperty("name").GetString() ?? "");
                    return _upright.On(_cfg.UprightAspect, tab.Hwnd);
                }
            case "upright.off": return _upright.Off();
            case "wsl.mode":
                if (dry) return DryRun($"wsl.mode {x.Str("mode")}");
                return await Helper.CallAsync("wsl.mode", new { mode = x.Str("mode") });
            case "wsl.restart": return await WslRestart(x, dry);
            case "proc.top": return await Helper.CallAsync("proc.top");
            case "proc.kill":
                if (dry) return DryRun($"proc.kill {x.Int("pid")}");
                return await Helper.CallAsync("proc.kill", new { pid = x.Int("pid"), start = x.Str("start") });
            case "mac.check": return await Helper.CallAsync("mac.check", null, 20_000);
            case "text.send":
                {
                    var text = x.Str("text")!;
                    x.Client.Input.Handle(MessageType.Text, Encoding.UTF8.GetBytes(text));
                    if (x.Bool("enter")) PressKeys(x.Client.Input, [36]);
                    return new { chars = text.Length, enter = x.Bool("enter") };
                }
            case "clip.pull":
                {
                    var text = ClipboardAccess.GetText(_log) ?? "";
                    return new { text };
                }
            case "clip.push":
                if (dry) return DryRun("clipboard set");
                return new { set = ClipboardAccess.SetText(x.Str("text")!, _log) };
            case "app.open":
                {
                    var app = _cfg.Apps.FirstOrDefault(a => a.Id == x.Str("app")) ?? throw new ArgumentException("no such app in the config");
                    if (dry) return DryRun($"open {app.Id}");
                    var psi = new ProcessStartInfo(app.Argv[0]) { UseShellExecute = false };
                    foreach (var a in app.Argv.Skip(1)) psi.ArgumentList.Add(a);
                    using var p = Process.Start(psi);
                    return new { app = app.Id, pid = p?.Id };
                }
            case "pc.lock":
                if (dry) return DryRun("LockWorkStation");
                return new { locked = PowerWin32.LockWorkStation() };
            case "pc.signout": return Shutdown(dry, "/l");
            case "pc.restart": return Shutdown(dry, "/r", "/t", "5");
            case "pc.shutdown": return Shutdown(dry, "/s", "/t", "5");
            case "audit.tail": return new { entries = _audit.Tail((int)(x.Int("n") ?? 20)) };
            case "host.restart":
                if (dry) return DryRun("host exit 75 (the tray starts it again)");
                _log("host.restart: exiting in 1.5 s; the tray starts the host again");
                _ = Task.Run(async () => { await Task.Delay(1500); Environment.Exit(75); });
                return new { restarting = true };
            case "push.test" or "health.check" or "wu.pause" or "power.fix" or "rdp.fix" or "update.apply":
                if (Away is null) throw new InvalidOperationException("away-ready is not set up on this host");
                return await Away.Execute(def.Id, x.Int, dry);
        }
        throw new InvalidOperationException("action not implemented");
    }

    object DryRun(string what)
    {
        _log($"[dry-run] {what}");
        return new { dryRun = true, would = what };
    }

    object Shutdown(bool dry, params string[] args)
    {
        if (dry) return DryRun("shutdown.exe " + string.Join(' ', args));
        var psi = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "shutdown.exe")) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi);
        p?.WaitForExit(5000);
        return new { started = true, exitCode = p?.ExitCode };
    }

    static void PressKeys(InputInjector input, ushort[] macKeycodes)
    {
        foreach (var k in macKeycodes)
        {
            input.Handle(MessageType.Key, [1, (byte)(k >> 8), (byte)k, 0, 0]);
            input.Handle(MessageType.Key, [0, (byte)(k >> 8), (byte)k, 0, 0]);
        }
    }

    // ------------------------------------------------------------ sessions

    string? AccountLabel(string? account)
    {
        if (account is null) return null;
        var r = _cfg.ClaudeRoots.FirstOrDefault(r => r.Id == account || r.Label == account)
                ?? throw new ArgumentException($"unknown account '{account}'");
        return r.Label;
    }

    string? AccountDir(string? account)
    {
        if (account is null) return null;
        var r = _cfg.ClaudeRoots.FirstOrDefault(r => r.Id == account || r.Label == account)
                ?? throw new ArgumentException($"unknown account '{account}'");
        return r.Dir;
    }

    async Task<JsonElement> ResolveSession(string reference)
    {
        JsonElement s;
        bool found;
        lock (_lock) found = _sessionsByRef.TryGetValue(reference, out s);
        if (!found)
        {
            await RefreshSessions();
            lock (_lock) found = _sessionsByRef.TryGetValue(reference, out s);
        }
        if (!found) throw new InvalidOperationException("that session is not running any more");
        return s;
    }

    /// A favorite's id, or a WSL folder the helper resolves under the allowed roots.
    async Task<string> ResolveDir(string value)
    {
        var fav = _cfg.Dirs.FirstOrDefault(d => d.Id == value);
        var r = await Helper.CallAsync("dir.check", new { path = fav?.Path ?? value });
        return r.GetProperty("path").GetString()!;
    }

    static string TitleFor(string raw)
    {
        var sb = new StringBuilder();
        foreach (var ch in raw) sb.Append(char.IsAsciiLetterOrDigit(ch) || ch is ' ' or '.' or '_' or '-' ? ch : '-');
        var s = sb.ToString().Trim().TrimStart('-', ' ');
        if (s.Length == 0) s = "claude";
        return s.Length > 40 ? s[..40].TrimEnd() : s;
    }

    async Task<object?> ClaudeNew(Ctx x, string? resume, string? dirOverride = null, string? nameOverride = null, string? accountOverride = null)
    {
        var dir = await ResolveDir(dirOverride ?? x.Str("dir")!);
        var name = nameOverride ?? x.Str("name") ?? TitleFor("claude " + Path.GetFileName(dir.TrimEnd('/')));
        if (!Catalog.ValidName(name)) throw new ArgumentException("name may use letters, digits, space, . _ - (up to 40)");
        var before = new HashSet<string>();
        try { foreach (var s in (await RefreshSessions()).GetProperty("claude").EnumerateArray()) before.Add(s.GetProperty("ref").GetString()!); }
        catch (HelperException) { }
        var spec = new
        {
            name, dir, root = AccountDir(accountOverride ?? x.Str("account")), resume, prompt = x.Str("prompt"),
            tmux = _cfg.Tmux, slice = _cfg.UseSlice, args = _cfg.ClaudeArgs, shellAfter = _cfg.ShellAfterExit,
        };
        WindowsTerminal.Run(WindowsTerminal.NewTabArgs(_cfg.WtWindow, name, _cfg.Distro, _cfg.HelperPath, "launch", spec), _log, false);
        x.Progress($"tab opened in window '{_cfg.WtWindow}'; waiting for the session to register");
        // Verify (plan 4.4 step 6): a new live record with that name in that folder within 30 s.
        for (int i = 0; i < 30; i++)
        {
            await Task.Delay(1000);
            JsonElement list;
            try { list = await RefreshSessions(); } catch (HelperException) { continue; }
            foreach (var s in list.GetProperty("claude").EnumerateArray())
            {
                var rf = s.GetProperty("ref").GetString()!;
                if (before.Contains(rf)) continue;
                if (s.GetProperty("name").GetString() == name && s.GetProperty("cwd").GetString() == dir)
                    return new { @ref = rf, sessionId = s.GetProperty("sessionId").GetString(), account = s.GetProperty("account").GetString(), name, dir, tmux = s.GetProperty("tmux").GetBoolean() };
            }
        }
        throw new InvalidOperationException("the tab opened but no session registered within 30 s (check the tab on the PC)");
    }

    async Task<object?> ClaudeResume(Ctx x)
    {
        var sid = x.Str("sessionId")!;
        if (!Catalog.ValidUuid(sid)) throw new ArgumentException("sessionId must be a session UUID");
        // A second Resume of the same session while the first is still
        // starting (a double tap) would pass the live check below too.
        lock (_lock)
            if (!_resuming.Add(sid)) throw new InvalidOperationException("that session is already being resumed");
        try { return await ResumeOnce(x, sid); }
        finally { lock (_lock) _resuming.Remove(sid); }
    }

    async Task<object?> ResumeOnce(Ctx x, string sid)
    {
        // Two writers on one transcript would fork it: refuse if it is running anywhere.
        var live = await RefreshSessions();
        if (live.GetProperty("claude").EnumerateArray().Any(s => s.GetProperty("sessionId").GetString() == sid))
            throw new InvalidOperationException("that session is already running; use Show on PC");
        // An account move of this conversation (the accounts helper's lock), or
        // a relaunch that has not registered yet, would make a second writer.
        // cwb-remote checks again in the tab, right before claude starts.
        await Helper.CallAsync("session.resumeCheck", new { sessionId = sid });
        string? dir = x.Str("dir"), name = x.Str("name"), account = x.Str("account");
        if (dir is null || name is null || account is null)
        {
            var recent = await Helper.CallAsync("sessions.recent", new { limit = 200 });
            var hit = recent.GetProperty("sessions").EnumerateArray().FirstOrDefault(s => s.GetProperty("sessionId").GetString() == sid);
            if (hit.ValueKind != JsonValueKind.Object && dir is null) throw new InvalidOperationException("session not found in recent transcripts; give its folder");
            if (hit.ValueKind == JsonValueKind.Object)
            {
                dir ??= hit.GetProperty("cwd").GetString();
                name ??= hit.TryGetProperty("title", out var t) && t.GetString() is { } title ? TitleFor(title) : null;
                // No account named: cwb-remote starts it on the account in use
                // now (the accounts helper's active one) and resumes a
                // transcript written under another account by its path.
            }
        }
        name ??= "resume " + sid[..8];
        return await ClaudeNew(x, sid, dir, name, account);
    }

    async Task<WindowsTerminal.Tab> UniqueTab(string name)
    {
        var tabs = await Uia(() => WindowsTerminal.FindTabs(name));
        // A window that was just resized or restored can show no tabs to UIA for a moment.
        for (int i = 0; i < 3 && tabs.Count == 0; i++)
        {
            await Task.Delay(400);
            tabs = await Uia(() => WindowsTerminal.FindTabs(name));
        }
        if (tabs.Count == 0) throw new InvalidOperationException($"no Windows Terminal tab is named '{name}'");
        if (tabs.Count > 1) throw new InvalidOperationException($"{tabs.Count} tabs are named '{name}'; use Show on PC by hand");
        return tabs[0];
    }

    async Task<object?> Focus(Ctx x)
    {
        var s = await ResolveSession(x.Str("session")!);
        var tab = await UniqueTab(s.GetProperty("name").GetString() ?? "");
        bool ok = await Uia(() => WindowsTerminal.Focus(tab));
        if (!ok) throw new InvalidOperationException("Windows would not bring that window forward");
        WindowFocused?.Invoke(tab.Hwnd);
        return new { focused = true, tab = tab.Index };
    }

    static readonly ushort[] DigitKeycodes = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25];

    async Task<object?> Answer(Ctx x)
    {
        if (x.Str("via") == "push")
        {
            // A lock-screen Yes/No: read the session fresh and allow only a
            // plain low-risk yes/no on the same prompt (README-away.md).
            await RefreshSessions();
            var fresh = await ResolveSession(x.Str("session")!);
            if (WinRemote.Away.ClaudePrompts.StatusAt(fresh) != x.Int("statusAt"))
                throw new InvalidOperationException("that prompt changed since the notification; open the app");
            if (WinRemote.Away.ClaudePrompts.PushAnswerAllowed(fresh, x.Str("choice")!) is { } why)
                throw new InvalidOperationException(why);
        }
        var s = await ResolveSession(x.Str("session")!);
        long pid = s.GetProperty("pid").GetInt64();
        string procStart = s.GetProperty("procStart").GetString()!;
        long statusAt = x.Int("statusAt")!.Value;
        var r = await Helper.CallAsync("session.answer", new { pid, procStart, statusAt, choice = x.Str("choice"), option = x.Int("option"), text = x.Str("text") });
        if (r.GetProperty("route").GetString() == "tmux") return r;

        // Windows Terminal route: select the tab, bring it forward, check once
        // more that the prompt is still open, then type. SendInput goes to the
        // foreground window, so it is checked right before the keys.
        if (SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true)
            throw new InvalidOperationException("the PC is locked; answer after unlocking, or start sessions in tmux");
        var tab = await UniqueTab(r.GetProperty("name").GetString() ?? "");
        if (!await Uia(() => WindowsTerminal.Focus(tab))) throw new InvalidOperationException("could not bring that tab forward; nothing was typed");
        await Helper.CallAsync("session.check", new { pid, procStart, statusAt });
        bool still = await Uia(() => Win32.GetForegroundWindow() == tab.Hwnd && WindowsTerminal.IsSelected(tab) && WindowsTerminal.TerminalHasFocus(tab));
        if (!still) throw new InvalidOperationException("the window or tab changed; nothing was typed");
        int n = 0;
        foreach (var k in r.GetProperty("keys").EnumerateArray())
        {
            if (k.ValueKind == JsonValueKind.Object) { x.Client.Input.Handle(MessageType.Text, Encoding.UTF8.GetBytes(k.GetProperty("text").GetString()!)); n++; continue; }
            var key = k.GetString()!;
            ushort code = key switch { "Escape" => 53, "Enter" => 36, _ when key.Length == 1 && char.IsAsciiDigit(key[0]) => DigitKeycodes[key[0] - '0'], _ => throw new InvalidOperationException($"unknown key {key}") };
            PressKeys(x.Client.Input, [code]);
            n++;
            await Task.Delay(120);
        }
        return new { route = "windows", sent = n };
    }

    /// A reply typed into a session's input box: tmux when the session runs
    /// in tmux, else its Windows Terminal tab (foreground checked right
    /// before the keys, as for answers).
    async Task<object?> Send(Ctx x)
    {
        var s = await ResolveSession(x.Str("session")!);
        long pid = s.GetProperty("pid").GetInt64();
        string procStart = s.GetProperty("procStart").GetString()!;
        bool enter = !x.Values.ContainsKey("enter") || x.Bool("enter");
        var r = await Helper.CallAsync("session.type", new { pid, procStart, text = x.Str("text"), enter });
        if (r.GetProperty("route").GetString() == "tmux") return r;
        if (SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true)
            throw new InvalidOperationException("the PC is locked; send after unlocking, or start sessions in tmux");
        var tab = await UniqueTab(r.GetProperty("name").GetString() ?? "");
        if (!await Uia(() => WindowsTerminal.Focus(tab))) throw new InvalidOperationException("could not bring that tab forward; nothing was typed");
        bool still = await Uia(() => Win32.GetForegroundWindow() == tab.Hwnd && WindowsTerminal.IsSelected(tab) && WindowsTerminal.TerminalHasFocus(tab));
        if (!still) throw new InvalidOperationException("the window or tab changed; nothing was typed");
        int n = 0;
        foreach (var k in r.GetProperty("keys").EnumerateArray())
        {
            if (k.ValueKind == JsonValueKind.Object) x.Client.Input.Handle(MessageType.Text, Encoding.UTF8.GetBytes(k.GetProperty("text").GetString()!));
            else if (k.GetString() == "Enter") PressKeys(x.Client.Input, [36]);
            else throw new InvalidOperationException($"unknown key {k.GetString()}");
            n++;
            await Task.Delay(120);
        }
        return new { route = "windows", sent = n };
    }

    /// UI Automation calls on their own MTA thread (the host's other UIA user does the same).
    static Task<T> Uia<T>(Func<T> f)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        var t = new Thread(() => { try { tcs.SetResult(f()); } catch (Exception e) { tcs.SetException(e); } }) { IsBackground = true };
        t.SetApartmentState(ApartmentState.MTA);
        t.Start();
        return tcs.Task;
    }

    // ------------------------------------------------------------ WSL restart

    /// restart-and-reopen is running: its log was written in the last 10
    /// minutes and its last line is not "done: ...".
    bool RestartLogBusy()
    {
        var path = _cfg.WslRestartLog;
        if (path.Length == 0 || !File.Exists(path)) return false;
        var fi = new FileInfo(path);
        if (DateTime.UtcNow - fi.LastWriteTimeUtc > TimeSpan.FromMinutes(10)) return false;
        try
        {
            var last = File.ReadLines(path).LastOrDefault() ?? "";
            return !last.Contains(" done:");
        }
        catch (IOException) { return true; }
    }

    async Task<object?> WslRestart(Ctx x, bool dry)
    {
        if (dry) return DryRun($"schtasks /run /tn \"{_cfg.WslRestartTask}\"");
        x.Progress("starting the restart task");
        var (finished, seconds, _) = await RestartWslCore(lines => x.Progress(lines), CancellationToken.None);
        return new { finished, seconds };
    }

    /// Runs the Windows restart task (it saves the session list, restarts WSL
    /// and reopens each session) and follows its log until "done:" or 15
    /// minutes. Shared by the wsl.restart action and the routine step.
    internal async Task<(bool finished, int seconds, List<string> tail)> RestartWslCore(Action<string[]> progress, CancellationToken ct)
    {
        long startLen = _cfg.WslRestartLog.Length > 0 && File.Exists(_cfg.WslRestartLog) ? new FileInfo(_cfg.WslRestartLog).Length : 0;
        var tail = new List<string>();
        _helper?.MarkRestarting(TimeSpan.FromMinutes(15));
        var psi = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "schtasks.exe"))
        { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in new[] { "/run", "/tn", _cfg.WslRestartTask }) psi.ArgumentList.Add(a);
        using (var p = Process.Start(psi)!)
        {
            await p.WaitForExitAsync();
            if (p.ExitCode != 0) { _helper?.ClearRestarting(); throw new InvalidOperationException($"schtasks failed ({p.ExitCode}): {(await p.StandardError.ReadToEndAsync()).Trim()}"); }
        }
        progress(["restart task started"]);
        if (_cfg.WslRestartLog.Length == 0) { return (false, 0, tail); }
        // Stream new log lines until "done:" or 15 minutes.
        var sw = Stopwatch.StartNew();
        long pos = startLen;
        bool done = false;
        while (!done && sw.Elapsed < TimeSpan.FromMinutes(15) && !ct.IsCancellationRequested)
        {
            try { await Task.Delay(1000, ct); } catch (OperationCanceledException) { break; }
            if (!File.Exists(_cfg.WslRestartLog)) continue;
            using var fs = new FileStream(_cfg.WslRestartLog, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (fs.Length < pos) pos = 0;
            fs.Seek(pos, SeekOrigin.Begin);
            using var sr = new StreamReader(fs);
            var text = await sr.ReadToEndAsync();
            int cut = text.LastIndexOf('\n');
            if (cut < 0) continue;
            pos += Encoding.UTF8.GetByteCount(text[..(cut + 1)]);
            var lines = text[..cut].Split('\n').Select(l => l.TrimEnd('\r')).Where(l => l.Length > 0).ToArray();
            if (lines.Length > 0) progress(lines);
            tail.AddRange(lines);
            if (tail.Count > 40) tail.RemoveRange(0, tail.Count - 40);
            done = lines.Any(l => l.Contains(" done:"));
        }
        _helper?.ClearRestarting();
        _helper?.Start();
        return (done, (int)sw.Elapsed.TotalSeconds, tail);
    }

    public void Dispose()
    {
        _cts.Cancel();
        _helper?.Dispose();
    }
}
