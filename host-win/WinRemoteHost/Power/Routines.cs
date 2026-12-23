using System.IO;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace WinRemote.Power;

// Routines: one-tap named sequences the host runs, with live step progress
// and a result summary (protocol 0x80-0x87).
//
// A routine is a list of steps from a fixed allow-list (StepTypes.All). The
// phone only ever names a routine and fills its declared params; it never
// sends a step, an argument or a command. Routines live in routines.json next
// to power-tools.json (host-win/routines.example.json shows the format); the
// host re-reads the file when it changes and drops a routine it can't check
// (the catalog lists why). A routine's risk is at least its riskiest step:
// low runs on a tap, medium needs confirm:true (slide), high needs the Face ID
// proof with action "routine.<id>".

enum StepState { Pending, Running, Ok, Warn, Failed, Skipped }

/// One argument a step type accepts. Kinds: enum, int, path (a WSL file
/// path the helper checks against the allowed roots), param ("$name" of a
/// routine param of type ParamType).
sealed record StepArg(string Name, string Kind, bool Required = false, string[]? Options = null,
    long Min = 0, long Max = 0, string? ParamType = null);

/// An allow-listed step type. Needs: "wsl" (the WSL helper) or a capability
/// ("restartSession") the routine is unavailable without.
sealed record StepType(string Type, Risk Risk, string Label, StepArg[] Args, int TimeoutSec, string? Needs = null);

static class StepTypes
{
    public static readonly StepType[] All =
    [
        new("wsl.mode", Risk.Low, "WSL memory mode", [new("mode", "enum", true, ["game", "night"])], 30, "wsl"),
        new("check.disks", Risk.Low, "Disk floors", [new("floorGiB", "int", Min: 1, Max: 4096)], 30),
        new("check.sessions", Risk.Low, "Sessions up", [], 30, "wsl"),
        new("check.tailscale", Risk.Low, "Tailscale up", [], 30),
        new("check.accounts", Risk.Low, "Accounts room", [new("minRoomPct", "int", Min: 1, Max: 100)], 10),
        new("pc.lock", Risk.Low, "Lock the PC", [], 10),
        new("display.wake", Risk.Low, "Wake the screen", [], 10),
        new("report.sessions", Risk.Low, "Sessions", [], 30, "wsl"),
        new("report.accounts", Risk.Low, "Account usage", [], 10),
        new("report.disks", Risk.Low, "Disk space", [new("floorGiB", "int", Min: 1, Max: 4096)], 30),
        new("file.tail", Risk.Low, "Last lines of a file", [new("path", "path", true), new("lines", "int", Min: 1, Max: 40)], 20, "wsl"),
        new("storage.check", Risk.Low, "Storage check", [], 60, "wsl"),
        new("storage.report", Risk.Low, "Storage report", [], 60, "wsl"),
        // The Windows restart task: saves the session list, restarts WSL, reopens each session.
        new("wsl.restartReopen", Risk.High, "Restart WSL and reopen sessions", [], 1000, "wsl"),
        new("session.restart", Risk.High, "Restart a session", [new("session", "param", true, ParamType: "sessionRef")], 180, "restartSession"),
    ];

    public static StepType? Find(string type) => All.FirstOrDefault(t => t.Type == type);
}

sealed record RoutineParam(string Name, string Type, string Label);

sealed record StepDef(string Id, string Type, string Label, IReadOnlyDictionary<string, object> Args, bool StopOnFail, Risk Risk);

sealed record RoutineDef(string Id, string Label, string Summary, string Symbol, Risk Risk, RoutineParam[] Params, StepDef[] Steps)
{
    /// What the routine can't run without (union of its steps' needs).
    public IEnumerable<string> Needs => Steps.Select(s => StepTypes.Find(s.Type)?.Needs).OfType<string>().Distinct();
    public string ProofAction => "routine." + Id;
}

/// Reads and checks routines.json. A bad routine is dropped with a reason;
/// the others still load.
static class RoutineConfig
{
    static readonly Regex IdRx = new("^[a-z0-9][a-z0-9-]{0,31}$");
    static readonly Regex ParamRx = new("^[a-z][A-Za-z0-9]{0,19}$");
    static readonly Regex SymbolRx = new("^[a-z0-9.]{1,60}$");
    static readonly string[] ParamTypes = ["sessionRef"];
    static readonly JsonDocumentOptions Doc = new() { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true };
    public const int MaxSteps = 20, MaxRoutines = 30;

    public static string DefaultPath(string powerToolsFile) =>
        Path.Combine(Path.GetDirectoryName(powerToolsFile) ?? ".", "routines.json");

    /// The routines a fresh install offers (same as host-win/routines.example.json,
    /// minus the personal file path: Morning check tails the file only when
    /// routines.json names it).
    public const string DefaultJson = """
    {
      "version": 1,
      "routines": [
        { "id": "away", "label": "Away mode", "symbol": "figure.walk.departure", "risk": "medium",
          "summary": "Game mode off, checks disks, sessions, Tailscale and account room, then locks the PC.",
          "steps": [
            { "type": "wsl.mode", "label": "Game mode off", "args": { "mode": "night" } },
            { "type": "check.disks" },
            { "type": "check.sessions" },
            { "type": "check.tailscale" },
            { "type": "check.accounts" },
            { "type": "pc.lock" }
          ] },
        { "id": "game", "label": "Game mode", "symbol": "gamecontroller", "risk": "low",
          "summary": "Holds Claude sessions to about 14 GB so games get the memory.",
          "steps": [ { "type": "wsl.mode", "label": "Game mode on", "args": { "mode": "game" } } ] },
        { "id": "morning", "label": "Morning check", "symbol": "sun.horizon", "risk": "low",
          "summary": "Read-only: sessions and who is waiting, account usage and disk space.",
          "steps": [ { "type": "report.sessions" }, { "type": "report.accounts" }, { "type": "report.disks" } ] },
        { "id": "restart-session", "label": "Restart stuck session", "symbol": "arrow.clockwise.circle", "risk": "high",
          "summary": "Restarts one session with its conversation (--resume) and Remote Control.",
          "params": [ { "name": "session", "type": "sessionRef", "label": "Session" } ],
          "steps": [ { "type": "session.restart", "args": { "session": "$session" } } ] },
        { "id": "restart-wsl", "label": "Restart WSL + reopen", "symbol": "arrow.triangle.2.circlepath", "risk": "high",
          "summary": "Restarts WSL, then reopens every session whose Reopen switch is on.",
          "steps": [ { "type": "report.sessions", "label": "Sessions before" }, { "type": "storage.check" },
                     { "type": "wsl.restartReopen", "label": "Restart and reopen" } ] },
        { "id": "cleanup", "label": "Clean up", "symbol": "externaldrive.badge.checkmark", "risk": "low",
          "summary": "Runs the storage check and reports what takes room. Never deletes anything.",
          "steps": [ { "type": "storage.check" }, { "type": "report.disks" }, { "type": "storage.report" } ] },
        { "id": "wake", "label": "Wake screen", "symbol": "sun.max", "risk": "low",
          "summary": "Nudges the pointer so the PC's screen comes on.",
          "steps": [ { "type": "display.wake" } ] }
      ]
    }
    """;

    public static (List<RoutineDef> routines, List<string> errors) Parse(string json)
    {
        var routines = new List<RoutineDef>();
        var errors = new List<string>();
        JsonDocument doc;
        try { doc = JsonDocument.Parse(json, Doc); }
        catch (JsonException e) { errors.Add($"not valid JSON: {e.Message}"); return (routines, errors); }
        using (doc)
        {
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) { errors.Add("the file must hold a JSON object"); return (routines, errors); }
            foreach (var p in root.EnumerateObject())
                if (p.Name is not ("version" or "routines" or "$comment")) errors.Add($"unknown top-level key '{p.Name}' (ignored)");
            if (!root.TryGetProperty("routines", out var list) || list.ValueKind != JsonValueKind.Array)
            {
                errors.Add("'routines' must be an array");
                return (routines, errors);
            }
            int i = 0;
            foreach (var r in list.EnumerateArray())
            {
                i++;
                if (routines.Count >= MaxRoutines) { errors.Add($"more than {MaxRoutines} routines; the rest are ignored"); break; }
                var (def, error) = ParseRoutine(r);
                string name = r.ValueKind == JsonValueKind.Object && r.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
                    ? idEl.GetString()! : $"#{i}";
                if (def is null) { errors.Add($"routine '{Clip(name)}' skipped: {error}"); continue; }
                if (routines.Any(x => x.Id == def.Id)) { errors.Add($"routine '{def.Id}' skipped: the id is used twice"); continue; }
                routines.Add(def);
            }
        }
        return (routines, errors);
    }

    static string Clip(string s) => s.Length > 32 ? s[..32] : s;

    static bool PlainText(string s, int max) => s.Length >= 1 && s.Length <= max && !s.Any(char.IsControl);

    static Risk? ParseRisk(string? s) => s switch { "low" => Risk.Low, "medium" => Risk.Medium, "high" => Risk.High, _ => null };

    static (RoutineDef? def, string? error) ParseRoutine(JsonElement r)
    {
        if (r.ValueKind != JsonValueKind.Object) return (null, "not an object");
        string? Str(string key) => r.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        foreach (var p in r.EnumerateObject())
            if (p.Name is not ("id" or "label" or "summary" or "symbol" or "risk" or "params" or "steps" or "$comment"))
                return (null, $"unknown key '{p.Name}'");
        var id = Str("id");
        if (id is null || !IdRx.IsMatch(id)) return (null, "id must be 1-32 of a-z, 0-9 and -, starting with a letter or digit");
        var label = Str("label");
        if (label is null || !PlainText(label, 40)) return (null, "label must be 1-40 characters of plain text");
        var summary = Str("summary") ?? "";
        if (summary.Length > 0 && !PlainText(summary, 200)) return (null, "summary must be plain text, at most 200 characters");
        var symbol = Str("symbol") ?? "bolt";
        if (!SymbolRx.IsMatch(symbol)) return (null, "symbol must be an SF Symbol name (a-z, 0-9 and dots)");
        Risk declared = Risk.Low;
        if (r.TryGetProperty("risk", out var riskEl))
        {
            if (ParseRisk(riskEl.ValueKind == JsonValueKind.String ? riskEl.GetString() : null) is not { } rk) return (null, "risk must be low, medium or high");
            declared = rk;
        }

        var prms = new List<RoutineParam>();
        if (r.TryGetProperty("params", out var pl))
        {
            if (pl.ValueKind != JsonValueKind.Array) return (null, "params must be an array");
            foreach (var p in pl.EnumerateArray())
            {
                if (p.ValueKind != JsonValueKind.Object) return (null, "a param is not an object");
                foreach (var k in p.EnumerateObject())
                    if (k.Name is not ("name" or "type" or "label")) return (null, $"param has unknown key '{k.Name}'");
                string? n = p.TryGetProperty("name", out var nv) && nv.ValueKind == JsonValueKind.String ? nv.GetString() : null;
                string? t = p.TryGetProperty("type", out var tv) && tv.ValueKind == JsonValueKind.String ? tv.GetString() : null;
                string l = p.TryGetProperty("label", out var lv) && lv.ValueKind == JsonValueKind.String ? lv.GetString()! : n ?? "";
                if (n is null || !ParamRx.IsMatch(n)) return (null, "param name must be a short camelCase word");
                if (t is null || !ParamTypes.Contains(t)) return (null, $"param '{n}' type must be one of {string.Join(", ", ParamTypes)}");
                if (!PlainText(l, 40)) return (null, $"param '{n}' label must be 1-40 characters of plain text");
                if (prms.Any(x => x.Name == n)) return (null, $"param '{n}' is declared twice");
                prms.Add(new RoutineParam(n, t, l));
            }
            if (prms.Count > 3) return (null, "at most 3 params");
        }

        if (!r.TryGetProperty("steps", out var sl) || sl.ValueKind != JsonValueKind.Array) return (null, "steps must be an array");
        var steps = new List<StepDef>();
        foreach (var s in sl.EnumerateArray())
        {
            if (steps.Count >= MaxSteps) return (null, $"more than {MaxSteps} steps");
            var (step, err) = ParseStep(s, steps.Count + 1, prms);
            if (step is null) return (null, $"step {steps.Count + 1}: {err}");
            steps.Add(step);
        }
        if (steps.Count == 0) return (null, "a routine needs at least one step");
        foreach (var p in prms)
            if (!steps.Any(s => s.Args.Values.OfType<string>().Contains("$" + p.Name)))
                return (null, $"param '{p.Name}' is not used by any step");

        var risk = (Risk)Math.Max((int)declared, steps.Max(s => (int)s.Risk));
        return (new RoutineDef(id, label, summary, symbol, risk, prms.ToArray(), steps.ToArray()), null);
    }

    static (StepDef? step, string? error) ParseStep(JsonElement s, int n, List<RoutineParam> prms)
    {
        if (s.ValueKind != JsonValueKind.Object) return (null, "not an object");
        foreach (var p in s.EnumerateObject())
            if (p.Name is not ("type" or "label" or "args" or "onFail" or "$comment")) return (null, $"unknown key '{p.Name}'");
        string? type = s.TryGetProperty("type", out var tv) && tv.ValueKind == JsonValueKind.String ? tv.GetString() : null;
        if (type is null || StepTypes.Find(type) is not { } st) return (null, $"unknown step type '{Clip(type ?? "")}' (allowed: {string.Join(", ", StepTypes.All.Select(t => t.Type))})");
        string label = st.Label;
        if (s.TryGetProperty("label", out var lv))
        {
            if (lv.ValueKind != JsonValueKind.String || !PlainText(lv.GetString()!, 40)) return (null, "label must be 1-40 characters of plain text");
            label = lv.GetString()!;
        }
        bool stop = false;
        if (s.TryGetProperty("onFail", out var of))
        {
            var v = of.ValueKind == JsonValueKind.String ? of.GetString() : null;
            if (v is not ("stop" or "continue")) return (null, "onFail must be stop or continue");
            stop = v == "stop";
        }
        var args = new Dictionary<string, object>();
        var given = new Dictionary<string, JsonElement>();
        if (s.TryGetProperty("args", out var av))
        {
            if (av.ValueKind != JsonValueKind.Object) return (null, "args must be an object");
            foreach (var a in av.EnumerateObject()) given[a.Name] = a.Value;
        }
        foreach (var name in given.Keys)
            if (st.Args.All(a => a.Name != name)) return (null, $"{type} takes no argument '{Clip(name)}'");
        foreach (var a in st.Args)
        {
            if (!given.TryGetValue(a.Name, out var v))
            {
                if (a.Required) return (null, $"{type} needs '{a.Name}'");
                continue;
            }
            switch (a.Kind)
            {
                case "enum":
                    if (v.ValueKind != JsonValueKind.String || !(a.Options ?? []).Contains(v.GetString()))
                        return (null, $"'{a.Name}' must be one of {string.Join(", ", a.Options ?? [])}");
                    args[a.Name] = v.GetString()!;
                    break;
                case "int":
                    if (v.ValueKind != JsonValueKind.Number || !v.TryGetInt64(out var i) || i < a.Min || i > a.Max)
                        return (null, $"'{a.Name}' must be a whole number {a.Min}..{a.Max}");
                    args[a.Name] = i;
                    break;
                case "path":
                    {
                        if (v.ValueKind != JsonValueKind.String) return (null, $"'{a.Name}' must be a string");
                        if (CheckPath(v.GetString()!) is { } perr) return (null, $"'{a.Name}': {perr}");
                        args[a.Name] = v.GetString()!;
                    }
                    break;
                case "param":
                    {
                        var ref_ = v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
                        var p = ref_.StartsWith('$') ? prms.FirstOrDefault(x => x.Name == ref_[1..]) : null;
                        if (p is null) return (null, $"'{a.Name}' must name a declared param as \"$name\"");
                        if (a.ParamType is not null && p.Type != a.ParamType) return (null, $"'{a.Name}' needs a {a.ParamType} param");
                        args[a.Name] = ref_;
                        break;
                    }
                default: return (null, $"argument kind {a.Kind} unknown");
            }
        }
        return (new StepDef($"s{n}", type, label, args, stop, st.Risk), null);
    }

    /// A WSL file path a routine may name: absolute or under ~, no "..",
    /// no control characters. The helper still resolves it (no symlink out)
    /// and checks it against the allowed roots before reading.
    public static string? CheckPath(string p)
    {
        if (p.Length is 0 or > 1024) return "path must be 1-1024 characters";
        if (!(p.StartsWith('/') || p.StartsWith("~/"))) return "path must start with / or ~/";
        if (p.Any(char.IsControl)) return "path has control characters";
        if (p.Split('/').Any(seg => seg == "..")) return "path may not contain ..";
        return null;
    }
}

/// One step's live state, as the phone sees it.
sealed class StepRun
{
    public required string Id { get; init; }
    public required string Type { get; init; }
    public required string Label { get; init; }
    public StepState State { get; set; } = StepState.Pending;
    public string? Detail { get; set; }
    public string[]? Lines { get; set; }
}

/// One run of a routine: the state the host pushes in routineUpdate.
sealed class RoutineRun
{
    public required string RequestId { get; init; }
    public required string RoutineId { get; init; }
    public required string Label { get; init; }
    /// running, done, partial, failed, cancelled
    public string State { get; set; } = "running";
    public required List<StepRun> Steps { get; init; }
    public DateTime StartedAt { get; init; } = DateTime.UtcNow;
    public DateTime? FinishedAt { get; set; }
    public string? Summary { get; set; }

    public bool Finished => State != "running";

    public object ToWire() => new
    {
        id = RequestId,
        routine = RoutineId,
        label = Label,
        state = State,
        summary = Summary,
        steps = Steps.Select(s => new
        {
            id = s.Id, type = s.Type, label = s.Label,
            state = s.State.ToString().ToLowerInvariant(),
            detail = s.Detail,
            lines = s.Lines,
        }),
        startedAt = StartedAt.ToString("O"),
        finishedAt = FinishedAt?.ToString("O"),
    };
}

sealed record StepOutcome(StepState State, string? Detail, string[]? Lines = null)
{
    public static StepOutcome Ok(string? detail, string[]? lines = null) => new(StepState.Ok, detail, lines);
    public static StepOutcome Warn(string? detail, string[]? lines = null) => new(StepState.Warn, detail, lines);
    public static StepOutcome Fail(string? detail, string[]? lines = null) => new(StepState.Failed, detail, lines);
}

/// Runs one allow-listed step. `args` are the step's arguments with routine
/// params filled in (strings and longs only).
interface IStepExecutor
{
    Task<StepOutcome> RunAsync(StepDef step, IReadOnlyDictionary<string, object> args, CancellationToken ct);
}

static class RoutineRunner
{
    /// Tests shorten it; real step types carry their own timeouts.
    internal static double TimeoutScale = 1.0;

    public static RoutineRun NewRun(RoutineDef def, string requestId) => new()
    {
        RequestId = requestId, RoutineId = def.Id, Label = def.Label,
        Steps = def.Steps.Select(s => new StepRun { Id = s.Id, Type = s.Type, Label = s.Label }).ToList(),
    };

    /// The step's arguments with "$param" replaced by the routine's values.
    public static IReadOnlyDictionary<string, object> Resolve(StepDef step, IReadOnlyDictionary<string, string> parameters)
    {
        var o = new Dictionary<string, object>();
        foreach (var (k, v) in step.Args)
            o[k] = v is string s && s.StartsWith('$') && parameters.TryGetValue(s[1..], out var pv) ? pv : v;
        return o;
    }

    /// Steps run one after another. A step that throws or times out fails;
    /// a failed step with onFail "stop" skips the rest, otherwise the next
    /// step runs and the routine ends "partial". `progress` gets the run
    /// after every change (the caller sends it on).
    public static async Task<RoutineRun> RunAsync(RoutineDef def, RoutineRun run, IReadOnlyDictionary<string, string> parameters,
        IStepExecutor exec, Action<RoutineRun> progress, CancellationToken ct)
    {
        bool stopped = false, cancelled = false, anyFailed = false;
        for (int i = 0; i < def.Steps.Length; i++)
        {
            var step = def.Steps[i];
            var sr = run.Steps[i];
            if (stopped || cancelled || ct.IsCancellationRequested)
            {
                cancelled |= ct.IsCancellationRequested && !stopped;
                sr.State = StepState.Skipped;
                sr.Detail = stopped ? "skipped: an earlier step failed" : "skipped: cancelled";
                continue;
            }
            sr.State = StepState.Running;
            progress(run);
            var type = StepTypes.Find(step.Type)!;
            using var stepCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            stepCts.CancelAfter(TimeSpan.FromSeconds(Math.Max(0.05, type.TimeoutSec * TimeoutScale)));
            StepOutcome outcome;
            try
            {
                var work = exec.RunAsync(step, Resolve(step, parameters), stepCts.Token);
                // A step that ignores its token still ends the wait at the timeout.
                var done = await Task.WhenAny(work, Task.Delay(Timeout.Infinite, stepCts.Token));
                if (done != work) throw new OperationCanceledException(stepCts.Token);
                outcome = await work;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                outcome = StepOutcome.Fail("cancelled");
                cancelled = true;
            }
            catch (OperationCanceledException)
            {
                outcome = StepOutcome.Fail($"timed out after {type.TimeoutSec * TimeoutScale:0.#} s");
            }
            catch (Exception e)
            {
                outcome = StepOutcome.Fail(e is HelperException or InvalidOperationException or ArgumentException or IOException
                    ? e.Message : $"{e.GetType().Name}: {e.Message}");
            }
            sr.State = outcome.State is StepState.Ok or StepState.Warn or StepState.Failed ? outcome.State : StepState.Failed;
            sr.Detail = outcome.Detail;
            sr.Lines = outcome.Lines is { Length: > 0 } l ? l.Take(60).Select(x => x.Length > 300 ? x[..300] : x).ToArray() : null;
            if (sr.State == StepState.Failed)
            {
                anyFailed = true;
                if (step.StopOnFail && !cancelled) stopped = true;
            }
            progress(run);
        }
        run.State = cancelled ? "cancelled" : stopped ? "failed" : anyFailed ? "partial" : "done";
        run.FinishedAt = DateTime.UtcNow;
        run.Summary = Summarize(run);
        progress(run);
        return run;
    }

    /// "5 of 6 steps OK, 1 warning: M: 21 GiB free (floor 25)".
    public static string Summarize(RoutineRun run)
    {
        int total = run.Steps.Count;
        int ok = run.Steps.Count(s => s.State == StepState.Ok);
        int warn = run.Steps.Count(s => s.State == StepState.Warn);
        int failed = run.Steps.Count(s => s.State == StepState.Failed);
        int skipped = run.Steps.Count(s => s.State == StepState.Skipped);
        var parts = new List<string> { total == 1 ? (ok == 1 ? "Done" : "1 step") : $"{ok} of {total} steps OK" };
        if (warn > 0) parts.Add(warn == 1 ? "1 warning" : $"{warn} warnings");
        if (failed > 0) parts.Add(failed == 1 ? "1 failed" : $"{failed} failed");
        if (skipped > 0) parts.Add($"{skipped} skipped");
        var first = run.Steps.FirstOrDefault(s => s.State == StepState.Failed) ?? run.Steps.FirstOrDefault(s => s.State == StepState.Warn);
        var head = run.State == "cancelled" ? "Cancelled · " : "";
        var text = head + string.Join(", ", parts);
        if (first?.Detail is { Length: > 0 } d) text += $": {first.Label}: {d}";
        return text.Length > 300 ? text[..300] : text;
    }
}

/// Phone numbers, emails and key-looking strings out of text that goes to
/// the phone (the handoff file's last lines). The WSL helper redacts too.
static partial class Redact
{
    [GeneratedRegex(@"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}")] private static partial Regex Email();
    [GeneratedRegex(@"(?<![\w])(?:\+?1[\s.\-]?)?\(?\d{3}\)?[\s.\-]?\d{3}[\s.\-]?\d{4}(?![\w])")] private static partial Regex Phone();
    [GeneratedRegex(@"(?<!\w)\+\d{8,15}(?!\w)")] private static partial Regex Intl();
    [GeneratedRegex(@"(?:…|\.\.\.)\s?\d{4}(?!\d)")] private static partial Regex PhoneTail();
    [GeneratedRegex(@"\b(?:sk|pk|rk|xox[abpr]|gh[pousr])[-_][A-Za-z0-9_\-]{12,}\b")] private static partial Regex Key();

    public static string Line(string s)
    {
        s = Email().Replace(s, "[email]");
        s = Key().Replace(s, "[key]");
        s = Intl().Replace(s, "[phone]");
        s = Phone().Replace(s, "[phone]");
        s = PhoneTail().Replace(s, "…[phone]");
        return s;
    }
}
