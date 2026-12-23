// Power-tools steps for Probe (--actions <file>), one JSON object per line:
//   {"subscribe": ["status","sessions"]}            statusSubscribe on
//   {"sleep": 2}
//   {"waitSession": {"name": "x", "status": "waiting"}, "timeout": 60}
//   {"print": "status"} | {"print": "sessions"} | {"print": "catalog"}
//   {"id": "a1", "action": "claude.new", "params": {...}, "confirm": true,
//    "prove": true | "bad" | false, "expect": "done" | "failed" | "needsConfirm", "timeout": 60}
// A string param "@<session name>.<field>" takes that field from the latest
// sessionList entry with that name (e.g. "@test1.ref", "@test1.statusUpdatedAt").
// "noWait": true sends the action and goes on; {"waitId": "a1", "expect": ...}
// waits for its end later. "error": "text" = the error must contain it.
// "prove": true answers needsConfirm with the Face ID proof computed from the
// pairing key (what the phone does after Face ID); "bad" sends a wrong one.
// Proof test knobs: "proveAction", "proveId", "proveParams", "proveNonce" prove
// something else than was asked; "proveDelay": <s> waits before answering (past
// the nonce lifetime); "replay": true sends the same request again and fails if
// it runs twice. Accounts steps take "proveAction", "proveSessionId",
// "proveDelay" and "replay" too.
// Accounts (0x60-0x6F):
//   {"accountsSubscribe": true}                     accountsSubscribe on (a snapshot follows)
//   {"waitAccounts": {"provider": "claude", "count": 2}, "timeout": 30}
//   {"accounts": {"id": "q1", "op": "forceMove", "provider": "claude", "sessionId": "..."},
//    "prove": true | "bad" | false, "expect": "ok" | "error" | "needsConfirm", "error": "text it must contain"}
// Session names and paths are printed only with --show-names.

using System.Text.Json;
using System.Text.Json.Nodes;
using WinRemote;

sealed class ControlScript(byte[] pairingKey, Func<MessageType, byte[], Task> send, bool showNames)
{
    readonly byte[] _confirmKey = ConfirmProof.DeriveKey(pairingKey);
    readonly object _lock = new();
    JsonElement? _sessions, _status, _catalog, _accounts;
    readonly Dictionary<string, List<JsonElement>> _updates = new();
    readonly Dictionary<string, List<JsonElement>> _replies = new();
    readonly SemaphoreSlim _signal = new(0);
    public int Failures { get; private set; }
    (string nonce, string proof) _lastProof;
    public string LastNonce { get { lock (_lock) return _lastProof.nonce ?? ""; } }

    static string Now => DateTime.Now.ToString("HH:mm:ss.fff");

    public void OnMessage(MessageType type, byte[] p)
    {
        JsonElement e;
        try { e = JsonDocument.Parse(p).RootElement.Clone(); } catch (JsonException) { return; }
        lock (_lock)
        {
            switch (type)
            {
                case MessageType.ActionCatalog:
                    _catalog = e;
                    Console.WriteLine($"{Now} actionCatalog: {e.GetProperty("actions").GetArrayLength()} actions, accounts {e.GetProperty("accounts").GetArrayLength()}, dirs {e.GetProperty("dirs").GetArrayLength()}");
                    break;
                case MessageType.StatusSnapshot:
                    if (_status is null) Console.WriteLine($"{Now} statusSnapshot: {Summ(e)}");
                    _status = e;
                    break;
                case MessageType.SessionList:
                    _sessions = e;
                    Console.WriteLine($"{Now} sessionList: wsl {e.GetProperty("wsl").GetString()}, claude {Count(e, "claude")} ({Statuses(e)}), codex {Count(e, "codex")}");
                    break;
                case MessageType.DisplayInfo:
                    Console.WriteLine($"{Now} displayInfo: {e.GetRawText()}");
                    break;
                case MessageType.AccountsSnapshot:
                    _accounts = e;
                    Console.WriteLine($"{Now} accountsSnapshot: {AccountsSumm(e)}");
                    break;
                case MessageType.AccountsReply:
                    var rid = e.TryGetProperty("id", out var ri) && ri.ValueKind == JsonValueKind.String ? ri.GetString() ?? "" : "";
                    if (!_replies.TryGetValue(rid, out var rl)) _replies[rid] = rl = [];
                    rl.Add(e);
                    Console.WriteLine($"{Now} accountsReply {rid}: ok {e.GetProperty("ok")}" +
                                      (e.TryGetProperty("needsConfirm", out var nc) ? $", needsConfirm {nc}" : "") +
                                      (e.TryGetProperty("error", out var er) ? $", error: {er.GetString()}" : ""));
                    break;
                case MessageType.AccountsSwitch or MessageType.AccountsSignIn or MessageType.AccountsAlert or MessageType.AccountsBanner:
                    Console.WriteLine($"{Now} {type}: {(e.TryGetProperty("state", out var stt) ? stt.ToString() : e.TryGetProperty("kind", out var k) ? k.ToString() : "")}");
                    break;
                case MessageType.ActionUpdate:
                    var id = e.TryGetProperty("id", out var i) ? i.GetString() ?? "" : "";
                    if (!_updates.TryGetValue(id, out var list)) _updates[id] = list = [];
                    list.Add(e);
                    Console.WriteLine($"{Now} actionUpdate {id}: {Brief(e)}");
                    break;
            }
        }
        _signal.Release();
    }

    static string AccountsSumm(JsonElement e)
    {
        if (e.TryGetProperty("available", out var av) && av.ValueKind == JsonValueKind.False)
            return "not available: " + (e.TryGetProperty("error", out var er) ? er.GetString() : "?");
        string One(string p)
        {
            if (!e.TryGetProperty(p, out var x) || x.ValueKind != JsonValueKind.Object) return $"{p} none";
            var cards = x.GetProperty("accounts").EnumerateArray().Select(a =>
            {
                string w = string.Join("/", a.GetProperty("windows").EnumerateArray().Select(win => $"{win.GetProperty("key").GetString()} {win.GetProperty("pct").GetDouble():0}%"));
                return $"{a.GetProperty("label").GetString()}[{a.GetProperty("chip").GetString()}{(a.GetProperty("active").GetBoolean() ? ",active" : "")}{(w.Length > 0 ? "," + w : "")},sessions {a.GetProperty("sessions")}]";
            });
            return $"{p} {string.Join(" ", cards)}";
        }
        return One("claude") + "; " + One("codex");
    }

    int AccountCount(string provider)
    {
        lock (_lock)
            return _accounts is { } a && a.TryGetProperty(provider, out var p) && p.ValueKind == JsonValueKind.Object
                ? p.GetProperty("accounts").GetArrayLength() : -1;
    }

    async Task<JsonElement?> WaitReply(string id, double timeout)
    {
        var until = DateTime.UtcNow.AddSeconds(timeout);
        int seen;
        lock (_lock) seen = _replies.TryGetValue(id, out var l0) ? l0.Count : 0;
        while (DateTime.UtcNow < until)
        {
            lock (_lock)
                if (_replies.TryGetValue(id, out var list) && list.Count > seen) return list[seen];
            await _signal.WaitAsync(TimeSpan.FromMilliseconds(250));
        }
        return null;
    }

    static int Count(JsonElement e, string k) => e.TryGetProperty(k, out var a) && a.ValueKind == JsonValueKind.Array ? a.GetArrayLength() : 0;

    static string Statuses(JsonElement e)
    {
        if (!e.TryGetProperty("claude", out var a) || a.ValueKind != JsonValueKind.Array) return "";
        return string.Join(" ", a.EnumerateArray().GroupBy(s => s.GetProperty("status").GetString()).Select(g => $"{g.Key}={g.Count()}"));
    }

    static string Summ(JsonElement s)
    {
        var pc = s.GetProperty("pc");
        string Disk() => string.Join(" ", s.GetProperty("disks").EnumerateArray().Select(d => $"{d.GetProperty("drive").GetString()} {d.GetProperty("freeBytes").GetInt64() >> 30} GiB free"));
        var wsl = s.GetProperty("wsl");
        string wslText = wsl.GetProperty("state").GetString() ?? "?";
        if (wsl.TryGetProperty("stats", out var st) && st.ValueKind == JsonValueKind.Object && st.TryGetProperty("rootFreeBytes", out var rf))
            wslText += $", / {rf.GetInt64() >> 30} GiB free, mode {(st.TryGetProperty("mode", out var m) ? m.GetString() : "?")}";
        return $"cpu {pc.GetProperty("cpuPercent")}%, ram {pc.GetProperty("ramUsedBytes").GetInt64() >> 30}/{pc.GetProperty("ramTotalBytes").GetInt64() >> 30} GiB, " +
               $"locked {pc.GetProperty("locked")}, {Disk()}, wsl {wslText}, storageOk {(s.TryGetProperty("storageOk", out var ok) ? ok.ToString() : "?")}, alerts {s.GetProperty("alerts").GetArrayLength()}";
    }

    string Brief(JsonElement u)
    {
        var state = u.GetProperty("state").GetString();
        var parts = new List<string> { state ?? "?" };
        if (u.TryGetProperty("error", out var err)) parts.Add("error: " + err.GetString());
        if (u.TryGetProperty("summary", out var sum)) parts.Add("summary: " + sum.GetString());
        if (u.TryGetProperty("lines", out var lines)) parts.Add($"{lines.GetArrayLength()} line(s)" + (showNames ? ": " + string.Join(" | ", lines.EnumerateArray().Select(l => l.GetString())) : ""));
        if (u.TryGetProperty("result", out var res))
        {
            var text = res.GetRawText();
            if (!showNames && res.ValueKind == JsonValueKind.Object)
            {
                var keys = res.EnumerateObject().Select(p => p.Value.ValueKind is JsonValueKind.Number or JsonValueKind.True or JsonValueKind.False
                    || p.Name is "route" or "dryRun" or "would" or "tmux" ? $"{p.Name}={p.Value.GetRawText()}" : $"{p.Name}=<{p.Value.ValueKind}>");
                text = "{" + string.Join(", ", keys) + "}";
            }
            parts.Add("result " + (text.Length > 300 ? text[..300] + "..." : text));
        }
        return string.Join("; ", parts);
    }

    JsonElement? FindSession(string name)
    {
        lock (_lock)
        {
            if (_sessions is not { } s || !s.TryGetProperty("claude", out var a)) return null;
            foreach (var x in a.EnumerateArray()) if (x.GetProperty("name").GetString() == name) return x;
            return null;
        }
    }

    JsonNode? Resolve(JsonNode? node)
    {
        if (node is JsonObject o)
        {
            var copy = new JsonObject();
            foreach (var kv in o) copy[kv.Key] = Resolve(kv.Value);
            return copy;
        }
        if (node is JsonValue v && v.TryGetValue<string>(out var s) && s.StartsWith('@') && s.LastIndexOf('.') > 1)
        {
            int dot = s.LastIndexOf('.');
            var sess = FindSession(s[1..dot]) ?? throw new InvalidOperationException($"no session named {s[1..dot]} in the list");
            return JsonNode.Parse(sess.GetProperty(s[(dot + 1)..]).GetRawText());
        }
        return node?.DeepClone();
    }

    async Task<JsonElement?> WaitUpdate(string id, Func<JsonElement, bool> match, double timeout)
    {
        var until = DateTime.UtcNow.AddSeconds(timeout);
        int seen = 0;
        while (DateTime.UtcNow < until)
        {
            lock (_lock)
            {
                if (_updates.TryGetValue(id, out var list))
                    for (; seen < list.Count; seen++) if (match(list[seen])) return list[seen];
            }
            await _signal.WaitAsync(TimeSpan.FromMilliseconds(250));
        }
        return null;
    }

    static bool Terminal(JsonElement u) => u.GetProperty("state").GetString() is "done" or "failed" or "needsConfirm";

    public async Task RunAsync(string[] lines)
    {
        foreach (var raw in lines)
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith('#')) continue;
            var step = JsonNode.Parse(line)!.AsObject();
            if (step["subscribe"] is JsonArray sections)
            {
                await send(MessageType.StatusSubscribe, JsonSerializer.SerializeToUtf8Bytes(new { on = true, sections = sections.Select(x => x!.GetValue<string>()) }));
                Console.WriteLine($"{Now} subscribed: {sections.ToJsonString()}");
                continue;
            }
            if (step["sleep"] is JsonValue sl) { await Task.Delay(TimeSpan.FromSeconds(sl.GetValue<double>())); continue; }
            if (step["accountsSubscribe"] is JsonValue asub)
            {
                await send(MessageType.AccountsSubscribe, [(byte)(asub.GetValue<bool>() ? 1 : 0)]);
                Console.WriteLine($"{Now} accounts subscribed");
                continue;
            }
            if (step["waitAccounts"] is JsonObject wa)
            {
                string prov = wa["provider"]!.GetValue<string>();
                int want = wa["count"]?.GetValue<int>() ?? 1;
                var until = DateTime.UtcNow.AddSeconds(step["timeout"]?.GetValue<double>() ?? 30);
                while (DateTime.UtcNow < until && AccountCount(prov) < want) await _signal.WaitAsync(TimeSpan.FromMilliseconds(500));
                int have = AccountCount(prov);
                if (have >= want) Console.WriteLine($"{Now} ok   waitAccounts: {prov} has {have} account(s)");
                else { Console.WriteLine($"{Now} FAIL waitAccounts: {prov} has {have}, wanted {want}"); Failures++; }
                continue;
            }
            if (step["accounts"] is JsonObject areq)
            {
                string aid = areq["id"]!.GetValue<string>();
                double atmo = step["timeout"]?.GetValue<double>() ?? 30;
                await send(MessageType.AccountsRequest, JsonSerializer.SerializeToUtf8Bytes(areq));
                var r = await WaitReply(aid, atmo);
                var aprove = step["prove"];
                if (r is { } rr && rr.TryGetProperty("needsConfirm", out var nce) && nce.ValueKind == JsonValueKind.True && aprove is not null
                    && !(aprove is JsonValue apv && apv.TryGetValue<bool>(out var ab) && !ab))
                {
                    var nonce = Convert.FromHexString(rr.GetProperty("nonce").GetString()!);
                    var canonical = new SortedDictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["provider"] = (string?)areq["provider"] ?? "", ["sessionId"] = (string?)areq["sessionId"] ?? "",
                    };
                    if (step["proveDelay"] is JsonValue apd) await Task.Delay(TimeSpan.FromSeconds(apd.GetValue<double>()));
                    if (step["proveSessionId"] is JsonValue psid) canonical["sessionId"] = psid.GetValue<string>();
                    var proof = ConfirmProof.Compute(_confirmKey, nonce, aid, step["proveAction"]?.GetValue<string>() ?? "accounts.forceMove", canonical);
                    if (aprove is JsonValue apv2 && apv2.TryGetValue<string>(out var am) && am == "bad") proof[0] ^= 0xFF;
                    var again = (JsonObject)areq.DeepClone();
                    again["nonce"] = Convert.ToHexStringLower(nonce);
                    again["proof"] = Convert.ToHexStringLower(proof);
                    await send(MessageType.AccountsRequest, JsonSerializer.SerializeToUtf8Bytes(again));
                    r = await WaitReply(aid, atmo);
                    if (step["replay"] is JsonValue arp && arp.GetValue<bool>())
                    {
                        await send(MessageType.AccountsRequest, JsonSerializer.SerializeToUtf8Bytes(again));
                        var rr2 = await WaitReply(aid, atmo);
                        Console.WriteLine($"{Now} replay {aid}: {(rr2 is { } x ? x.GetRawText() : "no reply")}");
                        r = rr2;
                    }
                }
                string agot = r is not { } r2 ? "timeout"
                    : r2.TryGetProperty("needsConfirm", out var n2) && n2.ValueKind == JsonValueKind.True ? "needsConfirm"
                    : r2.GetProperty("ok").GetBoolean() ? "ok" : "error";
                string? aexp = step["expect"]?.GetValue<string>();
                string? mustSay = step["error"]?.GetValue<string>();
                string errText = r is { } r3 && r3.TryGetProperty("error", out var et) ? et.GetString() ?? "" : "";
                bool pass = (aexp is null || aexp == agot) && (mustSay is null || errText.Contains(mustSay, StringComparison.OrdinalIgnoreCase));
                if (!pass) { Console.WriteLine($"{Now} FAIL {aid}: expected {aexp}{(mustSay is null ? "" : $" saying \"{mustSay}\"")}, got {agot} {errText}"); Failures++; }
                else if (aexp is not null) Console.WriteLine($"{Now} ok   {aid}: {agot} as expected{(errText.Length > 0 ? $" ({errText})" : "")}");
                continue;
            }
            if (step["print"] is JsonValue pr)
            {
                var what = pr.GetValue<string>();
                lock (_lock)
                {
                    if (what == "status" && _status is { } st) Console.WriteLine($"{Now} status: {Summ(st)}");
                    if (what == "catalog" && _catalog is { } c) Console.WriteLine($"{Now} catalog actions: {string.Join(", ", c.GetProperty("actions").EnumerateArray().Select(a => $"{a.GetProperty("id").GetString()}({a.GetProperty("risk").GetString()})"))}");
                    if (what == "sessions" && _sessions is { } ss) Console.WriteLine($"{Now} sessions: {Statuses(ss)}");
                }
                continue;
            }
            if (step["waitSession"] is JsonObject ws)
            {
                string name = ws["name"]!.GetValue<string>();
                string? status = ws["status"]?.GetValue<string>();
                double timeout = step["timeout"]?.GetValue<double>() ?? 60;
                var until = DateTime.UtcNow.AddSeconds(timeout);
                JsonElement? hit = null;
                while (DateTime.UtcNow < until)
                {
                    var s = FindSession(name);
                    if (s is { } x && (status is null || x.GetProperty("status").GetString() == status)) { hit = s; break; }
                    await _signal.WaitAsync(TimeSpan.FromMilliseconds(500));
                }
                if (hit is { } h)
                {
                    string extra = "";
                    if (h.TryGetProperty("pending", out var pend) && pend.ValueKind == JsonValueKind.Object)
                    {
                        if (pend.TryGetProperty("tool", out var tool)) extra += $", pending tool {tool.GetString()}";
                        if (pend.TryGetProperty("choices", out var ch)) extra += $", {ch.GetArrayLength()} choices on screen";
                        if (pend.TryGetProperty("question", out var q) && q.ValueKind == JsonValueKind.String) extra += ", question read";
                    }
                    Console.WriteLine($"{Now} waitSession: {(showNames ? name : "<name>")} is {h.GetProperty("status").GetString()} (waitingFor {(h.TryGetProperty("waitingFor", out var wf) ? wf.ToString() : "-")}, tmux {h.GetProperty("tmux")}){extra}");
                }
                else { Console.WriteLine($"{Now} FAIL waitSession: {(showNames ? name : "<name>")} not {status ?? "listed"} within {timeout} s"); Failures++; }
                continue;
            }
            if (step["waitId"] is JsonValue wid)
            {
                // The end of an action sent earlier with "noWait".
                string wi = wid.GetValue<string>();
                var wu = await WaitUpdate(wi, x => x.GetProperty("state").GetString() is "done" or "failed", step["timeout"]?.GetValue<double>() ?? 60);
                Judge(wi, wu, step);
                continue;
            }
            // An action.
            string id = step["id"]!.GetValue<string>();
            string action = step["action"]!.GetValue<string>();
            JsonNode? prm;
            try { prm = Resolve(step["params"]); }
            catch (InvalidOperationException e) { Console.WriteLine($"{Now} FAIL {id}: {e.Message}"); Failures++; continue; }
            var req = new JsonObject { ["id"] = id, ["action"] = action };
            if (prm is not null) req["params"] = prm;
            if (step["confirm"] is JsonValue cf && cf.GetValue<bool>()) req["confirm"] = true;
            double tmo = step["timeout"]?.GetValue<double>() ?? 30;
            await send(MessageType.ActionRequest, JsonSerializer.SerializeToUtf8Bytes(req));
            if (step["noWait"] is JsonValue nw && nw.GetValue<bool>()) { Console.WriteLine($"{Now} sent {id} (not waiting)"); continue; }
            var u = await WaitUpdate(id, Terminal, tmo);
            var prove = step["prove"];
            if (u is { } nc && nc.GetProperty("state").GetString() == "needsConfirm" && prove is not null
                && !(prove is JsonValue pv && pv.TryGetValue<bool>(out var b) && !b))
            {
                var nonce = Convert.FromHexString(nc.GetProperty("nonce").GetString()!);
                // Test knobs: prove another action, id or params, or wait past the nonce lifetime.
                using var doc = JsonDocument.Parse(step["proveParams"]?.ToJsonString() ?? prm?.ToJsonString() ?? "{}");
                var canonical = ConfirmProof.Canonical(doc.RootElement)!;
                if (step["proveDelay"] is JsonValue pd) await Task.Delay(TimeSpan.FromSeconds(pd.GetValue<double>()));
                if (step["proveNonce"] is JsonValue pn) nonce = Convert.FromHexString(pn.GetValue<string>());
                var proof = ConfirmProof.Compute(_confirmKey, nonce, step["proveId"]?.GetValue<string>() ?? id, step["proveAction"]?.GetValue<string>() ?? action, canonical);
                lock (_lock) _lastProof = (Convert.ToHexStringLower(nonce), Convert.ToHexStringLower(proof));
                if (prove is JsonValue pv2 && pv2.TryGetValue<string>(out var mode) && mode == "bad") proof[0] ^= 0xFF;
                req["nonce"] = Convert.ToHexStringLower(nonce);
                req["proof"] = Convert.ToHexStringLower(proof);
                await send(MessageType.ActionRequest, JsonSerializer.SerializeToUtf8Bytes(req));
                u = await WaitUpdate(id, x => x.GetProperty("state").GetString() is "done" or "failed", tmo);
            }
            if (step["replay"] is JsonValue rp && rp.GetValue<bool>())
            {
                // Send the same request (same nonce and proof) again: it must not run twice.
                int before; lock (_lock) before = _updates.TryGetValue(id, out var l0) ? l0.Count : 0;
                await send(MessageType.ActionRequest, JsonSerializer.SerializeToUtf8Bytes(req));
                await Task.Delay(1500);
                lock (_lock)
                {
                    var after = _updates.TryGetValue(id, out var l1) ? l1.Skip(before).Select(x => x.GetProperty("state").GetString()).ToList() : [];
                    Console.WriteLine($"{Now} replay {id}: {after.Count} update(s) after resend: [{string.Join(",", after)}]");
                    if (after.Any(x => x is "accepted")) { Console.WriteLine($"{Now} FAIL {id}: replay ran the action again"); Failures++; }
                }
            }
            Judge(id, u, step);
        }
    }

    /// "expect": the final state; "error": text the error must contain.
    void Judge(string id, JsonElement? u, JsonObject step)
    {
        string got = u?.GetProperty("state").GetString() ?? "timeout";
        string err = u is { } e && e.TryGetProperty("error", out var et) && et.ValueKind == JsonValueKind.String ? et.GetString()! : "";
        string? expect = step["expect"]?.GetValue<string>();
        string? mustSay = step["error"]?.GetValue<string>();
        bool pass = (expect is null || expect == got) && (mustSay is null || err.Contains(mustSay, StringComparison.OrdinalIgnoreCase));
        if (!pass) { Console.WriteLine($"{Now} FAIL {id}: expected {expect}{(mustSay is null ? "" : $" saying \"{mustSay}\"")}, got {got} {err}"); Failures++; }
        else if (expect is not null) Console.WriteLine($"{Now} ok   {id}: {got} as expected{(err.Length > 0 ? $" ({err})" : "")}");
    }
}
