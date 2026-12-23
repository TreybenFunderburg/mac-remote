using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace WinRemote;

/// The Accounts page's link to the WSL helper (host-win/wsl/cwb-accounts).
///
/// The host starts `wsl.exe -d <distro> -e python3 <helper> serve` once and
/// keeps it: JSON lines on its stdin (requests) and stdout (events). If it
/// exits, it is started again after 1, 2, 4 ... 60 s.
///
/// The host is the gatekeeper: a request from the phone is accepted only on
/// an authenticated session, only with a known op and typed, bounded fields,
/// and is re-written with just those fields before the helper sees it. The
/// log gets the op name only; a pasted sign-in code is never logged.
///
/// Account switches and forceMove need the same Face ID proof as the
/// high-risk actions: switchAll, setActive, undoSwitch, answerSuggestion
/// with accept=true (each moves sessions or new tabs to another account),
/// and forceMove ("Move anyway": it stops a session in the middle of its
/// turn). The first request gets needsConfirm with a nonce; the retry must
/// carry HMAC(confirmKey, nonce, id, "accounts.<op>", params) (see
/// ConfirmProof and ProofParams for each op's params).
///
/// Every request that changes something (switchAll, forceMove, setActive ...)
/// gets a line in the host's audit log (Audit): who, op, fields, and the
/// helper's answer when it comes. A pasted sign-in code is written as its
/// length only. Per-session move results stay in the helper's moves.jsonl.
sealed partial class AccountsBridge : IDisposable
{
    public sealed record Options(string Distro, string HelperPath, string? ConfigPath);

    public const int MaxRequestBytes = 16 * 1024;
    public const int MaxHelperLine = 4 * 1024 * 1024;
    /// The action name the forceMove proof covers.
    public const string ForceMoveAction = "accounts.forceMove";
    /// How long a Face ID nonce stays valid (tests shorten it).
    internal static TimeSpan NonceLifetime = TimeSpan.FromSeconds(90);
    /// How long Dispose lets the helper finish on its own before it is killed.
    internal static TimeSpan ExitGrace = TimeSpan.FromSeconds(10);

    readonly byte[]? _confirmKey;
    readonly Dictionary<string, (byte[] nonce, string paramsKey, DateTime until)> _confirms = new();

    readonly Action<string> _log;
    readonly Func<ProcessStartInfo> _startInfo;
    readonly CancellationTokenSource _cts = new();
    readonly object _gate = new();
    Process? _proc;
    StreamWriter? _stdin;
    byte[]? _lastSnapshot;
    byte[]? _lastLinks;
    /// Requests sent to the helper whose answer is still to be audited, by id.
    readonly Dictionary<string, (string who, string op, Dictionary<string, object?> fields, long t0)> _audited = new();
    /// Ops that only read: not audited.
    static readonly HashSet<string> ReadOnlyOps = ["snapshot", "refresh", "moves"];

    /// The host's audit log, or null (tests).
    public Power.AuditLog? Audit { get; init; }

    /// Events for the phone: (message type, JSON payload).
    public event Action<MessageType, byte[]>? Outgoing;
    public byte[]? LastSnapshot => Volatile.Read(ref _lastSnapshot);
    public bool Running { get { lock (_gate) return _stdin is not null; } }

    /// `confirmKey` = ConfirmProof.DeriveKey(pairing key); without it the ops that need Face ID are refused.
    public AccountsBridge(Options opt, Action<string> log, Func<ProcessStartInfo>? startInfo = null, byte[]? confirmKey = null)
    {
        _log = log;
        _startInfo = startInfo ?? (() => DefaultStartInfo(opt));
        _confirmKey = confirmKey;
    }

    public static ProcessStartInfo DefaultStartInfo(Options o)
    {
        var psi = new ProcessStartInfo("wsl.exe")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false),
        };
        // ArgumentList: no joined command string, no shell quoting.
        foreach (var a in new[] { "-d", o.Distro, "-e", "python3", o.HelperPath }) psi.ArgumentList.Add(a);
        if (!string.IsNullOrEmpty(o.ConfigPath)) { psi.ArgumentList.Add("--config"); psi.ArgumentList.Add(o.ConfigPath); }
        psi.ArgumentList.Add("serve");
        return psi;
    }

    public void Start() => _ = Task.Run(SuperviseAsync);

    async Task SuperviseAsync()
    {
        int backoff = 1;
        while (!_cts.IsCancellationRequested)
        {
            var started = Environment.TickCount64;
            try { await RunOnceAsync(); }
            catch (Exception e) { _log($"[accounts] helper failed to start: {e.GetType().Name}: {e.Message}"); }
            if (_cts.IsCancellationRequested) break;
            if (Environment.TickCount64 - started > 60_000) backoff = 1;
            _log($"[accounts] helper stopped; starting it again in {backoff} s");
            try { await Task.Delay(backoff * 1000, _cts.Token); } catch (OperationCanceledException) { break; }
            backoff = Math.Min(60, backoff * 2);
        }
    }

    async Task RunOnceAsync()
    {
        using var p = Process.Start(_startInfo()) ?? throw new InvalidOperationException("no process");
        p.StandardInput.AutoFlush = true;
        lock (_gate) { _proc = p; _stdin = p.StandardInput; }
        _log($"[accounts] helper started (pid {p.Id})");
        var err = Task.Run(async () =>
        {
            string? line;
            while ((line = await p.StandardError.ReadLineAsync()) is not null)
                _log(line.Length > 500 ? line[..500] : line);
        });
        string? l;
        while ((l = await p.StandardOutput.ReadLineAsync(_cts.Token)) is not null)
        {
            if (l.Length > MaxHelperLine) continue;
            OnHelperLine(l);
        }
        lock (_gate) { _stdin = null; _proc = null; }
        try { await p.WaitForExitAsync(_cts.Token); } catch (OperationCanceledException) { }
        try { await err; } catch { }
        _log($"[accounts] helper exited ({(p.HasExited ? p.ExitCode.ToString() : "?")})");
    }

    internal void OnHelperLine(string line)
    {
        var m = MapHelperLine(line);
        if (m is null) return;
        var (type, payload) = m.Value;
        if (type == MessageType.AccountsSnapshot) Volatile.Write(ref _lastSnapshot, payload);
        if (type == MessageType.AccountsRemoteLinks) Volatile.Write(ref _lastLinks, payload);
        if (type == MessageType.AccountsReply) AuditReply(line);
        Outgoing?.Invoke(type, payload);
    }

    /// One helper output line -> the message the phone gets (the JSON is sent
    /// as is). Null for lines the phone doesn't need (hello) or bad lines.
    public static (MessageType type, byte[] payload)? MapHelperLine(string line)
    {
        JsonNode? n;
        try { n = JsonNode.Parse(line); } catch (JsonException) { return null; }
        if (n is not JsonObject o || o["type"] is not JsonValue tv || !tv.TryGetValue<string>(out var t)) return null;
        MessageType? mt = t switch
        {
            "snapshot" => MessageType.AccountsSnapshot,
            "reply" => MessageType.AccountsReply,
            "switch" => MessageType.AccountsSwitch,
            "signIn" => MessageType.AccountsSignIn,
            "alert" => MessageType.AccountsAlert,
            "remoteLinks" => MessageType.AccountsRemoteLinks,
            "log" => MessageType.AccountsLog,
            "banner" => MessageType.AccountsBanner,
            _ => null,
        };
        return mt is null ? null : (mt.Value, Encoding.UTF8.GetBytes(line));
    }

    bool Send(string line)
    {
        lock (_gate)
        {
            if (_stdin is null) return false;
            try { _stdin.WriteLine(line); return true; }
            catch (IOException) { return false; }
            catch (ObjectDisposedException) { return false; }
        }
    }

    /// A message from an authenticated session. `reply` sends to that session;
    /// `who` names it in the audit log.
    public void Handle(MessageType type, byte[] payload, Action<MessageType, byte[]> reply, string who = "phone")
    {
        switch (type)
        {
            case MessageType.AccountsSubscribe:
                if (payload.Length >= 1 && payload[0] == 1)
                {
                    if (LastSnapshot is { } snap) reply(MessageType.AccountsSnapshot, snap);
                    if (Volatile.Read(ref _lastLinks) is { } links) reply(MessageType.AccountsRemoteLinks, links);
                    else if (!Running) reply(MessageType.AccountsSnapshot, Unavailable("the accounts helper is starting or down"));
                    Send("{\"id\":\"subscribe\",\"op\":\"snapshot\"}");
                }
                break;
            case MessageType.AccountsRequest:
                if (!TryValidateRequest(payload, out var line, out var op, out var id, out var error))
                {
                    _log($"[accounts] request refused: {error}");
                    if (op is null || !ReadOnlyOps.Contains(op)) AuditWrite(who, id, op ?? "?", new(), "refused", error);
                    reply(MessageType.AccountsReply, ErrorReply(id, op, error!));
                    break;
                }
                var fields = AuditFields(line);
                if (NeedsProof(op!, line) && !CheckProof(op!, ref line, id, reply, who, fields)) break;
                _log($"[accounts] request {op}");
                bool audited = !ReadOnlyOps.Contains(op!);
                if (audited && id is not null)
                    lock (_audited)
                    {
                        // Bounded: answers that never came are dropped (oldest first).
                        if (_audited.Count >= 200) _audited.Remove(_audited.MinBy(kv => kv.Value.t0).Key);
                        _audited[id] = (who, op!, fields, Environment.TickCount64);
                    }
                if (!Send(line))
                {
                    if (audited)
                    {
                        if (id is not null) lock (_audited) _audited.Remove(id);
                        AuditWrite(who, id, op!, fields, "failed", "the accounts helper is not running");
                    }
                    reply(MessageType.AccountsReply, ErrorReply(id, op, "the accounts helper is not running"));
                }
                else if (audited && id is null) AuditWrite(who, null, op!, fields, "sent", null);
                break;
            case MessageType.AccountsSignInInput:
                if (!TryValidateSignInInput(payload, out var input, out var err2))
                {
                    _log($"[accounts] sign-in input refused: {err2}");
                    reply(MessageType.AccountsReply, ErrorReply(null, "signInInput", err2!));
                    break;
                }
                _log("[accounts] sign-in input passed on (not logged)");
                var sent = Send(input);
                using (var d = JsonDocument.Parse(input))
                    AuditWrite(who, null, "signInInput", new() { ["signInId"] = d.RootElement.GetProperty("signInId").GetString(),
                        ["text"] = $"<{d.RootElement.GetProperty("text").GetString()!.Length} chars>" },
                        sent ? "sent" : "failed", sent ? null : "the accounts helper is not running");
                if (!sent) reply(MessageType.AccountsReply, ErrorReply(null, "signInInput", "the accounts helper is not running"));
                break;
        }
    }

    // ---- Face ID proof for account switches and forceMove --------------------

    /// Does this (validated) request need the Face ID proof?
    public static bool NeedsProof(string op, string line)
    {
        if (op is "forceMove" or "switchAll" or "setActive" or "undoSwitch") return true;
        if (op != "answerSuggestion") return false;
        return JsonNode.Parse(line) is JsonObject o && o["accept"] is JsonValue v && v.TryGetValue<bool>(out var b) && b;
    }

    static string ProofSummary(string op) => op switch
    {
        "forceMove" => "Move anyway: the session stops in the middle of its turn, and its background tasks end.",
        "setActive" => "New sessions start on this account.",
        "undoSwitch" => "Every session moves back to the account it was on before.",
        _ => "Every session moves to the other account as soon as it is idle.",
    };

    static string ProofName(string op) => op switch
    {
        "forceMove" => "Move anyway",
        "setActive" => "Changing the account",
        "undoSwitch" => "Switching back",
        _ => "Switching accounts",
    };

    /// False = answered here (needsConfirm or refused); true = proof checked,
    /// `line` re-written without nonce and proof.
    bool CheckProof(string op, ref string line, string? id, Action<MessageType, byte[]> reply, string who = "phone",
        Dictionary<string, object?>? fields = null)
    {
        var o = (JsonObject)JsonNode.Parse(line)!;
        string? nonceHex = (string?)o["nonce"], proofHex = (string?)o["proof"];
        o.Remove("nonce"); o.Remove("proof");
        if (_confirmKey is null) { reply(MessageType.AccountsReply, ErrorReply(id, op, $"{ProofName(op)} needs Face ID, and this host has no confirm key")); return false; }
        if (id is null) { reply(MessageType.AccountsReply, ErrorReply(null, op, $"{ProofName(op)} needs a request id")); return false; }
        var canonical = ProofParams(op, o);
        string paramsKey = string.Join("\n", canonical.Select(kv => kv.Key + "=" + kv.Value));
        if (proofHex is null)
        {
            var nonce = RandomNumberGenerator.GetBytes(32);
            lock (_confirms)
            {
                var now = DateTime.UtcNow;
                foreach (var stale in _confirms.Where(kv => kv.Value.until <= now).Select(kv => kv.Key).ToList()) _confirms.Remove(stale);
                _confirms[id] = (nonce, paramsKey, now + NonceLifetime);
            }
            reply(MessageType.AccountsReply, Encoding.UTF8.GetBytes(new JsonObject
            {
                ["type"] = "reply", ["id"] = id, ["op"] = op, ["ok"] = false, ["needsConfirm"] = true,
                ["nonce"] = Convert.ToHexStringLower(nonce),
                ["summary"] = ProofSummary(op),
            }.ToJsonString()));
            return false;
        }
        (byte[] nonce, string paramsKey, DateTime until) pending;
        bool found;
        lock (_confirms) found = _confirms.Remove(id, out pending);
        byte[] proof, given;
        try { proof = Convert.FromHexString(proofHex); given = Convert.FromHexString(nonceHex ?? ""); }
        catch (FormatException) { proof = []; given = []; }
        bool ok = found && pending.until > DateTime.UtcNow && pending.paramsKey == paramsKey
                  && CryptographicOperations.FixedTimeEquals(given, pending.nonce)
                  && ConfirmProof.Verify(_confirmKey, pending.nonce, id, "accounts." + op, canonical, proof);
        if (!ok)
        {
            _log($"[accounts] {op}: Face ID proof refused");
            AuditWrite(who, id, op, fields ?? new(), "refused", found ? "bad or expired proof" : "no confirmation pending");
            reply(MessageType.AccountsReply, ErrorReply(id, op, found ? "confirmation refused (bad or expired proof)" : "no confirmation pending for this id"));
            return false;
        }
        line = o.ToJsonString();
        return true;
    }

    // ---- audit ----------------------------------------------------------------

    /// The request's fields for the audit line (no op, id, nonce or proof).
    static Dictionary<string, object?> AuditFields(string line)
    {
        var d = new Dictionary<string, object?>();
        if (JsonNode.Parse(line) is not JsonObject o) return d;
        foreach (var (k, v) in o)
        {
            if (k is "op" or "id" or "nonce" or "proof") continue;
            d[k] = v switch
            {
                JsonValue jv when jv.TryGetValue<string>(out var str) => str,
                JsonValue jv when jv.TryGetValue<bool>(out var b) => b,
                JsonValue jv when jv.TryGetValue<long>(out var n) => n,
                _ => v?.ToJsonString(),
            };
        }
        return d;
    }

    void AuditWrite(string who, string? id, string op, Dictionary<string, object?> fields, string state, string? error, long ms = 0)
    {
        try { Audit?.Write(who, id ?? "", "accounts." + op, fields, null, state, error, ms); }
        catch (Exception e) { _log($"[accounts] audit write failed: {e.GetType().Name}"); }
    }

    /// The helper answered a request: its audit line, with the result.
    void AuditReply(string line)
    {
        if (Audit is null) return;
        string? id; bool ok; string? error;
        try
        {
            using var d = JsonDocument.Parse(line);
            var r = d.RootElement;
            id = r.TryGetProperty("id", out var i) && i.ValueKind == JsonValueKind.String ? i.GetString() : null;
            ok = r.TryGetProperty("ok", out var k) && k.ValueKind == JsonValueKind.True;
            error = r.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null;
        }
        catch (JsonException) { return; }
        if (id is null) return;
        (string who, string op, Dictionary<string, object?> fields, long t0) p;
        lock (_audited) if (!_audited.Remove(id, out p)) return;
        AuditWrite(p.who, id, p.op, p.fields, ok ? "done" : "failed", error, Environment.TickCount64 - p.t0);
    }

    /// The params the forceMove proof covers.
    public static SortedDictionary<string, string> ForceMoveParams(JsonObject o) => ProofParams("forceMove", o);

    /// The params each op's proof covers: always the provider, plus
    /// forceMove: sessionId; switchAll: target ("" = the best account);
    /// setActive: account; answerSuggestion: accept ("true").
    public static SortedDictionary<string, string> ProofParams(string op, JsonObject o)
    {
        var d = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["provider"] = (string?)o["provider"] ?? "" };
        switch (op)
        {
            case "forceMove": d["sessionId"] = (string?)o["sessionId"] ?? ""; break;
            case "switchAll": d["target"] = (string?)o["target"] ?? ""; break;
            case "setActive": d["account"] = (string?)o["account"] ?? ""; break;
            case "answerSuggestion": d["accept"] = "true"; break;
        }
        return d;
    }

    /// Pending forceMove confirmations (tests).
    internal int PendingConfirms { get { lock (_confirms) return _confirms.Count; } }

    // ---- validation -------------------------------------------------------

    [GeneratedRegex("^[A-Za-z0-9_-]{1,64}$")] private static partial Regex RequestId();
    [GeneratedRegex("^[a-z0-9][a-z0-9_-]{0,39}$")] private static partial Regex AccountId();
    [GeneratedRegex("^[0-9A-Fa-f-]{8,64}$")] private static partial Regex SessionId();
    [GeneratedRegex("^[0-9a-f]{1,32}$")] private static partial Regex SignInId();
    [GeneratedRegex("^[0-9a-f]{64}$")] private static partial Regex Hex32();

    enum F { Provider, Account, Target, Accept, SessionId, Mode, Threshold, PreArm, Label, SignInId, N, Nonce, Proof, IdleWait, Order, RoomFloor, Pin }

    static readonly Dictionary<string, (F[] required, F[] optional)> Ops = new()
    {
        ["snapshot"] = ([], []),
        ["refresh"] = ([], []),
        ["setActive"] = ([F.Provider, F.Account], [F.Nonce, F.Proof]),
        ["switchAll"] = ([F.Provider], [F.Target, F.Nonce, F.Proof]),
        ["answerSuggestion"] = ([F.Provider, F.Accept], [F.Nonce, F.Proof]),
        ["cancelSwitch"] = ([F.Provider], []),
        ["forceMove"] = ([F.Provider, F.SessionId], [F.Nonce, F.Proof]),
        ["undoSwitch"] = ([F.Provider], [F.Nonce, F.Proof]),
        ["setAutoSwitch"] = ([F.Provider], [F.Mode, F.Threshold, F.PreArm, F.IdleWait, F.RoomFloor, F.Pin]),
        ["setOrder"] = ([F.Provider, F.Order], []),
        ["prearm"] = ([F.Provider, F.Account], []),
        ["rename"] = ([F.Provider, F.Account, F.Label], []),
        ["signIn"] = ([F.Provider, F.Account], []),
        ["signInCancel"] = ([F.SignInId], []),
        ["moves"] = ([], [F.N]),
        ["log"] = ([], [F.N]),
    };

    static string Key(F f) => f switch
    {
        F.Provider => "provider", F.Account => "account", F.Target => "target", F.Accept => "accept",
        F.SessionId => "sessionId", F.Mode => "mode", F.Threshold => "threshold", F.PreArm => "preArm",
        F.Label => "label", F.SignInId => "signInId", F.N => "n", F.Nonce => "nonce", F.Proof => "proof",
        F.IdleWait => "idleWaitMinutes", F.Order => "order", F.RoomFloor => "roomFloor", F.Pin => "pin", _ => throw new ArgumentOutOfRangeException(nameof(f)),
    };

    static bool Str(JsonNode? n, out string s)
    {
        s = "";
        return n is JsonValue v && v.TryGetValue(out s!) && s is not null;
    }

    static bool Int(JsonNode? n, int lo, int hi, out int value)
    {
        value = 0;
        if (n is not JsonValue v) return false;
        if (v.TryGetValue<int>(out value)) return value >= lo && value <= hi;
        if (v.TryGetValue<double>(out var d) && d == Math.Floor(d)) { value = (int)d; return d >= lo && d <= hi; }
        return false;
    }

    static string? CheckField(F f, JsonNode? n, JsonObject outObj)
    {
        string key = Key(f);
        switch (f)
        {
            case F.Provider:
                if (!Str(n, out var p) || (p != "claude" && p != "codex")) return "provider must be claude or codex";
                outObj[key] = p; return null;
            case F.Account or F.Target:
                if (!Str(n, out var a) || !AccountId().IsMatch(a)) return $"{key} is not an account id";
                outObj[key] = a; return null;
            case F.Accept:
                if (n is not JsonValue bv || !bv.TryGetValue<bool>(out var b)) return "accept must be true or false";
                outObj[key] = b; return null;
            case F.SessionId:
                if (!Str(n, out var sid) || !SessionId().IsMatch(sid)) return "sessionId is not a session id";
                outObj[key] = sid; return null;
            case F.Mode:
                if (!Str(n, out var m) || (m != "ask" && m != "auto" && m != "off")) return "mode must be ask, auto or off";
                outObj[key] = m; return null;
            case F.Threshold or F.PreArm:
                if (!Int(n, 50, 100, out var v)) return $"{key} must be a whole number from 50 to 100";
                outObj[key] = v; return null;
            case F.Label:
                if (!Str(n, out var l) || l.Trim().Length is 0 or > 40 || l.Contains('@') || l.Any(char.IsControl))
                    return "label must be 1-40 characters and not an email";
                outObj[key] = l.Trim(); return null;
            case F.SignInId:
                if (!Str(n, out var si) || !SignInId().IsMatch(si)) return "signInId is not a sign-in id";
                outObj[key] = si; return null;
            case F.N:
                if (!Int(n, 1, 500, out var c)) return "n must be 1-500";
                outObj[key] = c; return null;
            case F.Nonce or F.Proof:
                if (!Str(n, out var h) || !Hex32().IsMatch(h)) return $"{key} must be 64 lowercase hex digits";
                outObj[key] = h; return null;
            case F.IdleWait:
                if (!Int(n, 1, 60, out var w)) return "idleWaitMinutes must be a whole number from 1 to 60";
                outObj[key] = w; return null;
            case F.RoomFloor:
                if (!Int(n, 0, 50, out var rf)) return "roomFloor must be a whole number from 0 to 50";
                outObj[key] = rf; return null;
            case F.Pin:
                // "" clears the pin (the helper takes null).
                if (!Str(n, out var pin) || (pin.Length > 0 && !AccountId().IsMatch(pin))) return "pin is not an account id";
                outObj[key] = pin.Length == 0 ? null : pin; return null;
            case F.Order:
                if (n is not JsonArray arr || arr.Count is 0 or > 32) return "order must list 1-32 account ids";
                var ids = new JsonArray();
                var seen = new HashSet<string>();
                foreach (var item in arr)
                {
                    if (!Str(item, out var oid) || !AccountId().IsMatch(oid)) return "order must list account ids";
                    if (!seen.Add(oid)) return "order lists an account twice";
                    ids.Add(oid);
                }
                outObj[key] = ids; return null;
        }
        return "unknown field";
    }

    /// Validates an accountsRequest and re-writes it with only the allowed
    /// fields. `op` and `id` are set when they could be read (for the reply).
    public static bool TryValidateRequest(ReadOnlySpan<byte> json, out string line, out string? op, out string? id,
        out string? error)
    {
        line = ""; op = null; id = null; error = null;
        if (json.Length > MaxRequestBytes) { error = "request too large"; return false; }
        JsonObject o;
        try
        {
            if (JsonNode.Parse(json) is not JsonObject parsed) { error = "request is not a JSON object"; return false; }
            o = parsed;
        }
        catch (JsonException) { error = "request is not JSON"; return false; }
        if (o["id"] is not null)
        {
            if (!Str(o["id"], out var rid) || !RequestId().IsMatch(rid)) { error = "id must be 1-64 letters, digits, - or _"; return false; }
            id = rid;
        }
        if (!Str(o["op"], out var opName) || !Ops.TryGetValue(opName, out var spec)) { error = "unknown op"; return false; }
        op = opName;
        var outObj = new JsonObject { ["op"] = opName };
        if (id is not null) outObj["id"] = id;
        var allowed = new HashSet<string> { "id", "op" };
        foreach (var f in spec.required)
        {
            allowed.Add(Key(f));
            if (o[Key(f)] is null) { error = $"{Key(f)} is required"; return false; }
            if (CheckField(f, o[Key(f)], outObj) is { } e) { error = e; return false; }
        }
        foreach (var f in spec.optional)
        {
            allowed.Add(Key(f));
            if (o[Key(f)] is null) continue;
            if (CheckField(f, o[Key(f)], outObj) is { } e) { error = e; return false; }
        }
        foreach (var kv in o)
            if (!allowed.Contains(kv.Key)) { error = $"unexpected field {kv.Key}"; return false; }
        if (opName is "switchAll" or "undoSwitch") outObj["initiator"] = "phone";
        line = outObj.ToJsonString();
        return true;
    }

    /// {signInId, text}: the text is a pasted code, bounded and without
    /// control characters, passed on as a signInInput request.
    public static bool TryValidateSignInInput(ReadOnlySpan<byte> json, out string line, out string? error)
    {
        line = ""; error = null;
        if (json.Length > 4096) { error = "input too large"; return false; }
        JsonObject o;
        try
        {
            if (JsonNode.Parse(json) is not JsonObject parsed) { error = "input is not a JSON object"; return false; }
            o = parsed;
        }
        catch (JsonException) { error = "input is not JSON"; return false; }
        if (!Str(o["signInId"], out var sid) || !SignInId().IsMatch(sid)) { error = "signInId is not a sign-in id"; return false; }
        if (!Str(o["text"], out var text) || text.Trim().Length is 0 or > 2048 || text.Any(char.IsControl))
        { error = "the code must be 1-2048 characters on one line"; return false; }
        if (o.Count != 2) { error = "unexpected field"; return false; }
        line = new JsonObject { ["op"] = "signInInput", ["signInId"] = sid, ["text"] = text.Trim() }.ToJsonString();
        return true;
    }

    public static byte[] Unavailable(string why) =>
        Encoding.UTF8.GetBytes(new JsonObject { ["type"] = "snapshot", ["v"] = 1, ["available"] = false, ["error"] = why }.ToJsonString());

    public static byte[] ErrorReply(string? id, string? op, string error) =>
        Encoding.UTF8.GetBytes(new JsonObject { ["type"] = "reply", ["id"] = id, ["op"] = op, ["ok"] = false, ["error"] = error }.ToJsonString());

    public void Dispose()
    {
        _cts.Cancel();
        lock (_gate)
        {
            // End of input asks the helper to stop. A move that has already
            // stopped its session runs in its own detached process in WSL
            // (cwb-accounts move-one), so even the kill below never leaves a
            // session down; the grace only lets the helper exit cleanly.
            try { _stdin?.Close(); } catch { }
            try { if (_proc is { HasExited: false }) _proc.WaitForExit((int)ExitGrace.TotalMilliseconds); } catch { }
            try { if (_proc is { HasExited: false }) _proc.Kill(entireProcessTree: true); } catch { }
        }
    }
}
