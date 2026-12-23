using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace WinRemote.Power;

/// Routines (0x80-0x87) on top of the power tools: the same confirm rules,
/// Face ID proof, audit log and WSL helper. One routine runs at a time.
sealed partial class PowerTools
{
    /// routines.json; null = next to power-tools.json is not known, defaults only.
    public string? RoutinesFile { get; set; }
    /// The accounts helper's last snapshot (0x68 JSON), for the accounts steps.
    public Func<byte[]?>? AccountsSnapshot { get; set; }

    /// Restarting one session goes through the accounts helper's restart
    /// (claude --resume with Remote Control, on the account it runs on). Until
    /// that helper offers it, the routine is listed but unavailable.
    internal bool RestartSessionSupported => false;

    readonly object _rlock = new();
    List<RoutineDef> _routineDefs = [];
    List<string> _routineErrors = [];
    DateTime _routinesStamp = DateTime.MinValue;
    bool _routinesLoaded;
    (RoutineRun run, CancellationTokenSource cts, IPowerClient owner, RoutineDef def)? _running;
    readonly Dictionary<string, (byte[] last, bool needsConfirm)> _routineIds = new();
    readonly LinkedList<string> _routineIdOrder = new();
    readonly Dictionary<string, (byte[] nonce, string routine, string paramsKey, DateTime until)> _routineConfirms = new();
    readonly HashSet<IPowerClient> _attached = new();

    // ------------------------------------------------------------ catalog

    /// Re-reads routines.json when it changed. A file others can write is
    /// refused (it decides what runs), as power-tools.json is.
    internal List<RoutineDef> Routines()
    {
        lock (_rlock)
        {
            var path = RoutinesFile;
            DateTime stamp = path is not null && File.Exists(path) ? File.GetLastWriteTimeUtc(path) : DateTime.MinValue;
            if (_routinesLoaded && stamp == _routinesStamp) return _routineDefs;
            _routinesLoaded = true;
            _routinesStamp = stamp;
            string json = RoutineConfig.DefaultJson;
            var notes = new List<string>();
            if (path is not null && File.Exists(path))
            {
                string? who = null;
                try { if (OperatingSystem.IsWindows()) who = PowerConfig.UnsafeWriter(path); } catch (Exception) { }
                if (who is not null) notes.Add($"routines.json refused: {who} can change it; using the built-in routines");
                else
                {
                    try { json = File.ReadAllText(path); }
                    catch (IOException e) { notes.Add($"routines.json unreadable ({e.Message}); using the built-in routines"); }
                }
            }
            var (defs, errors) = RoutineConfig.Parse(json);
            if (defs.Count == 0 && json != RoutineConfig.DefaultJson)
            {
                notes.Add("routines.json has no usable routine; using the built-in routines");
                (defs, var _) = RoutineConfig.Parse(RoutineConfig.DefaultJson);
            }
            _routineDefs = defs;
            _routineErrors = notes.Concat(errors).ToList();
            foreach (var e in _routineErrors) _log($"routines: {e}");
            return defs;
        }
    }

    /// Null when the routine can run here, else why not (plain words).
    string? Unavailable(RoutineDef def)
    {
        foreach (var need in def.Needs)
        {
            if (need == "wsl" && _helper is null) return "This PC has no WSL helper configured.";
            if (need == "restartSession" && !RestartSessionSupported)
                return "Needs the accounts helper's session restart, which this PC doesn't have yet.";
        }
        return null;
    }

    byte[] RoutineCatalogBytes()
    {
        var defs = Routines();
        List<string> errors;
        lock (_rlock) errors = _routineErrors.ToList();
        var catalog = new
        {
            version = 1,
            routines = defs.Select(d => new
            {
                id = d.Id, label = d.Label, summary = d.Summary, symbol = d.Symbol,
                risk = d.Risk.ToString().ToLowerInvariant(),
                @params = d.Params.Select(p => new { name = p.Name, type = p.Type, label = p.Label }),
                steps = d.Steps.Select(s => new { id = s.Id, type = s.Type, label = s.Label, risk = s.Risk.ToString().ToLowerInvariant() }),
                available = Unavailable(d) is null,
                reason = Unavailable(d),
            }),
            caps = new { restartSession = RestartSessionSupported, wsl = _helper is not null },
            errors,
        };
        return JsonSerializer.SerializeToUtf8Bytes(catalog, Wire);
    }

    void AttachRoutines(IPowerClient c)
    {
        c.Send(MessageType.RoutineCatalog, RoutineCatalogBytes());
        RoutineRun? running = null;
        lock (_rlock)
        {
            _attached.Add(c);
            if (_running is { } r) running = r.run;
        }
        // A phone that reconnects mid-run sees where it is.
        if (running is not null) c.Send(MessageType.RoutineUpdate, JsonSerializer.SerializeToUtf8Bytes(running.ToWire(), Wire));
    }

    void DetachRoutines(IPowerClient c)
    {
        lock (_rlock) _attached.Remove(c);
    }

    // ------------------------------------------------------------ requests

    void SendRoutine(IPowerClient c, string id, object update, bool needsConfirm = false)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(update, Wire);
        lock (_rlock)
        {
            if (!_routineIds.ContainsKey(id))
            {
                _routineIdOrder.AddLast(id);
                while (_routineIdOrder.Count > 50) { _routineIds.Remove(_routineIdOrder.First!.Value); _routineIdOrder.RemoveFirst(); }
            }
            _routineIds[id] = (bytes, needsConfirm);
        }
        c.Send(MessageType.RoutineUpdate, bytes);
    }

    /// Progress of the running routine goes to every attached phone (the
    /// owner and, say, the iPad), so each one's Live Activity can follow it.
    void BroadcastRun(RoutineRun run)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(run.ToWire(), Wire);
        List<IPowerClient> to;
        lock (_rlock)
        {
            if (_routineIds.ContainsKey(run.RequestId)) _routineIds[run.RequestId] = (bytes, false);
            to = _attached.ToList();
        }
        foreach (var c in to) c.Send(MessageType.RoutineUpdate, bytes);
    }

    static object Failed(string? id, string? routine, string error) => new { id, routine, state = "failed", error, summary = error, steps = Array.Empty<object>() };

    void OnRoutineRequest(IPowerClient c, byte[] payload)
    {
        JsonElement r;
        try { r = JsonDocument.Parse(payload).RootElement.Clone(); }
        catch (JsonException) { c.Send(MessageType.RoutineUpdate, JsonSerializer.SerializeToUtf8Bytes(Failed(null, null, "bad request"), Wire)); return; }
        string? S(string k) => r.ValueKind == JsonValueKind.Object && r.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var id = S("id");
        var op = S("op") ?? "run";
        if (op == "catalog") { c.Send(MessageType.RoutineCatalog, RoutineCatalogBytes()); return; }
        if (id is null || !ValidId(id)) { c.Send(MessageType.RoutineUpdate, JsonSerializer.SerializeToUtf8Bytes(Failed(id, null, "bad request"), Wire)); return; }
        foreach (var p in r.EnumerateObject())
            if (p.Name is not ("id" or "op" or "routine" or "params" or "confirm" or "nonce" or "proof"))
            {
                SendRoutine(c, id, Failed(id, S("routine"), $"unexpected field {p.Name}"));
                return;
            }

        if (op == "cancel")
        {
            CancellationTokenSource? cts = null;
            lock (_rlock) if (_running is { } run && run.run.RequestId == id) cts = run.cts;
            if (cts is null) { c.Send(MessageType.RoutineUpdate, JsonSerializer.SerializeToUtf8Bytes(Failed(id, null, "nothing to cancel"), Wire)); return; }
            _log($"{c.Who}: routine {id} cancel asked");
            cts.Cancel();
            return;
        }
        if (op != "run") { SendRoutine(c, id, Failed(id, null, "unknown op")); return; }

        string? nonceHex = S("nonce"), proofHex = S("proof");
        lock (_rlock)
        {
            if (_routineIds.TryGetValue(id, out var seen) && !(seen.needsConfirm && proofHex is not null))
            {
                // A retry after a reconnect: never run twice, just repeat where it is.
                c.Send(MessageType.RoutineUpdate, seen.last);
                return;
            }
        }
        var routineId = S("routine");
        var def = routineId is null ? null : Routines().FirstOrDefault(d => d.Id == routineId);
        if (def is null) { SendRoutine(c, id, Failed(id, routineId, "unknown routine")); return; }
        if (Unavailable(def) is { } why) { SendRoutine(c, id, Failed(id, def.Id, why)); return; }

        // Params: exactly the declared ones, short plain strings.
        JsonElement? prm = r.TryGetProperty("params", out var pv) && pv.ValueKind != JsonValueKind.Null ? pv : null;
        var values = new Dictionary<string, string>();
        if (prm is { } po)
        {
            if (po.ValueKind != JsonValueKind.Object) { SendRoutine(c, id, Failed(id, def.Id, "params must be an object")); return; }
            foreach (var p in po.EnumerateObject())
            {
                if (def.Params.All(d => d.Name != p.Name)) { SendRoutine(c, id, Failed(id, def.Id, $"unknown parameter '{p.Name}'")); return; }
                var s = p.Value.ValueKind == JsonValueKind.String ? p.Value.GetString()! : "";
                if (s.Length is 0 or > 64 || s.Any(char.IsControl)) { SendRoutine(c, id, Failed(id, def.Id, $"'{p.Name}' must be 1-64 characters")); return; }
                values[p.Name] = s;
            }
        }
        foreach (var p in def.Params)
            if (!values.ContainsKey(p.Name)) { SendRoutine(c, id, Failed(id, def.Id, $"'{p.Name}' is required")); return; }

        bool confirm = r.TryGetProperty("confirm", out var cv) && cv.ValueKind == JsonValueKind.True;
        if (def.Risk == Risk.Medium && !confirm) { SendRoutine(c, id, Failed(id, def.Id, "this routine needs confirm:true (slide to confirm)")); return; }
        if (def.Risk == Risk.High && !CheckRoutineProof(c, id, def, prm, nonceHex, proofHex)) return;

        string? busyLabel = null;
        lock (_rlock)
        {
            if (_running is { } busy) busyLabel = busy.def.Label;
            else
            {
                var run = RoutineRunner.NewRun(def, id);
                _running = (run, new CancellationTokenSource(), c, def);
                // Registered before anything runs, so a retry of this id repeats it.
                if (!_routineIds.ContainsKey(id)) _routineIdOrder.AddLast(id);
                _routineIds[id] = (JsonSerializer.SerializeToUtf8Bytes(run.ToWire(), Wire), false);
            }
        }
        if (busyLabel is not null) { SendRoutine(c, id, Failed(id, def.Id, $"{busyLabel} is still running")); return; }
        _ = RunRoutineAsync(c, def, id, values);
    }

    /// High risk: needsConfirm with a nonce first; the retry carries
    /// HMAC(confirmKey, nonce, id, "routine.<id>", params).
    bool CheckRoutineProof(IPowerClient c, string id, RoutineDef def, JsonElement? prm, string? nonceHex, string? proofHex)
    {
        var canonical = ConfirmProof.Canonical(prm);
        if (canonical is null) { SendRoutine(c, id, Failed(id, def.Id, "params can't be confirmed")); return false; }
        string paramsKey = string.Join("\n", canonical.Select(kv => kv.Key + "=" + kv.Value));
        if (proofHex is null)
        {
            var nonce = RandomNumberGenerator.GetBytes(32);
            lock (_rlock)
            {
                var now = DateTime.UtcNow;
                foreach (var stale in _routineConfirms.Where(kv => kv.Value.until <= now).Select(kv => kv.Key).ToList()) _routineConfirms.Remove(stale);
                _routineConfirms[id] = (nonce, def.Id, paramsKey, now + NonceLifetime);
            }
            SendRoutine(c, id, new { id, routine = def.Id, label = def.Label, state = "needsConfirm", nonce = Convert.ToHexStringLower(nonce), summary = def.Summary.Length > 0 ? def.Summary : def.Label, steps = Array.Empty<object>() }, needsConfirm: true);
            return false;
        }
        (byte[] nonce, string routine, string paramsKey, DateTime until) pending;
        lock (_rlock)
        {
            if (!_routineConfirms.Remove(id, out pending))
            {
                SendRoutine(c, id, Failed(id, def.Id, "no confirmation pending for this id"));
                return false;
            }
        }
        byte[] proof, nonceGiven;
        try { proof = Convert.FromHexString(proofHex); nonceGiven = Convert.FromHexString(nonceHex ?? ""); }
        catch (FormatException) { proof = []; nonceGiven = []; }
        bool ok = pending.until > DateTime.UtcNow && pending.routine == def.Id && pending.paramsKey == paramsKey
                  && CryptographicOperations.FixedTimeEquals(nonceGiven, pending.nonce)
                  && ConfirmProof.Verify(_confirmKey, pending.nonce, id, def.ProofAction, canonical, proof);
        if (!ok)
        {
            _log($"{c.Who}: {def.ProofAction}: Face ID proof refused");
            _audit.Write(c.Who, id, def.ProofAction, new Dictionary<string, object?>(), null, "refused", "bad or expired proof", 0);
            SendRoutine(c, id, Failed(id, def.Id, "confirmation refused (bad or expired proof)"));
            return false;
        }
        return true;
    }

    async Task RunRoutineAsync(IPowerClient c, RoutineDef def, string id, Dictionary<string, string> values)
    {
        RoutineRun run; CancellationTokenSource cts;
        lock (_rlock) { run = _running!.Value.run; cts = _running!.Value.cts; }
        bool high = def.Risk == Risk.High;
        var sw = Stopwatch.StartNew();
        if (high && !await _highRisk.WaitAsync(0))
        {
            lock (_rlock) _running = null;
            cts.Dispose();
            SendRoutine(c, id, Failed(id, def.Id, "another high-risk action is running"));
            return;
        }
        try
        {
            await RoutineRunner.RunAsync(def, run, values, new RoutineSteps(this, c), BroadcastRun, cts.Token);
        }
        catch (Exception e)
        {
            run.State = "failed";
            run.Summary = $"{e.GetType().Name}: {e.Message}";
            run.FinishedAt = DateTime.UtcNow;
            BroadcastRun(run);
        }
        finally
        {
            if (high) _highRisk.Release();
            lock (_rlock) _running = null;
            cts.Dispose();
            var auditValues = values.ToDictionary(kv => kv.Key, kv => (object?)kv.Value);
            _audit.Write(c.Who, id, def.ProofAction, auditValues, null, run.State, run.State is "done" ? null : run.Summary, sw.ElapsedMilliseconds);
            _log($"{c.Who}: routine {def.Id} {run.State}: {run.Summary} ({sw.ElapsedMilliseconds} ms)");
        }
    }

    // ------------------------------------------------------------ steps

    /// The allow-listed step types, run with this host's own tools.
    sealed class RoutineSteps(PowerTools pt, IPowerClient c) : IStepExecutor
    {
        const double GiB = 1024.0 * 1024 * 1024;

        public Task<StepOutcome> RunAsync(StepDef step, IReadOnlyDictionary<string, object> args, CancellationToken ct) => step.Type switch
        {
            "wsl.mode" => WslMode((string)args["mode"]),
            "check.disks" or "report.disks" => Disks(args.TryGetValue("floorGiB", out var f) ? (long)f : pt._cfg.DiskFloorGiB, step.Type == "report.disks"),
            "check.sessions" => Sessions(report: false),
            "report.sessions" => Sessions(report: true),
            "check.tailscale" => Tailscale(ct),
            "check.accounts" => Task.FromResult(Accounts(args.TryGetValue("minRoomPct", out var m) ? (long)m : 10, report: false)),
            "report.accounts" => Task.FromResult(Accounts(10, report: true)),
            "pc.lock" => Task.FromResult(Lock()),
            "display.wake" => Task.FromResult(Wake()),
            "file.tail" => FileTail((string)args["path"], args.TryGetValue("lines", out var n) ? (long)n : 15),
            "storage.check" => StorageCheck(),
            "storage.report" => StorageReport(),
            "wsl.restartReopen" => RestartReopen(ct),
            "session.restart" => Task.FromResult(StepOutcome.Fail("Restarting a session needs the accounts helper's restart, which this PC doesn't have yet.")),
            _ => Task.FromResult(StepOutcome.Fail($"step type {step.Type} is not allowed")),
        };

        WslHelper Helper => pt._helper ?? throw new InvalidOperationException("no WSL helper configured");

        async Task<StepOutcome> RestartReopen(CancellationToken ct)
        {
            if (pt._opt.DryActions) return StepOutcome.Ok($"dry run: would start the task \"{pt._cfg.WslRestartTask}\"");
            var (finished, seconds, tail) = await pt.RestartWslCore(_ => { }, ct);
            var lines = tail.TakeLast(20).Select(l => Redact.Line(l)).ToArray();
            if (pt._cfg.WslRestartLog.Length == 0) return StepOutcome.Ok("Restart task started; sessions reopen in a few minutes", lines);
            return finished ? StepOutcome.Ok($"WSL restarted and sessions reopened in {seconds / 60} min {seconds % 60} s", lines)
                            : StepOutcome.Warn("The restart task started but its log didn't say done within 15 minutes", lines);
        }

        /// `wsl-mode <mode>` through the helper; an older helper without the
        /// routine verb gets the same systemctl call through wsl.mode.
        async Task<StepOutcome> WslMode(string mode)
        {
            if (pt._opt.DryActions) { pt._log($"[dry-run] wsl-mode {mode}"); return StepOutcome.Ok($"dry run: would set {mode} mode"); }
            JsonElement r;
            try { r = await Helper.CallAsync("routine.wslMode", new { mode }, 25_000); }
            catch (HelperException e) when (e.Message.Contains("unknown verb")) { r = await Helper.CallAsync("wsl.mode", new { mode }); }
            var now = r.TryGetProperty("mode", out var m) ? m.GetString() : null;
            var said = r.TryGetProperty("output", out var o) ? o.GetString() : null;
            var nice = mode == "game" ? "Game mode on: sessions held to about 14 GB" : "Game mode off: sessions may use all WSL memory";
            return now == mode ? StepOutcome.Ok(said is { Length: > 0 } ? said : nice)
                               : StepOutcome.Warn($"asked for {mode}, the slice reports {now ?? "unknown"}");
        }

        async Task<StepOutcome> Disks(long floor, bool report)
        {
            var lines = new List<string>();
            var low = new List<string>();
            foreach (var d in pt._cfg.Drives)
            {
                try
                {
                    var di = new DriveInfo(d);
                    if (!di.IsReady) { lines.Add($"{d} not ready"); continue; }
                    double free = di.AvailableFreeSpace / GiB, total = di.TotalSize / GiB;
                    lines.Add($"{d} {free:0} GiB free of {total:0}");
                    if (free < floor) low.Add($"{d} {free:0} GiB");
                }
                catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException) { lines.Add($"{d} unreadable"); }
            }
            if (pt._helper is { } h)
            {
                try
                {
                    var s = await h.CallAsync("stats");
                    if (s.TryGetProperty("rootFreeBytes", out var rf) && rf.TryGetInt64(out var free) && s.TryGetProperty("rootTotalBytes", out var rt) && rt.TryGetInt64(out var total))
                    {
                        lines.Add($"Linux / {free / GiB:0} GiB free of {total / GiB:0}");
                        if (free / GiB < floor) low.Add($"Linux / {free / GiB:0} GiB");
                    }
                }
                catch (HelperException e) { lines.Add($"Linux / unknown ({e.Message})"); }
            }
            if (low.Count > 0) return StepOutcome.Warn($"under {floor} GiB: {string.Join(", ", low)}", lines.ToArray());
            return StepOutcome.Ok(report ? $"every disk has at least {floor} GiB free" : $"all above {floor} GiB", lines.ToArray());
        }

        async Task<StepOutcome> Sessions(bool report)
        {
            var h = Helper;
            if (h.State != "up") return StepOutcome.Fail($"WSL helper is {h.State}");
            var r = await pt.RefreshSessions();
            var claude = r.GetProperty("claude").EnumerateArray().ToList();
            int codex = r.TryGetProperty("codex", out var cx) && cx.ValueKind == JsonValueKind.Array ? cx.GetArrayLength() : 0;
            var waiting = claude.Where(s => Str(s, "status") == "waiting").ToList();
            var lines = new List<string>();
            foreach (var s in claude.OrderBy(s => Str(s, "status") == "waiting" ? 0 : 1).ThenBy(s => Str(s, "name")))
            {
                var name = Str(s, "name") is { Length: > 0 } n ? n : "claude";
                var status = Str(s, "status") ?? "unknown";
                var line = $"{name} · {status}";
                if (status == "waiting" && s.TryGetProperty("pending", out var p) && p.ValueKind == JsonValueKind.Object)
                {
                    var what = Str(p, "preview") ?? Str(p, "question");
                    if (what is { Length: > 0 }) line += ": " + (what.Length > 120 ? what[..120] + "…" : what);
                }
                if (report && s.TryGetProperty("statusUpdatedAt", out var at) && at.TryGetInt64(out var ms))
                    line += $" ({Age(DateTimeOffset.FromUnixTimeMilliseconds(ms).UtcDateTime)})";
                lines.Add(line);
            }
            if (codex > 0) lines.Add($"Codex: {codex} running");
            string detail = $"{claude.Count} Claude session{(claude.Count == 1 ? "" : "s")}" + (waiting.Count > 0 ? $", {waiting.Count} waiting" : ", none waiting");
            if (report) return StepOutcome.Ok(detail, lines.ToArray());
            if (claude.Count == 0) return StepOutcome.Warn("no Claude sessions are running", lines.ToArray());
            if (waiting.Count > 0) return StepOutcome.Warn($"{detail}: they stop until answered", lines.ToArray());
            return StepOutcome.Ok(detail, lines.ToArray());
        }

        static string Age(DateTime utc)
        {
            var s = Math.Max(0, (DateTime.UtcNow - utc).TotalSeconds);
            return s < 60 ? $"{s:0}s" : s < 3600 ? $"{s / 60:0}m" : s < 86400 ? $"{s / 3600:0}h" : $"{s / 86400:0}d";
        }

        static string? Str(JsonElement e, string k) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

        /// From the status collector (it runs tailscale status on its own
        /// timer): wait up to ~8 s for the first reading.
        async Task<StepOutcome> Tailscale(CancellationToken ct)
        {
            for (int i = 0; i < 8; i++)
            {
                var snap = JsonSerializer.SerializeToElement(pt._status.Collect(), Wire);
                if (snap.TryGetProperty("tailscale", out var t) && t.ValueKind == JsonValueKind.Object)
                {
                    if (t.TryGetProperty("error", out var err)) return StepOutcome.Fail($"tailscale status failed: {err.GetString()}");
                    var state = Str(t, "backendState") ?? "unknown";
                    bool online = t.TryGetProperty("online", out var on) && on.ValueKind == JsonValueKind.True;
                    if (state == "Running" && online)
                    {
                        if (Str(t, "keyExpiry") is { } exp && DateTime.TryParse(exp, null, System.Globalization.DateTimeStyles.AdjustToUniversal, out var e) && e - DateTime.UtcNow < TimeSpan.FromDays(7))
                            return StepOutcome.Warn($"online, but its key expires {e:MMM d}");
                        return StepOutcome.Ok("online");
                    }
                    return StepOutcome.Fail($"not online ({state}): the phone can't reach the PC away from home");
                }
                if (snap.TryGetProperty("tailscale", out var t2) && t2.ValueKind == JsonValueKind.Null && i > 3)
                    return StepOutcome.Warn("Tailscale isn't installed where the host looks");
                await Task.Delay(1000, ct);
            }
            return StepOutcome.Warn("no Tailscale reading yet");
        }

        StepOutcome Accounts(long minRoomPct, bool report)
        {
            var bytes = pt.AccountsSnapshot?.Invoke();
            if (bytes is null) return StepOutcome.Warn("no account usage yet (the accounts helper is off or starting)");
            using var doc = JsonDocument.Parse(bytes);
            var root = doc.RootElement;
            if (root.TryGetProperty("available", out var av) && av.ValueKind == JsonValueKind.False)
                return StepOutcome.Warn(Str(root, "error") ?? "the accounts helper is not available");
            return AccountsFrom(root, minRoomPct, report);
        }

        StepOutcome Lock()
        {
            if (SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true) return StepOutcome.Ok("already locked");
            if (pt._opt.DryActions) { pt._log("[dry-run] LockWorkStation"); return StepOutcome.Ok("dry run: would lock"); }
            return PowerWin32.LockWorkStation() ? StepOutcome.Ok("locked") : StepOutcome.Fail("Windows refused to lock");
        }

        /// One pixel right and back: a monitor in display sleep comes on.
        StepOutcome Wake()
        {
            static byte[] Rel(float dx, float dy)
            {
                var b = new byte[8];
                System.Buffers.Binary.BinaryPrimitives.WriteSingleBigEndian(b, dx);
                System.Buffers.Binary.BinaryPrimitives.WriteSingleBigEndian(b.AsSpan(4), dy);
                return b;
            }
            c.Input.Handle(MessageType.MouseMoveRel, Rel(1, 0));
            c.Input.Handle(MessageType.MouseMoveRel, Rel(-1, 0));
            bool locked = SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true;
            return StepOutcome.Ok(locked ? "screen nudged; the PC is at the lock screen" : "screen nudged");
        }

        async Task<StepOutcome> FileTail(string path, long lines)
        {
            JsonElement r;
            try { r = await Helper.CallAsync("file.tail", new { path, lines }); }
            catch (HelperException e) when (e.Message.Contains("no such file")) { return StepOutcome.Warn("file not found"); }
            catch (HelperException e) when (e.Message.Contains("unknown verb")) { return StepOutcome.Warn("the WSL helper on the PC is older than this step"); }
            var got = r.TryGetProperty("lines", out var l) && l.ValueKind == JsonValueKind.Array
                ? l.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => Redact.Line(x.GetString()!)).ToArray()
                : [];
            var name = Path.GetFileName(path.TrimEnd('/'));
            return got.Length == 0 ? StepOutcome.Warn($"{name} is empty") : StepOutcome.Ok($"last {got.Length} lines of {name} (phones and emails hidden)", got);
        }

        async Task<StepOutcome> StorageCheck()
        {
            JsonElement r;
            try { r = await Helper.CallAsync("storage.check", null, 50_000); }
            catch (HelperException e) when (e.Message.Contains("unknown verb")) { return StepOutcome.Warn("the WSL helper on the PC is older than this step"); }
            bool ok = r.TryGetProperty("ok", out var o) && o.ValueKind == JsonValueKind.True;
            var msg = Str(r, "message") ?? (ok ? "enough free space" : "under the floor");
            return ok ? StepOutcome.Ok(msg) : StepOutcome.Warn(msg);
        }

        async Task<StepOutcome> StorageReport()
        {
            JsonElement r;
            try { r = await Helper.CallAsync("storage.report", null, 50_000); }
            catch (HelperException e) when (e.Message.Contains("unknown verb")) { return StepOutcome.Warn("the WSL helper on the PC is older than this step"); }
            var lines = r.TryGetProperty("lines", out var l) && l.ValueKind == JsonValueKind.Array
                ? l.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!).ToArray() : [];
            return StepOutcome.Ok(Str(r, "summary") ?? "report only: nothing was deleted", lines);
        }
    }

    /// Account room from an accounts snapshot (claude and codex). Room = 100
    /// minus the busiest usage window.
    internal static StepOutcome AccountsFrom(JsonElement root, long minRoomPct, bool report)
    {
        var lines = new List<string>();
        string? activeLine = null;
        bool activeTight = false;
        int roomy = 0;
        foreach (var provider in new[] { "claude", "codex" })
        {
            if (!root.TryGetProperty(provider, out var p) || p.ValueKind != JsonValueKind.Object) continue;
            if (!p.TryGetProperty("accounts", out var accts) || accts.ValueKind != JsonValueKind.Array) continue;
            foreach (var a in accts.EnumerateArray())
            {
                if (a.ValueKind != JsonValueKind.Object) continue;
                string label = a.TryGetProperty("label", out var l) && l.ValueKind == JsonValueKind.String ? l.GetString()! : "account";
                bool active = a.TryGetProperty("active", out var ac) && ac.ValueKind == JsonValueKind.True;
                bool signedIn = !(a.TryGetProperty("signedIn", out var si) && si.ValueKind == JsonValueKind.False);
                var windows = a.TryGetProperty("windows", out var w) && w.ValueKind == JsonValueKind.Array ? w.EnumerateArray().ToList() : [];
                double peak = windows.Select(x => x.TryGetProperty("pct", out var pc) && pc.TryGetDouble(out var d) ? d : 0).DefaultIfEmpty(0).Max();
                bool maxed = (a.TryGetProperty("maxed", out var mx) && mx.ValueKind == JsonValueKind.True) || peak >= 100;
                var parts = windows.Select(x =>
                {
                    var wl = x.TryGetProperty("label", out var wlv) && wlv.ValueKind == JsonValueKind.String ? wlv.GetString()
                           : x.TryGetProperty("key", out var k) && k.ValueKind == JsonValueKind.String ? k.GetString() : "usage";
                    var pct = x.TryGetProperty("pct", out var pc) && pc.TryGetDouble(out var d) ? d : 0;
                    return $"{wl} {pct:0}%";
                });
                var state = !signedIn ? "signed out" : maxed ? "maxed" : null;
                var line = $"{label}{(active ? " (active)" : "")}: " + (state ?? string.Join(" · ", parts));
                lines.Add(line);
                if (signedIn && !maxed && 100 - peak >= minRoomPct && !active) roomy++;
                if (active && provider == "claude")
                {
                    activeLine = $"{label} at {peak:0}%";
                    activeTight = maxed || 100 - peak < minRoomPct;
                }
            }
        }
        if (lines.Count == 0) return StepOutcome.Warn("the accounts snapshot lists no accounts");
        var detail = (activeLine ?? "no active Claude account") + $"; {roomy} other account{(roomy == 1 ? "" : "s")} with room";
        if (report) return StepOutcome.Ok(detail, lines.ToArray());
        if (activeTight && roomy == 0) return StepOutcome.Warn(detail + ": nothing to switch to", lines.ToArray());
        return StepOutcome.Ok(detail, lines.ToArray());
    }
}
