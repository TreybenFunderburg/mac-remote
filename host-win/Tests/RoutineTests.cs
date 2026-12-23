using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using WinRemote;
using WinRemote.Power;

/// Routines (0x80-0x87): the allow-list and file checks, the runner (step
/// failure, timeout, cancel, progress), redaction, and the request flow
/// (confirm, Face ID proof, idempotency, audit) through a real PowerTools.
static class RoutineTests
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
            lock (Sent) return Sent.Where(m => m.type == MessageType.RoutineUpdate && m.json.TryGetProperty("id", out var i) && i.GetString() == id).Select(m => m.json).ToList();
        }
        public JsonElement? WaitFor(string id, params string[] states)
        {
            for (int i = 0; i < 200; i++)
            {
                var hit = Updates(id).LastOrDefault(u => states.Contains(u.GetProperty("state").GetString()));
                if (hit.ValueKind == JsonValueKind.Object) return hit;
                Thread.Sleep(50);
            }
            return null;
        }
        public JsonElement LastCatalog()
        {
            lock (Sent) return Sent.Last(m => m.type == MessageType.RoutineCatalog).json;
        }
    }

    /// Runs steps by script: per step type an outcome, an exception or a hang.
    sealed class FakeSteps : IStepExecutor
    {
        public readonly Dictionary<string, Func<IReadOnlyDictionary<string, object>, CancellationToken, Task<StepOutcome>>> By = new();
        public readonly List<string> Ran = [];
        public Task<StepOutcome> RunAsync(StepDef step, IReadOnlyDictionary<string, object> args, CancellationToken ct)
        {
            lock (Ran) Ran.Add(step.Label);
            return By.TryGetValue(step.Label, out var f) ? f(args, ct) : Task.FromResult(StepOutcome.Ok("fine"));
        }
    }

    static RoutineDef One(string json)
    {
        var (defs, errors) = RoutineConfig.Parse(json);
        if (defs.Count != 1) throw new InvalidOperationException("expected one routine: " + string.Join(" | ", errors));
        return defs[0];
    }

    static string R(string steps, string extra = "") =>
        $$"""{"routines":[{"id":"t","label":"Test","risk":"low"{{extra}},"steps":[{{steps}}]}]}""";

    static byte[] Req(object o) => JsonSerializer.SerializeToUtf8Bytes(o);

    static void OwnAcl(string file)
    {
        var own = new FileSecurity();
        own.SetAccessRuleProtection(true, false);
        own.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.FullControl, AccessControlType.Allow));
        new FileInfo(file).SetAccessControl(own);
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

    public static void Run(Action<string, bool, string?> check)
    {
        void Check(string n, bool ok, string? d = null) => check(n, ok, d);

        Console.WriteLine("Routines: message ids");
        Check("routine ids are 0x80, 0x84, 0x85", (byte)MessageType.RoutineRequest == 0x80 && (byte)MessageType.RoutineCatalog == 0x84 && (byte)MessageType.RoutineUpdate == 0x85);

        Console.WriteLine("Routines: allow-list and routines.json checks");
        {
            var (defs, errors) = RoutineConfig.Parse(RoutineConfig.DefaultJson);
            Check("built-in routines load with no errors", defs.Count == 7 && errors.Count == 0, string.Join(" | ", errors));
            Check("built-ins are away, game, morning, restart-session, restart-wsl, cleanup, wake",
                defs.Select(d => d.Id).SequenceEqual(["away", "game", "morning", "restart-session", "restart-wsl", "cleanup", "wake"]));
            Check("restart-wsl needs Face ID and ends with the restart task", defs.First(d => d.Id == "restart-wsl") is { Risk: Risk.High } rw
                && rw.Steps[^1].Type == "wsl.restartReopen" && rw.ProofAction == "routine.restart-wsl");
            Check("wsl.restartReopen is an allow-listed high-risk WSL step", StepTypes.All.Any(t => t.Type == "wsl.restartReopen" && t.Risk == Risk.High && t.Needs == "wsl"));
            Check("session.reopen is a low-risk catalog action with a session and on", Catalog.Find("session.reopen") is { Risk: Risk.Low, Params: [{ Type: "sessionRef" }, { Name: "on", Type: "bool", Required: true }] });
            var away = defs.First(d => d.Id == "away");
            Check("away: night mode first, lock last, slide to confirm",
                away.Steps[0].Type == "wsl.mode" && (string)away.Steps[0].Args["mode"] == "night" && away.Steps[^1].Type == "pc.lock" && away.Risk == Risk.Medium);
            Check("morning check is read-only steps only", defs.First(d => d.Id == "morning").Steps.All(s => s.Type.StartsWith("report.") || s.Type == "file.tail"));
            Check("restart-session needs Face ID and a session", defs.First(d => d.Id == "restart-session") is { Risk: Risk.High, Params: [{ Type: "sessionRef" }] });
            Check("clean up never deletes (only check and report steps)", defs.First(d => d.Id == "cleanup").Steps.All(s => s.Type is "storage.check" or "storage.report" or "report.disks"));

            var example = FindUp("routines.example.json");
            var (ex, exErr) = example is null ? ([], ["missing"]) : RoutineConfig.Parse(File.ReadAllText(example));
            Check("routines.example.json loads with no errors and tails a file in Morning check",
                ex.Count == 7 && exErr.Count == 0 && ex.First(d => d.Id == "morning").Steps.Any(s => s.Type == "file.tail"), string.Join(" | ", exErr));

            var mixed = """{"routines":[{"id":"ok","label":"OK","steps":[{"type":"pc.lock"}]},{"id":"sh","label":"Shell","steps":[{"type":"shell","args":{"cmd":"rm -rf /"}}]}]}""";
            var (m, me) = RoutineConfig.Parse(mixed);
            Check("unknown step type (shell) drops that routine only", m.Count == 1 && m[0].Id == "ok" && me.Any(e => e.Contains("'sh'") && e.Contains("unknown step type")), string.Join(" | ", me));
            Check("unknown argument refused", RoutineConfig.Parse(R("""{"type":"pc.lock","args":{"cmd":"x"}}""")).routines.Count == 0);
            Check("enum outside its options refused", RoutineConfig.Parse(R("""{"type":"wsl.mode","args":{"mode":"turbo"}}""")).routines.Count == 0);
            Check("missing required argument refused", RoutineConfig.Parse(R("""{"type":"wsl.mode"}""")).routines.Count == 0);
            Check("int out of range refused", RoutineConfig.Parse(R("""{"type":"file.tail","args":{"path":"~/a.md","lines":400}}""")).routines.Count == 0);
            Check("path with .. refused", RoutineConfig.Parse(R("""{"type":"file.tail","args":{"path":"~/a/../../etc/shadow"}}""")).routines.Count == 0);
            Check("relative path refused", RoutineConfig.Parse(R("""{"type":"file.tail","args":{"path":"notes.md"}}""")).routines.Count == 0);
            Check("good path accepted", RoutineConfig.Parse(R("""{"type":"file.tail","args":{"path":"~/notes/a.md","lines":10}}""")).routines.Count == 1);
            Check("param reference to an undeclared param refused", RoutineConfig.Parse(R("""{"type":"session.restart","args":{"session":"$who"}}""")).routines.Count == 0);
            Check("literal session (not a param) refused", RoutineConfig.Parse(R("""{"type":"session.restart","args":{"session":"4101:1"}}""")).routines.Count == 0);
            Check("unused param refused", RoutineConfig.Parse(R("""{"type":"pc.lock"}""", ""","params":[{"name":"session","type":"sessionRef"}]""")).routines.Count == 0);
            Check("param of an unknown type refused", RoutineConfig.Parse(R("""{"type":"session.restart","args":{"session":"$s"}}""", ""","params":[{"name":"s","type":"shell"}]""")).routines.Count == 0);
            var lowRestart = One(R("""{"type":"session.restart","args":{"session":"$s"}}""", ""","params":[{"name":"s","type":"sessionRef"}]"""));
            Check("risk is at least the riskiest step (declared low, restart is high)", lowRestart.Risk == Risk.High);
            Check("unknown routine key refused", RoutineConfig.Parse("""{"routines":[{"id":"x","label":"X","run":"cmd.exe","steps":[{"type":"pc.lock"}]}]}""").routines.Count == 0);
            Check("bad id refused", RoutineConfig.Parse("""{"routines":[{"id":"../x","label":"X","steps":[{"type":"pc.lock"}]}]}""").routines.Count == 0);
            Check("label with a newline refused", RoutineConfig.Parse("{\"routines\":[{\"id\":\"x\",\"label\":\"a\\nb\",\"steps\":[{\"type\":\"pc.lock\"}]}]}").routines.Count == 0);
            Check("duplicate id: second dropped", RoutineConfig.Parse("""{"routines":[{"id":"x","label":"A","steps":[{"type":"pc.lock"}]},{"id":"x","label":"B","steps":[{"type":"pc.lock"}]}]}""").routines.Count == 1);
            var many = string.Join(",", Enumerable.Repeat("""{"type":"pc.lock"}""", RoutineConfig.MaxSteps + 1));
            Check($"more than {RoutineConfig.MaxSteps} steps refused", RoutineConfig.Parse(R(many)).routines.Count == 0);
            Check("no steps refused", RoutineConfig.Parse(R("")).routines.Count == 0);
            Check("onFail must be stop or continue", RoutineConfig.Parse(R("""{"type":"pc.lock","onFail":"retry"}""")).routines.Count == 0);
            Check("not JSON: error, nothing loaded", RoutineConfig.Parse("{nope") is { routines.Count: 0, errors.Count: 1 });
            Check("comments and trailing commas allowed", RoutineConfig.Parse("{\"routines\":[{\"id\":\"x\",\"label\":\"X\",\"steps\":[{\"type\":\"pc.lock\"},],},], // ok\n}").routines.Count == 1);
            Check("every allow-listed type has a label and a timeout", StepTypes.All.All(t => t.Label.Length > 0 && t.TimeoutSec > 0));
            Check("only the WSL restart and session restart are high risk", StepTypes.All.Where(t => t.Risk == Risk.High).Select(t => t.Type).SequenceEqual(["wsl.restartReopen", "session.restart"]));
        }

        Console.WriteLine("Routines: runner (progress, step failure, timeout, cancel)");
        {
            var def = One(R("""{"type":"check.disks","label":"A"},{"type":"check.tailscale","label":"B"},{"type":"pc.lock","label":"C"}"""));
            var steps = new FakeSteps();
            var seen = new List<string>();
            var run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r1"), new Dictionary<string, string>(), steps,
                r => seen.Add(string.Join(",", r.Steps.Select(s => s.State.ToString()[0])) + ":" + r.State), CancellationToken.None).Result;
            Check("all OK: done, steps in order", run.State == "done" && steps.Ran.SequenceEqual(["A", "B", "C"]));
            Check("progress after every change (R.. O.. ORP ... OOO:done)",
                seen.First() == "R,P,P:running" && seen.Contains("O,R,P:running") && seen.Last() == "O,O,O:done", string.Join(" ", seen));
            Check("summary counts steps", run.Summary == "3 of 3 steps OK", run.Summary);
            Check("finished time set", run.FinishedAt is not null);

            steps = new FakeSteps();
            steps.By["B"] = (_, _) => Task.FromResult(StepOutcome.Warn("M: 21 GiB free"));
            run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r2"), new Dictionary<string, string>(), steps, _ => { }, CancellationToken.None).Result;
            Check("a warning still ends done, and the summary names it", run.State == "done" && run.Summary!.Contains("1 warning") && run.Summary.Contains("M: 21 GiB free"), run.Summary);

            steps = new FakeSteps();
            steps.By["A"] = (_, _) => throw new InvalidOperationException("WSL helper is down");
            run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r3"), new Dictionary<string, string>(), steps, _ => { }, CancellationToken.None).Result;
            Check("a throwing step fails, the next ones still run (continue), routine partial",
                run.State == "partial" && run.Steps[0].State == StepState.Failed && run.Steps[0].Detail == "WSL helper is down" && steps.Ran.Count == 3, run.Summary);

            var stopDef = One(R("""{"type":"wsl.mode","label":"A","args":{"mode":"night"},"onFail":"stop"},{"type":"pc.lock","label":"B"}"""));
            steps = new FakeSteps();
            steps.By["A"] = (_, _) => Task.FromResult(StepOutcome.Fail("systemctl failed"));
            run = RoutineRunner.RunAsync(stopDef, RoutineRunner.NewRun(stopDef, "r4"), new Dictionary<string, string>(), steps, _ => { }, CancellationToken.None).Result;
            Check("onFail stop: the rest is skipped and never runs, routine failed",
                run.State == "failed" && run.Steps[1].State == StepState.Skipped && steps.Ran.SequenceEqual(["A"]), run.Summary);
            Check("failed summary says what failed", run.Summary!.Contains("1 failed") && run.Summary.Contains("systemctl failed"), run.Summary);

            RoutineRunner.TimeoutScale = 0.01;   // pc.lock's 10 s -> 0.1 s
            steps = new FakeSteps();
            steps.By["C"] = (_, _) => new TaskCompletionSource<StepOutcome>().Task;   // never ends, ignores its token
            var t0 = DateTime.UtcNow;
            run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r5"), new Dictionary<string, string>(), steps, _ => { }, CancellationToken.None).Result;
            Check("a hung step times out and fails", run.Steps[2].State == StepState.Failed && run.Steps[2].Detail!.Contains("timed out") && DateTime.UtcNow - t0 < TimeSpan.FromSeconds(5), run.Steps[2].Detail);
            RoutineRunner.TimeoutScale = 1.0;

            using var cts = new CancellationTokenSource();
            steps = new FakeSteps();
            steps.By["A"] = async (_, ct) => { cts.Cancel(); await Task.Delay(5000, ct); return StepOutcome.Ok("x"); };
            run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r6"), new Dictionary<string, string>(), steps, _ => { }, cts.Token).Result;
            Check("cancel: current step fails, the rest skipped, routine cancelled",
                run.State == "cancelled" && run.Steps[0].State == StepState.Failed && run.Steps.Skip(1).All(s => s.State == StepState.Skipped) && steps.Ran.Count == 1, run.Summary);

            var paramDef = One(R("""{"type":"session.restart","label":"A","args":{"session":"$session"}}""", ""","params":[{"name":"session","type":"sessionRef"}]"""));
            steps = new FakeSteps();
            string? got = null;
            steps.By["A"] = (a, _) => { got = (string)a["session"]; return Task.FromResult(StepOutcome.Ok("x")); };
            RoutineRunner.RunAsync(paramDef, RoutineRunner.NewRun(paramDef, "r7"), new Dictionary<string, string> { ["session"] = "4101:88" }, steps, _ => { }, CancellationToken.None).Wait();
            Check("\"$session\" is filled from the routine's params", got == "4101:88");

            steps = new FakeSteps();
            steps.By["A"] = (_, _) => Task.FromResult(StepOutcome.Ok("x", Enumerable.Range(0, 100).Select(i => new string('a', 500)).ToArray()));
            run = RoutineRunner.RunAsync(def, RoutineRunner.NewRun(def, "r8"), new Dictionary<string, string>(), steps, _ => { }, CancellationToken.None).Result;
            Check("step lines are capped (60 lines, 300 chars)", run.Steps[0].Lines!.Length == 60 && run.Steps[0].Lines!.All(l => l.Length == 300));
            var wire = JsonSerializer.SerializeToElement(run.ToWire());
            Check("wire shape: id, routine, state, steps[{id,label,type,state}]",
                wire.GetProperty("id").GetString() == "r8" && wire.GetProperty("routine").GetString() == "t" && wire.GetProperty("state").GetString() == "done"
                && wire.GetProperty("steps")[0].GetProperty("state").GetString() == "ok" && wire.GetProperty("steps")[1].GetProperty("type").GetString() == "check.tailscale");
        }

        Console.WriteLine("Routines: redaction (handoff lines)");
        {
            Check("email hidden", Redact.Line("ping someone@example.com today") == "ping [email] today");
            Check("US phone forms hidden", Redact.Line("call 555-867-5309 or (555) 867-5309 or +1 555 867 5309") == "call [phone] or [phone] or [phone]", Redact.Line("call 555-867-5309 or (555) 867-5309 or +1 555 867 5309"));
            Check("international number hidden", Redact.Line("text +447700900123 now") == "text [phone] now");
            Check("phone tail (…1234) hidden", Redact.Line("test to …1234 first") == "test to …[phone] first" && Redact.Line("to ...1234") == "to …[phone]");
            Check("key-looking strings hidden", Redact.Line("token sk-ant-abcdefghijklmnopqrstu") == "token [key]");
            Check("times, PR numbers, shas and counts left alone",
                Redact.Line("12:30Z #7949 merged 3f9a2c1 · 1,328 worktrees · build 330") == "12:30Z #7949 merged 3f9a2c1 · 1,328 worktrees · build 330");
        }

        Console.WriteLine("Routines: account room from a snapshot");
        {
            var snap = JsonDocument.Parse("""
            {"claude":{"accounts":[
              {"id":"c1","label":"Claude 1","active":true,"windows":[{"key":"5h","label":"5h","pct":97},{"key":"week","label":"Week","pct":60}]},
              {"id":"c2","label":"Claude 2","windows":[{"key":"5h","label":"5h","pct":30}]},
              {"id":"c3","label":"Claude 3","maxed":true,"windows":[]},
              {"id":"c4","label":"Claude 4","signedIn":false,"windows":[]}]},
             "codex":{"accounts":[{"id":"x1","label":"Codex 1","windows":[{"key":"week","pct":10}]}]}}
            """).RootElement;
            var o = PowerTools.AccountsFrom(snap, 10, report: false);
            Check("active near its cap but others have room: OK, says so", o.State == StepState.Ok && o.Detail!.StartsWith("Claude 1 at 97%") && o.Detail.Contains("2 other accounts with room"), o.Detail);
            Check("one line per account, maxed and signed out named", o.Lines!.Length == 5 && o.Lines.Contains("Claude 3: maxed") && o.Lines.Contains("Claude 4: signed out") && o.Lines[0] == "Claude 1 (active): 5h 97% · Week 60%", string.Join(" | ", o.Lines));
            var tight = JsonDocument.Parse("""{"claude":{"accounts":[{"label":"Claude 1","active":true,"windows":[{"pct":99}]},{"label":"Claude 2","maxed":true}]}}""").RootElement;
            Check("active tight and nowhere to switch: warning", PowerTools.AccountsFrom(tight, 10, false).State == StepState.Warn);
            Check("report mode never warns", PowerTools.AccountsFrom(tight, 10, true).State == StepState.Ok);
            Check("empty snapshot: warning", PowerTools.AccountsFrom(JsonDocument.Parse("{}").RootElement, 10, false).State == StepState.Warn);
        }

        Console.WriteLine("Routines: requests (catalog, confirm, Face ID proof, idempotency, audit)");
        {
            var dir = Path.Combine(Path.GetTempPath(), "cwbr-routines-" + Environment.ProcessId);
            Directory.CreateDirectory(dir);
            var file = Path.Combine(dir, "routines.json");
            File.WriteAllText(file, """
            {"routines":[
              {"id":"lockit","label":"Lock it","risk":"medium","steps":[{"type":"check.disks","args":{"floorGiB":1}},{"type":"pc.lock"}]},
              {"id":"hi","label":"High","risk":"high","steps":[{"type":"pc.lock"}]},
              {"id":"tap","label":"Tap","steps":[{"type":"display.wake"}]},
              {"id":"nightly","label":"Nightly","steps":[{"type":"wsl.mode","args":{"mode":"night"}}]},
              {"id":"bad","label":"Bad","steps":[{"type":"shell","args":{"cmd":"rm -rf /"}}]}
            ]}
            """);
            OwnAcl(file);
            var auditDir = Path.Combine(dir, "audit");
            var pairKey = Enumerable.Range(9, 32).Select(i => (byte)i).ToArray();
            var logs = new List<string>();
            using var pt = new PowerTools(new PowerConfig(), pairKey, new PowerTools.Options(DryActions: true, auditDir), l => { lock (logs) logs.Add(l); })
            { RoutinesFile = file };
            var c = new FakeClient();
            pt.Attach(c);
            var cat = c.LastCatalog();
            var ids = cat.GetProperty("routines").EnumerateArray().Select(r => r.GetProperty("id").GetString()).ToList();
            Check("catalog (0x84) sent on attach with the file's good routines", ids.SequenceEqual(["lockit", "hi", "tap", "nightly"]), string.Join(",", ids));
            Check("catalog lists why 'bad' was skipped", cat.GetProperty("errors").EnumerateArray().Any(e => e.GetString()!.Contains("'bad'")));
            var nightly = cat.GetProperty("routines").EnumerateArray().First(r => r.GetProperty("id").GetString() == "nightly");
            Check("no WSL helper: WSL routine unavailable with a reason", !nightly.GetProperty("available").GetBoolean() && nightly.GetProperty("reason").GetString()!.Contains("WSL"));
            Check("catalog carries risk and steps", cat.GetProperty("routines")[1].GetProperty("risk").GetString() == "high" && cat.GetProperty("routines")[0].GetProperty("steps").GetArrayLength() == 2);

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "n1", op = "run", routine = "nightly" }));
            Check("unavailable routine refused", c.WaitFor("n1", "failed")?.GetProperty("error").GetString()!.Contains("WSL") == true);
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "u1", op = "run", routine = "bad" }));
            Check("skipped routine is unknown", c.WaitFor("u1", "failed")?.GetProperty("error").GetString() == "unknown routine");
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "x1", op = "run", routine = "tap", steps = new[] { "shell" } }));
            Check("extra fields (steps from the phone) refused", c.WaitFor("x1", "failed")?.GetProperty("error").GetString()!.Contains("unexpected field steps") == true);
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "p1", op = "run", routine = "tap", @params = new { session = "1:2" } }));
            Check("params the routine doesn't declare refused", c.WaitFor("p1", "failed")?.GetProperty("error").GetString()!.Contains("unknown parameter") == true);
            pt.Handle(c, MessageType.RoutineRequest, Encoding.UTF8.GetBytes("not json"));
            Check("not JSON answered, not thrown", c.Sent.Any(m => m.type == MessageType.RoutineUpdate && m.json.TryGetProperty("error", out var e) && e.GetString() == "bad request"));

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "m1", op = "run", routine = "lockit" }));
            Check("medium without confirm refused", c.WaitFor("m1", "failed")?.GetProperty("error").GetString()!.Contains("confirm") == true && !logs.Any(l => l.Contains("LockWorkStation")));
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "m2", op = "run", routine = "lockit", confirm = true }));
            var m2 = c.WaitFor("m2", "done", "partial", "failed");
            Check("medium with confirm runs every step (dry-run lock)", m2?.GetProperty("state").GetString() == "done", m2?.ToString());
            var m2Updates = c.Updates("m2");
            Check("progress pushed while it runs (running updates before done)", m2Updates.Count >= 4 && m2Updates.Take(m2Updates.Count - 1).All(u => u.GetProperty("state").GetString() == "running"), m2Updates.Count.ToString());
            Check("disk step lists the drives", m2!.Value.GetProperty("steps")[0].GetProperty("lines").EnumerateArray().Any(l => l.GetString()!.StartsWith("C:")));
            int locks = logs.Count(l => l.Contains("[dry-run] LockWorkStation"));
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "m2", op = "run", routine = "lockit", confirm = true }));
            Thread.Sleep(300);
            Check("retry with the same id repeats the result, runs nothing", logs.Count(l => l.Contains("[dry-run] LockWorkStation")) == locks && c.Updates("m2")[^1].GetProperty("state").GetString() == "done");

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h1", op = "run", routine = "hi", confirm = true }));
            var nc = c.WaitFor("h1", "needsConfirm");
            Check("high risk: needsConfirm with a 32-byte nonce", nc?.GetProperty("nonce").GetString()?.Length == 64);
            var nonce = Convert.FromHexString(nc!.Value.GetProperty("nonce").GetString()!);
            var badKey = ConfirmProof.DeriveKey(new byte[32]);
            var bad = ConfirmProof.Compute(badKey, nonce, "h1", "routine.hi", new SortedDictionary<string, string>());
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h1", op = "run", routine = "hi", nonce = Convert.ToHexStringLower(nonce), proof = Convert.ToHexStringLower(bad) }));
            Check("proof from another key refused, nothing ran", c.WaitFor("h1", "failed")?.GetProperty("error").GetString()!.Contains("refused") == true);

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h2", op = "run", routine = "hi" }));
            var n2 = Convert.FromHexString(c.WaitFor("h2", "needsConfirm")!.Value.GetProperty("nonce").GetString()!);
            var key = ConfirmProof.DeriveKey(pairKey);
            var wrongAction = ConfirmProof.Compute(key, n2, "h2", "pc.lock", new SortedDictionary<string, string>());
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h2", op = "run", routine = "hi", nonce = Convert.ToHexStringLower(n2), proof = Convert.ToHexStringLower(wrongAction) }));
            Check("proof for another action refused (must be routine.<id>)", c.WaitFor("h2", "failed") is not null);

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h3", op = "run", routine = "hi" }));
            var n3 = Convert.FromHexString(c.WaitFor("h3", "needsConfirm")!.Value.GetProperty("nonce").GetString()!);
            var good = ConfirmProof.Compute(key, n3, "h3", "routine.hi", new SortedDictionary<string, string>());
            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "h3", op = "run", routine = "hi", nonce = Convert.ToHexStringLower(n3), proof = Convert.ToHexStringLower(good) }));
            Check("good proof runs it", c.WaitFor("h3", "done")?.GetProperty("steps")[0].GetProperty("state").GetString() == "ok");

            pt.Handle(c, MessageType.RoutineRequest, Req(new { id = "t1", op = "run", routine = "tap" }));
            Check("low risk runs on a tap (screen nudge through the connection's injector)", c.WaitFor("t1", "done") is not null);

            Thread.Sleep(200);
            var audit = Directory.GetFiles(auditDir, "*.jsonl").SelectMany(File.ReadAllLines).ToList();
            Check("audit has routine runs and the refused proof",
                audit.Any(l => l.Contains("\"routine.lockit\"") && l.Contains("\"done\"")) && audit.Any(l => l.Contains("\"routine.hi\"") && l.Contains("\"refused\"")), string.Join("\n", audit.TakeLast(4)));

            // The file is re-read when it changes.
            Thread.Sleep(50);
            File.WriteAllText(file, """{"routines":[{"id":"only","label":"Only","steps":[{"type":"display.wake"}]}]}""");
            File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(5));
            pt.Handle(c, MessageType.RoutineRequest, Req(new { op = "catalog" }));
            Thread.Sleep(100);
            Check("edited routines.json is picked up on the next catalog", c.LastCatalog().GetProperty("routines").EnumerateArray().Select(r => r.GetProperty("id").GetString()).SequenceEqual(["only"]));

            var fi = new FileInfo(file);
            var acl = fi.GetAccessControl();
            acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null), FileSystemRights.Write, AccessControlType.Allow));
            fi.SetAccessControl(acl);
            File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(10));
            pt.Handle(c, MessageType.RoutineRequest, Req(new { op = "catalog" }));
            Thread.Sleep(100);
            var refusedCat = c.LastCatalog();
            Check("a routines.json others can write is refused: built-ins instead",
                refusedCat.GetProperty("routines").GetArrayLength() == 7 && refusedCat.GetProperty("errors").EnumerateArray().Any(e => e.GetString()!.Contains("refused")));

            pt.Detach(c);
            try { Directory.Delete(dir, true); } catch (IOException) { }
        }
    }
}
