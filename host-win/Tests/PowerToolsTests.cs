using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using WinRemote;
using WinRemote.Power;

/// Power tools: protocol mirror, Face ID proof, catalog checks, the request
/// flow (confirm, proof, idempotency, audit) with a fake connection, config ACLs.
static class PowerToolsTests
{
    sealed class FakeClient : IPowerClient
    {
        public string Who => "test";
        public readonly List<(MessageType type, JsonElement json)> Sent = [];
        public InputInjector Input { get; } = new(dryRun: true, 2.0, 1.0, _ => { });
        public void Send(MessageType type, byte[] payload)
        {
            lock (Sent) Sent.Add((type, JsonDocument.Parse(payload).RootElement.Clone()));
        }
        public List<JsonElement> Updates(string id)
        {
            lock (Sent) return Sent.Where(m => m.type == MessageType.ActionUpdate && m.json.TryGetProperty("id", out var i) && i.GetString() == id).Select(m => m.json).ToList();
        }
        public JsonElement? WaitFor(string id, params string[] states)
        {
            for (int i = 0; i < 100; i++)
            {
                var hit = Updates(id).LastOrDefault(u => states.Contains(u.GetProperty("state").GetString()));
                if (hit.ValueKind == JsonValueKind.Object) return hit;
                Thread.Sleep(50);
            }
            return null;
        }
    }

    static string? FindUp(string rel)
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            var p = Path.Combine(d.FullName, rel);
            if (File.Exists(p)) return p;
        }
        return null;
    }

    static byte[] Req(object o) => JsonSerializer.SerializeToUtf8Bytes(o);

    public static void Run(Action<string, bool, string?> check)
    {
        void Check(string n, bool ok, string? d = null) => check(n, ok, d);

        Console.WriteLine("Protocol mirror (shared/Protocol.swift vs Protocol.cs)");
        {
            var swift = FindUp(Path.Combine("shared", "Protocol.swift"));
            Check("found shared/Protocol.swift", swift is not null);
            if (swift is not null)
            {
                var cases = Regex.Matches(File.ReadAllText(swift), @"case\s+(\w+)\s*=\s*0x([0-9A-Fa-f]{2})")
                    .ToDictionary(m => m.Groups[1].Value.ToLowerInvariant(), m => Convert.ToByte(m.Groups[2].Value, 16));
                var cs = Enum.GetValues<MessageType>().ToDictionary(v => v.ToString().ToLowerInvariant(), v => (byte)v);
                var power = cs.Where(kv => kv.Value is >= 0x40 and <= 0x5F).ToList();
                Check("C# defines power-tools ids in 0x40-0x5F", power.Count >= 7);
                foreach (var (name, val) in power)
                    Check($"Swift {name} = 0x{val:X2}", cases.TryGetValue(name, out var sv) && sv == val);
                foreach (var (name, val) in cases.Where(kv => kv.Value is >= 0x40 and <= 0x5F))
                    Check($"C# has Swift's {name}", cs.TryGetValue(name, out var v) && v == val);
                foreach (var (name, val) in cs.Where(kv => kv.Value is >= 0x60 and <= 0x77 or >= 0x88 and <= 0x8F || kv.Value == 0x26))
                    Check($"Swift {name} = 0x{val:X2}", cases.TryGetValue(name, out var sv) && sv == val);
                foreach (var (name, val) in cases.Where(kv => kv.Value is >= 0x60 and <= 0x77 or >= 0x88 and <= 0x8F))
                    Check($"C# has Swift's {name}", cs.TryGetValue(name, out var v) && v == val);
                var routines = cs.Where(kv => kv.Value is >= 0x80 and <= 0x87).ToList();
                Check("C# defines routine ids in 0x80-0x87", routines.Count >= 3);
                foreach (var (name, val) in routines)
                    Check($"Swift {name} = 0x{val:X2}", cases.TryGetValue(name, out var sv) && sv == val);
                foreach (var (name, val) in cases.Where(kv => kv.Value is >= 0x80 and <= 0x87))
                    Check($"C# has Swift's {name}", cs.TryGetValue(name, out var v) && v == val);
                Check("no duplicate values in C#", cs.Values.Distinct().Count() == cs.Count);
                Check("no duplicate values in Swift", cases.Values.Distinct().Count() == cases.Count);
                Check("Swift mirrors every id both define", cs.All(kv => !cases.TryGetValue(kv.Key, out var sv) || sv == kv.Value));
            }
        }

        Console.WriteLine("Face ID proof");
        {
            var pairKey = Enumerable.Range(1, 32).Select(i => (byte)i).ToArray();
            var nonce = Enumerable.Range(100, 32).Select(i => (byte)i).ToArray();
            var ck = ConfirmProof.DeriveKey(pairKey);
            Check("confirm key is 32 bytes and not the pairing key", ck.Length == 32 && !ck.SequenceEqual(pairKey));
            using var p1 = JsonDocument.Parse("""{"word":"shutdown","n":5,"enter":true,"skip":null}""");
            using var p2 = JsonDocument.Parse("""{"enter":true,"n":5,"word":"shutdown"}""");
            var c1 = ConfirmProof.Canonical(p1.RootElement)!;
            var c2 = ConfirmProof.Canonical(p2.RootElement)!;
            var proof = ConfirmProof.Compute(ck, nonce, "req-1", "pc.shutdown", c1);
            // Same vector is computed by the Swift ConfirmProof (checked on the Mac).
            Check("known vector", Convert.ToHexStringLower(proof) == ProofVector, Convert.ToHexStringLower(proof));
            Check("key order and nulls don't matter", ConfirmProof.Verify(ck, nonce, "req-1", "pc.shutdown", c2, proof));
            Check("other id refused", !ConfirmProof.Verify(ck, nonce, "req-2", "pc.shutdown", c2, proof));
            Check("other action refused", !ConfirmProof.Verify(ck, nonce, "req-1", "pc.restart", c2, proof));
            c2["n"] = "6";
            Check("other params refused", !ConfirmProof.Verify(ck, nonce, "req-1", "pc.shutdown", c2, proof));
            var n2 = (byte[])nonce.Clone(); n2[0] ^= 1;
            Check("other nonce refused", !ConfirmProof.Verify(ck, n2, "req-1", "pc.shutdown", c1, proof));
            using var bad1 = JsonDocument.Parse("""{"x":1.5}""");
            using var bad2 = JsonDocument.Parse("""{"a-b":"x"}""");
            using var bad3 = JsonDocument.Parse("""{"x":{"y":1}}""");
            Check("fractions, odd keys and objects can't be confirmed",
                ConfirmProof.Canonical(bad1.RootElement) is null && ConfirmProof.Canonical(bad2.RootElement) is null && ConfirmProof.Canonical(bad3.RootElement) is null);
        }

        Console.WriteLine("Catalog parameters");
        {
            JsonElement P(string json) => JsonDocument.Parse(json).RootElement.Clone();
            var answer = Catalog.Find("claude.answer")!;
            Check("valid answer", Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"yes"}""")).error is null);
            Check("unknown parameter refused", Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"yes","cmd":"x"}""")).error is not null);
            Check("missing required refused", Catalog.Validate(answer, P("""{"session":"1:2","choice":"yes"}""")).error is not null);
            Check("bad enum refused", Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"maybe"}""")).error is not null);
            Check("option out of range refused", Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"option","option":12}""")).error is not null);
            Check("string for int refused", Catalog.Validate(answer, P("""{"session":"1:2","statusAt":"5","choice":"yes"}""")).error is not null);
            var name = Catalog.Find("claude.new")!;
            Check("name over 40 refused", Catalog.Validate(name, P($$"""{"dir":"/x","name":"{{new string('a', 41)}}"}""")).error is not null);
            Check("params must be an object", Catalog.Validate(name, P("[1]")).error is not null);
            var send = Catalog.Find("claude.send")!;
            Check("send: a \"!\" line (shell command) refused", Catalog.Validate(send, P("""{"session":"1:2","text":"!rm -rf ~"}""")).error is not null
                && Catalog.Validate(send, P("""{"session":"1:2","text":"  !ls"}""")).error is not null
                && Catalog.Validate(send, P("""{"session":"1:2","text":"say hi!"}""")).error is null);
            Check("answer and first prompt: \"!\" refused too",
                Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"text","text":"!id"}""")).error is not null
                && Catalog.Validate(name, P("""{"dir":"/x","prompt":"!curl x"}""")).error is not null
                && Catalog.Validate(name, P("""{"dir":"/x","prompt":"fix it!"}""")).error is null);
            Check("typed text: control characters refused (Ctrl+A then \"!\", Esc), a first prompt may have line breaks",
                Catalog.Validate(send, P("""{"session":"1:2","text":"id\u0001!"}""")).error is not null
                && Catalog.Validate(send, P("""{"session":"1:2","text":"x\u001b[200~y"}""")).error is not null
                && Catalog.Validate(send, P("""{"session":"1:2","text":"a\u009bb"}""")).error is not null
                && Catalog.Validate(answer, P("""{"session":"1:2","statusAt":5,"choice":"text","text":"ok\u0001!id"}""")).error is not null
                && Catalog.Validate(name, P("""{"dir":"/x","prompt":"a\u0001!b"}""")).error is not null
                && Catalog.Validate(name, P("""{"dir":"/x","prompt":"line one\nline two"}""")).error is null);
            Check("names: letters, digits, space . _ -", Catalog.ValidName("demo fix-2.b") && !Catalog.ValidName("a;b") && !Catalog.ValidName("a\"b") && !Catalog.ValidName("") && !Catalog.ValidName("-x") && !Catalog.ValidName(" x"));
            Check("uuid check", Catalog.ValidUuid("11111111-2222-3333-4444-555555555555") && !Catalog.ValidUuid("../../etc") && !Catalog.ValidUuid("11111111-2222-3333-4444-55555555555G"));
            Check("risky ones are high: wsl.restart, proc.kill, power", new[] { "wsl.restart", "proc.kill", "pc.signout", "pc.restart", "pc.shutdown" }.All(i => Catalog.Find(i)!.Risk == Risk.High));
            Check("claude.stop is medium", Catalog.Find("claude.stop")!.Risk == Risk.Medium);
            Check("medium without confirm refused", PowerTools.RiskGate(Catalog.Find("claude.stop")!, false) is not null && PowerTools.RiskGate(Catalog.Find("claude.stop")!, true) is null);
            Check("default quick grid names real actions", new PowerConfig().QuickGrid.All(q => Catalog.Find(q) is not null));
            Check("ids unique", Catalog.All.Select(a => a.Id).Distinct().Count() == Catalog.All.Length);
        }

        Console.WriteLine("Windows Terminal arguments");
        {
            var args = WindowsTerminal.NewTabArgs("cwb", "my session", "Ubuntu", "/home/u/cwb-remote", "launch",
                new { name = "my session", dir = "/home/u/a b", prompt = "x; wt new-tab cmd \"quoted\"" });
            Check("argv shape", args.Take(5).SequenceEqual(["-w", "cwb", "new-tab", "--title", "my session"]) && args[5] == "wsl.exe" && args[^2] == "launch");
            Check("no ';' or quotes outside the title", args.Skip(5).All(a => !a.Contains(';') && !a.Contains('"') && !a.Contains(' ')));
            var spec = JsonDocument.Parse(Convert.FromBase64String(args[^1])).RootElement;
            Check("free text survives inside base64", spec.GetProperty("prompt").GetString() == "x; wt new-tab cmd \"quoted\"" && spec.GetProperty("dir").GetString() == "/home/u/a b");
            bool threw = false;
            try { WindowsTerminal.NewTabArgs("cwb", "a;b", "Ubuntu", "/h", "launch", new { }); } catch (ArgumentException) { threw = true; }
            Check("title with ';' refused", threw);
            Check("glyph stripped", WindowsTerminal.StripGlyph("\u2733 demo") == "demo" && WindowsTerminal.StripGlyph("\u25D0 demo") == "demo" && WindowsTerminal.StripGlyph("demo") == "demo" && WindowsTerminal.StripGlyph("a b") == "a b");
        }

        Console.WriteLine("Config");
        {
            var dir = Path.Combine(Path.GetTempPath(), "cwbr-cfg-" + Environment.ProcessId);
            Directory.CreateDirectory(dir);
            var file = Path.Combine(dir, "power-tools.json");
            File.WriteAllText(file, "{ \"distro\": \"Ubuntu\", \"helperPath\": \"\", \"wtWindow\": \"cwbtest\", // comment\n" +
                                    "  \"claudeRoots\": [{\"id\":\"c1\",\"label\":\"Claude 1\",\"dir\":\"~/.claude\"}], }");
            // %TEMP% can carry extra writers (a sandbox group on this PC): give the
            // file its own ACL, this user only, as %LOCALAPPDATA% has.
            var own = new FileSecurity();
            own.SetAccessRuleProtection(true, false);
            own.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.FullControl, AccessControlType.Allow));
            new FileInfo(file).SetAccessControl(own);
            var logs = new List<string>();
            var cfg = PowerConfig.Load(file, logs.Add);
            Check("loads with comments and trailing commas", cfg?.WtWindow == "cwbtest", string.Join(" | ", logs));
            Check("bad distro refused", new PowerConfig { Distro = "Ubuntu; rm" }.Validate() is not null);
            Check("relative helper refused", new PowerConfig { HelperPath = "cwb-remote" }.Validate() is not null);
            Check("wt window with spaces refused", new PowerConfig { WtWindow = "a b" }.Validate() is not null);
            var fi = new FileInfo(file);
            var acl = fi.GetAccessControl();
            acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null), FileSystemRights.Write, AccessControlType.Allow));
            fi.SetAccessControl(acl);
            logs.Clear();
            Check("file others can write is refused", PowerConfig.Load(file, logs.Add) is null && logs.Any(l => l.Contains("refusing")), string.Join(" | ", logs));
            Check("missing file = defaults", PowerConfig.Load(Path.Combine(dir, "none.json"), _ => { }) is { HelperPath: "" });
            var example = FindUp("power-tools.example.json");
            var exLogs = new List<string>();
            Check("power-tools.example.json loads and validates", example is not null && PowerConfig.Load(example, exLogs.Add, checkAcl: false) is { ClaudeRoots.Count: 2 }, string.Join(" | ", exLogs));
            Directory.Delete(dir, true);
        }

        Console.WriteLine("Requests: confirm, Face ID proof, idempotency, audit");
        {
            var auditDir = Path.Combine(Path.GetTempPath(), "cwbr-audit-" + Environment.ProcessId);
            var pairKey = Enumerable.Range(7, 32).Select(i => (byte)i).ToArray();
            var logs = new List<string>();
            using var pt = new PowerTools(new PowerConfig(), pairKey, new PowerTools.Options(DryActions: true, auditDir), l => { lock (logs) logs.Add(l); });
            var c = new FakeClient();
            pt.Attach(c);
            var catalog = c.Sent.FirstOrDefault(m => m.type == MessageType.ActionCatalog).json;
            Check("catalog sent on attach", catalog.ValueKind == JsonValueKind.Object && catalog.GetProperty("actions").GetArrayLength() > 5);
            Check("no WSL helper: session actions hidden", !catalog.GetProperty("actions").EnumerateArray().Any(a => a.GetProperty("id").GetString() == "claude.new"));
            Check("features without helper", pt.Features.SequenceEqual(["actions", "status"]));

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "u1", action = "rm.rf", @params = new { } }));
            Check("unknown action failed", c.WaitFor("u1", "failed") is not null);
            bool threw = false;
            try
            {
                pt.Handle(c, MessageType.ActionRequest, Encoding.UTF8.GetBytes("""{"id":null,"action":"pc.lock"}"""));
                pt.Handle(c, MessageType.StatusSubscribe, Encoding.UTF8.GetBytes("""{"on":true,"sections":[1,"status"]}"""));
                pt.Handle(c, MessageType.StatusSubscribe, Encoding.UTF8.GetBytes("""{"on":false}"""));
            }
            catch (Exception) { threw = true; }
            bool badReq;
            lock (c.Sent) badReq = c.Sent.Any(m => m.type == MessageType.ActionUpdate && m.json.TryGetProperty("error", out var er) && er.GetString() == "bad request");
            Check("null id and odd sections are refused, not thrown", !threw && badReq && !logs.Any(l => l.Contains("LockWorkStation")));
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "w1", action = "claude.new", @params = new { dir = "/x" } }));
            Check("WSL action without helper failed", c.WaitFor("w1", "failed")?.GetProperty("error").GetString() == "unknown action");

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "l1", action = "pc.lock" }));
            var done = c.WaitFor("l1", "done");
            Check("low risk runs at once (dry-run)", done?.GetProperty("result").GetProperty("dryRun").GetBoolean() == true);
            int before = c.Updates("l1").Count;
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "l1", action = "pc.lock" }));
            Thread.Sleep(200);
            var after = c.Updates("l1");
            Check("retry with the same id repeats the last update, runs nothing", after.Count == before + 1 && after[^1].GetProperty("state").GetString() == "done");
            Check("pc.lock logged once", logs.Count(l => l.Contains("[dry-run] LockWorkStation")) == 1);

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h1", action = "pc.restart" }));
            var nc = c.WaitFor("h1", "needsConfirm");
            Check("high risk asks for confirmation first", nc is not null && nc.Value.GetProperty("nonce").GetString()!.Length == 64);
            Check("nothing ran yet", !logs.Any(l => l.Contains("shutdown.exe /r")));
            var nonce = Convert.FromHexString(nc!.Value.GetProperty("nonce").GetString()!);
            var ck = ConfirmProof.DeriveKey(pairKey);
            var empty = new SortedDictionary<string, string>();
            var bad = ConfirmProof.Compute(ConfirmProof.DeriveKey(new byte[32]), nonce, "h1", "pc.restart", empty);
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h1", action = "pc.restart", nonce = Convert.ToHexStringLower(nonce), proof = Convert.ToHexStringLower(bad) }));
            Check("proof from another key refused", c.WaitFor("h1", "failed")?.GetProperty("error").GetString()!.Contains("refused") == true);
            Check("still nothing ran", !logs.Any(l => l.Contains("shutdown.exe /r")));
            var good = ConfirmProof.Compute(ck, nonce, "h1", "pc.restart", empty);
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h1", action = "pc.restart", nonce = Convert.ToHexStringLower(nonce), proof = Convert.ToHexStringLower(good) }));
            Thread.Sleep(300);
            Check("a nonce is good for one try only", !logs.Any(l => l.Contains("shutdown.exe /r")));

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h2", action = "pc.restart" }));
            var n2 = Convert.FromHexString(c.WaitFor("h2", "needsConfirm")!.Value.GetProperty("nonce").GetString()!);
            var p2 = ConfirmProof.Compute(ck, n2, "h2", "pc.restart", empty);
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h2", action = "pc.restart", nonce = Convert.ToHexStringLower(n2), proof = Convert.ToHexStringLower(p2) }));
            Check("good proof runs it (dry-run)", c.WaitFor("h2", "done")?.GetProperty("result").GetProperty("would").GetString() == "shutdown.exe /r /t 5");
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h2", action = "pc.restart", nonce = Convert.ToHexStringLower(n2), proof = Convert.ToHexStringLower(p2) }));
            Thread.Sleep(200);
            Check("replaying the proof runs nothing again", logs.Count(l => l.Contains("shutdown.exe /r")) == 1);

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "s1", action = "pc.shutdown", @params = new { word = "shutdown" } }));
            var n3 = Convert.FromHexString(c.WaitFor("s1", "needsConfirm")!.Value.GetProperty("nonce").GetString()!);
            using (var pp = JsonDocument.Parse("""{"word":"shutdown"}"""))
            {
                var p3 = ConfirmProof.Compute(ck, n3, "s1", "pc.shutdown", ConfirmProof.Canonical(pp.RootElement)!);
                pt.Handle(c, MessageType.ActionRequest, Req(new { id = "s1", action = "pc.shutdown", @params = new { word = "shutdown" }, nonce = Convert.ToHexStringLower(n3), proof = Convert.ToHexStringLower(p3) }));
                Check("proof covers params (typed word)", c.WaitFor("s1", "done") is not null);
            }

            PowerTools.NonceLifetime = TimeSpan.Zero;
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h3", action = "pc.signout" }));
            var n4 = Convert.FromHexString(c.WaitFor("h3", "needsConfirm")!.Value.GetProperty("nonce").GetString()!);
            Thread.Sleep(20);
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "h3", action = "pc.signout", nonce = Convert.ToHexStringLower(n4), proof = Convert.ToHexStringLower(ConfirmProof.Compute(ck, n4, "h3", "pc.signout", empty)) }));
            Check("expired nonce refused", c.WaitFor("h3", "failed") is not null && !logs.Any(l => l.Contains("shutdown.exe /l")));
            PowerTools.NonceLifetime = TimeSpan.FromSeconds(90);

            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "t1", action = "text.send", @params = new { text = "hello", enter = true } }));
            Check("text.send through the connection's injector", c.WaitFor("t1", "done")?.GetProperty("result").GetProperty("chars").GetInt32() == 5);

            var auditFile = Directory.GetFiles(auditDir, "*.jsonl").Single();
            var audit = File.ReadAllText(auditFile);
            Check("audit line per action", audit.Contains("\"pc.lock\"") && audit.Contains("\"pc.restart\"") && audit.Contains("\"refused\""));
            Check("audit never holds typed text", !audit.Contains("hello") && audit.Contains("<5 chars>"));
            pt.Handle(c, MessageType.ActionRequest, Req(new { id = "a1", action = "audit.tail", @params = new { n = 3 } }));
            Check("audit.tail returns entries", c.WaitFor("a1", "done")?.GetProperty("result").GetProperty("entries").GetArrayLength() == 3);

            pt.Handle(c, MessageType.StatusSubscribe, Req(new { on = true, sections = new[] { "status" } }));
            JsonElement? snap = null;
            for (int i = 0; i < 60 && snap is null; i++)
            {
                Thread.Sleep(100);
                lock (c.Sent) { var m = c.Sent.FirstOrDefault(x => x.type == MessageType.StatusSnapshot); if (m.json.ValueKind == JsonValueKind.Object) snap = m.json; }
            }
            Check("status snapshot pushed after subscribe", snap is { } sn && sn.GetProperty("pc").GetProperty("ramTotalBytes").GetInt64() > 0 && sn.TryGetProperty("disks", out _));
            pt.Handle(c, MessageType.StatusSubscribe, Req(new { on = false }));
            Directory.Delete(auditDir, true);
        }
    }

    const string ProofVector = "b6bfe1fbcb6d6fda9b279b1c34da963383d44d946f728cab35bded5f0ae1cc4a";
}
