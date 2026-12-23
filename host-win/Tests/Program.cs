extern alias svc;

using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using WinRemote;
using Policy = svc::WinRemoteSvc.HelperPolicy;
using HelperAction = svc::WinRemoteSvc.HelperAction;
using SvcService = svc::WinRemoteSvc.SecureService;

int passed = 0, failed = 0;
void Check(string name, bool ok, string? detail = null)
{
    if (ok) { passed++; Console.WriteLine($"  ok    {name}"); }
    else { failed++; Console.WriteLine($"  FAIL  {name}{(detail is null ? "" : ": " + detail)}"); }
}

Console.WriteLine("NonceBook");
{
    var now = new DateTime(2026, 12, 22, 12, 0, 0, DateTimeKind.Utc);
    var book = new NonceBook(() => now);
    var a = book.Issue();
    Check("issued nonce is 32 bytes", a.Length == 32);
    Check("consumed once", book.Consume(a));
    Check("not twice", !book.Consume(a));
    Check("unknown nonce refused", !book.Consume(new byte[32]));
    var b = book.Issue();
    now += SecureConstants.NonceLifetime + TimeSpan.FromSeconds(1);
    Check("expired nonce refused", !book.Consume(b));
}

Console.WriteLine("SecureCodec");
{
    var tok = Enumerable.Range(0, 32).Select(i => (byte)i).ToArray();
    var p = SecureCodec.Start(tok, 1920, 30, 6_000_000, @"\\.\DISPLAY6");
    bool ok = SecureCodec.TryParseStart(p, out var t2, out var w, out var fps, out var bps, out var disp);
    Check("start round-trips", ok && t2.SequenceEqual(tok) && w == 1920 && fps == 30 && bps == 6_000_000 && disp == @"\\.\DISPLAY6");
    Check("start without display", SecureCodec.TryParseStart(SecureCodec.Start(tok, 1280, 24, 1, null), out _, out _, out _, out _, out var d2) && d2 is null);
    Check("truncated start refused", !SecureCodec.TryParseStart(p[..39], out _, out _, out _, out _, out _));
    Check("key input accepted", SecureCodec.TryParseInput(SecureCodec.Input(MessageType.Key, [1, 0, 36, 0, 0]), out var kt, out var kp) && kt == MessageType.Key && kp.Length == 5);
    foreach (var bad in new[] { MessageType.Hello, MessageType.ClipboardText, MessageType.SelectDisplay, MessageType.SetQuality2, MessageType.SecureAttention })
        Check($"{bad} not accepted as pipe input", !SecureCodec.TryParseInput(SecureCodec.Input(bad, [0]), out _, out _));
    Check("empty input refused", !SecureCodec.TryParseInput([], out _, out _));
}

Console.WriteLine("Secure desktop names");
Check("Default is the user's", !SecureConstants.IsSecureDesktop("Default"));
Check("default (case) is the user's", !SecureConstants.IsSecureDesktop("default"));
Check("Winlogon is secure", SecureConstants.IsSecureDesktop("Winlogon"));
Check("Screen-saver is secure", SecureConstants.IsSecureDesktop("Screen-saver"));
Check("unknown (null) is not", !SecureConstants.IsSecureDesktop(null) && !SecureConstants.IsSecureDesktop(""));

Console.WriteLine("Pipe ACLs");
{
    string user = WindowsIdentity.GetCurrent().User!.Value;
    var sd = new RawSecurityDescriptor(SecureConstants.HelperPipeSddl(user));
    Check("helper pipe owner is SYSTEM", sd.Owner?.Value == SecureConstants.SystemSid);
    var aces = sd.DiscretionaryAcl!.Cast<CommonAce>().ToList();
    Check("DACL is protected (no inherited entries)", (sd.ControlFlags & ControlFlags.DiscretionaryAclProtected) != 0);
    Check("network logons denied first", aces[0].AceQualifier == AceQualifier.AccessDenied && aces[0].SecurityIdentifier.Value == "S-1-5-2");
    Check("SYSTEM allowed", aces.Any(a => a.AceQualifier == AceQualifier.AccessAllowed && a.SecurityIdentifier.Value == SecureConstants.SystemSid));
    Check("the console user allowed", aces.Any(a => a.AceQualifier == AceQualifier.AccessAllowed && a.SecurityIdentifier.Value == user));
    Check("exactly three entries (no Everyone, no Users)", aces.Count == 3);
    var none = new RawSecurityDescriptor(SecureConstants.HelperPipeSddl(null));
    Check("no user signed in: SYSTEM only", none.DiscretionaryAcl!.Cast<CommonAce>().Count(a => a.AceQualifier == AceQualifier.AccessAllowed) == 1);
    var svcSd = new RawSecurityDescriptor(SecureConstants.ServicePipeSddl);
    Check("service pipe: SYSTEM only", svcSd.DiscretionaryAcl!.Cast<CommonAce>().Where(a => a.AceQualifier == AceQualifier.AccessAllowed)
        .All(a => a.SecurityIdentifier.Value == SecureConstants.SystemSid));
}

Console.WriteLine("Pipe owner check (a user-owned pipe can't pose as the helper)");
{
    string name = "WinRemoteSecureUnitTest-" + Environment.ProcessId;
    string me = WindowsIdentity.GetCurrent().User!.Value;
    var sec = new PipeSecurity();
    sec.SetSecurityDescriptorSddlForm($"D:P(A;;GA;;;SY)(A;;GA;;;{me})");
    using var server = NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
        PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 4096, 4096, sec);
    var wait = server.WaitForConnectionAsync();
    using var client = new NamedPipeClientStream(".", name, PipeDirection.InOut);
    client.Connect(2000);
    wait.Wait(2000);
    Check("our own pipe is owned by us", PipeInterop.OwnerIs(client, me));
    Check("so the SYSTEM check rejects it", !PipeInterop.OwnerIs(client, SecureConstants.SystemSid));
    Check("server sees our pid", PipeInterop.ClientProcessId(server) == (uint)Environment.ProcessId);
    bool second;
    try
    {
        using var squat = NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
            PipeOptions.FirstPipeInstance, 4096, 4096, sec);
        second = true;
    }
    catch (IOException) { second = false; }
    catch (UnauthorizedAccessException) { second = false; }
    Check("FirstPipeInstance: a second server for the name is refused", !second);
}

Console.WriteLine("Service helper policy");
Check("no helper: start", Policy.Decide(1, null) == HelperAction.Start);
Check("helper in console session: keep", Policy.Decide(1, 1) == HelperAction.None);
Check("console moved to session 2: restart", Policy.Decide(2, 1) == HelperAction.Restart);
Check("no console (mid-switch): wait", Policy.Decide(Policy.NoConsole, 1) == HelperAction.None && Policy.Decide(Policy.NoConsole, null) == HelperAction.None);
Check("sign-in to the console session: restart", Policy.Decide(1, 1, logonChange: true, changedSession: 1) == HelperAction.Restart);
Check("sign-in elsewhere (RDP session 3): keep", Policy.Decide(1, 1, logonChange: true, changedSession: 3) == HelperAction.None);
Check("backoff 0, 1, 2, 4 ... 60 s", Policy.Backoff(0) == 0 && Policy.Backoff(1) == 1 && Policy.Backoff(2) == 2 && Policy.Backoff(3) == 4 && Policy.Backoff(10) == 60);
Check("SoftwareSASGeneration 1 and 3 allow services; 0 and 2 don't",
    SvcService.AllowsServices(1) && SvcService.AllowsServices(3) && !SvcService.AllowsServices(0) && !SvcService.AllowsServices(2));

Console.WriteLine("Ctrl+Alt+Del becomes SendSAS, never injected");
{
    byte[] Key(bool down, ushort code, ushort mods) => [(byte)(down ? 1 : 0), (byte)(code >> 8), (byte)code, (byte)(mods >> 8), (byte)mods];
    var log = new List<string>();
    int sas = 0;
    using var inj = new InputInjector(dryRun: true, 2.0, 1.0, log.Add) { SecureAttention = () => { sas++; return true; } };
    inj.Handle(MessageType.Key, Key(true, 117, 1 | 4));     // Cmd(=Ctrl)+Option(=Alt)+Fwd-Delete
    inj.Handle(MessageType.Key, Key(false, 117, 1 | 4));
    Check("modifier bits: one SAS", sas == 1);
    Check("nothing injected for it", !log.Any(l => l.Contains("[dry-run] key")));
    log.Clear();
    inj.Handle(MessageType.Key, Key(true, 59, 0));          // latched Control
    inj.Handle(MessageType.Key, Key(true, 58, 0));          // latched Option
    inj.Handle(MessageType.Key, Key(true, 117, 0));
    inj.Handle(MessageType.Key, Key(false, 117, 0));
    Check("latched Ctrl and Alt: second SAS", sas == 2);
    Check("Delete itself not injected", !log.Any(l => l.Contains("vk 0x2E")));
    inj.Handle(MessageType.Key, Key(false, 58, 0));
    inj.Handle(MessageType.Key, Key(false, 59, 0));
    log.Clear();
    inj.Handle(MessageType.Key, Key(true, 117, 1));         // Ctrl+Delete only: a normal key
    inj.Handle(MessageType.Key, Key(false, 117, 1));
    Check("Ctrl+Delete alone is typed normally", sas == 2 && log.Any(l => l.Contains("vk 0x2E")));
    using var plain = new InputInjector(dryRun: true, 2.0, 1.0, log.Add);
    log.Clear();
    plain.Handle(MessageType.Key, Key(true, 117, 1 | 4));
    Check("no handler: keys go through as before", log.Any(l => l.Contains("vk 0x2E")));
}

Console.WriteLine("Typing on the secure desktop");
{
    var log = new List<string>();
    using var keys = new InputInjector(dryRun: true, 2.0, 1.0, log.Add) { TypeAsciiAsKeys = true };
    keys.Handle(MessageType.Text, "A1"u8.ToArray());
    Check("ASCII as virtual keys: Shift+A, 1 = 6 events", log.Any(l => l.Contains("(6 INPUTs)")), string.Join(" | ", log));
    log.Clear();
    keys.Handle(MessageType.Text, "é"u8.ToArray());
    Check("non-ASCII still Unicode (2 events)", log.Any(l => l.Contains("(2 INPUTs)")), string.Join(" | ", log));
    log.Clear();
    using var uni = new InputInjector(dryRun: true, 2.0, 1.0, log.Add);
    uni.Handle(MessageType.Text, "A1"u8.ToArray());
    Check("normal desktop: Unicode as before (4 events)", log.Any(l => l.Contains("(4 INPUTs)")), string.Join(" | ", log));
}

PowerToolsTests.Run(Check);
AwayTests.Run(Check);
FilesTests.Run(Check);
RoutineTests.Run(Check);

Console.WriteLine("Accounts requests (host is the gatekeeper)");
{
    static (bool ok, string line, string? err) V(string json)
    {
        bool ok = AccountsBridge.TryValidateRequest(System.Text.Encoding.UTF8.GetBytes(json), out var line, out _, out _, out var err);
        return (ok, line, err);
    }
    var sw = V("""{"id":"a1","op":"switchAll","provider":"claude","target":"claude-5"}""");
    Check("switchAll accepted", sw.ok, sw.err);
    Check("switchAll re-written with initiator phone", sw.line.Contains("\"initiator\":\"phone\"") && sw.line.Contains("\"target\":\"claude-5\""), sw.line);
    Check("switchAll without target accepted", V("""{"op":"switchAll","provider":"codex"}""").ok);
    Check("unknown op refused", !V("""{"op":"shell","cmd":"rm -rf /"}""").ok);
    Check("unknown field refused", !V("""{"op":"refresh","cmd":"x"}""").ok);
    Check("bad provider refused", !V("""{"op":"setActive","provider":"gpt","account":"x"}""").ok);
    Check("account id with a path refused", !V("""{"op":"setActive","provider":"claude","account":"../etc"}""").ok);
    Check("missing required field refused", !V("""{"op":"setActive","provider":"claude"}""").ok);
    Check("email as label refused", !V("""{"op":"rename","provider":"claude","account":"claude-1","label":"me@example.invalid"}""").ok);
    Check("label with newline refused", !V("{\"op\":\"rename\",\"provider\":\"claude\",\"account\":\"claude-1\",\"label\":\"a\\nb\"}").ok);
    Check("label accepted", V("""{"op":"rename","provider":"claude","account":"claude-1","label":"Main"}""").ok);
    Check("threshold 49 refused", !V("""{"op":"setAutoSwitch","provider":"claude","threshold":49}""").ok);
    Check("threshold 95.5 refused", !V("""{"op":"setAutoSwitch","provider":"claude","threshold":95.5}""").ok);
    Check("threshold 90 and mode auto accepted", V("""{"op":"setAutoSwitch","provider":"claude","threshold":90,"mode":"auto"}""").ok);
    Check("mode yolo refused", !V("""{"op":"setAutoSwitch","provider":"claude","mode":"yolo"}""").ok);
    Check("accept must be a bool", !V("""{"op":"answerSuggestion","provider":"claude","accept":"yes"}""").ok);
    Check("forceMove with uuid accepted", V("""{"op":"forceMove","provider":"claude","sessionId":"0b1c2d3e-4f50-4617-8899-aabbccddeeff"}""").ok);
    Check("bad request id refused", !V("""{"id":"a b","op":"refresh"}""").ok);
    Check("not JSON refused", !V("hello").ok);
    Check("array refused", !V("[1,2]").ok);
    Check("too large refused", !V("{\"op\":\"refresh\",\"x\":\"" + new string('a', AccountsBridge.MaxRequestBytes) + "\"}").ok);

    static bool I(string json, out string line) => AccountsBridge.TryValidateSignInInput(System.Text.Encoding.UTF8.GetBytes(json), out line, out _);
    Check("sign-in input accepted", I("""{"signInId":"abc123","text":" CODE-123 "}""", out var il) && il.Contains("\"text\":\"CODE-123\"") && il.Contains("signInInput"), il);
    Check("sign-in input with control char refused", !I("{\"signInId\":\"abc123\",\"text\":\"a\\u0003\"}", out _));
    Check("sign-in input extra field refused", !I("""{"signInId":"abc123","text":"x","op":"refresh"}""", out _));
    Check("sign-in input bad id refused", !I("""{"signInId":"ABC;","text":"x"}""", out _));

    Check("helper snapshot line -> 0x68", AccountsBridge.MapHelperLine("""{"type":"snapshot","v":1}""")?.type == MessageType.AccountsSnapshot);
    Check("helper reply line -> 0x69", AccountsBridge.MapHelperLine("""{"type":"reply","id":"x","ok":true}""")?.type == MessageType.AccountsReply);
    Check("helper switch/signIn/alert -> 0x6A/0x6B/0x6C",
        AccountsBridge.MapHelperLine("""{"type":"switch"}""")?.type == MessageType.AccountsSwitch &&
        AccountsBridge.MapHelperLine("""{"type":"signIn"}""")?.type == MessageType.AccountsSignIn &&
        AccountsBridge.MapHelperLine("""{"type":"alert"}""")?.type == MessageType.AccountsAlert);
    Check("helper hello and junk dropped", AccountsBridge.MapHelperLine("""{"type":"hello"}""") is null && AccountsBridge.MapHelperLine("junk") is null);
    Check("message ids", (byte)MessageType.AccountsSubscribe == 0x60 && (byte)MessageType.AccountsSignInInput == 0x62 &&
        (byte)MessageType.AccountsSnapshot == 0x68 && (byte)MessageType.AccountsAlert == 0x6C);
    Check("helper remoteLinks/log/banner -> 0x8C/0x8D/0x8E",
        AccountsBridge.MapHelperLine("""{"type":"remoteLinks","sessions":[]}""")?.type == MessageType.AccountsRemoteLinks &&
        AccountsBridge.MapHelperLine("""{"type":"log","entries":[]}""")?.type == MessageType.AccountsLog &&
        AccountsBridge.MapHelperLine("""{"type":"banner","kind":"switched"}""")?.type == MessageType.AccountsBanner);
    Check("wave 3 ids", (byte)MessageType.AccountsRemoteLinks == 0x8C && (byte)MessageType.AccountsLog == 0x8D && (byte)MessageType.AccountsBanner == 0x8E);
    var ord = V("""{"op":"setOrder","provider":"claude","order":["claude-3","claude-1"]}""");
    Check("setOrder accepted", ord.ok && ord.line.Contains("[\"claude-3\",\"claude-1\"]"), ord.line + ord.err);
    Check("setOrder with a repeated id refused", !V("""{"op":"setOrder","provider":"claude","order":["claude-3","claude-3"]}""").ok);
    Check("setOrder with a path refused", !V("""{"op":"setOrder","provider":"claude","order":["../x"]}""").ok);
    Check("setOrder empty or not a list refused", !V("""{"op":"setOrder","provider":"claude","order":[]}""").ok &&
        !V("""{"op":"setOrder","provider":"claude","order":"claude-1"}""").ok);
    Check("idle wait 10 accepted, 0 and 61 refused", V("""{"op":"setAutoSwitch","provider":"claude","idleWaitMinutes":10}""").ok &&
        !V("""{"op":"setAutoSwitch","provider":"claude","idleWaitMinutes":0}""").ok &&
        !V("""{"op":"setAutoSwitch","provider":"claude","idleWaitMinutes":61}""").ok);
    var rf = V("""{"op":"setAutoSwitch","provider":"claude","roomFloor":15}""");
    Check("room floor 15 accepted, -1, 51 and 7.5 refused", rf.ok && rf.line.Contains("\"roomFloor\":15") &&
        !V("""{"op":"setAutoSwitch","provider":"claude","roomFloor":-1}""").ok &&
        !V("""{"op":"setAutoSwitch","provider":"claude","roomFloor":51}""").ok &&
        !V("""{"op":"setAutoSwitch","provider":"claude","roomFloor":7.5}""").ok, rf.line + rf.err);
    var pinOn = V("""{"op":"setAutoSwitch","provider":"claude","pin":"claude-4"}""");
    var pinOff = V("""{"op":"setAutoSwitch","provider":"claude","pin":""}""");
    Check("pin an account id accepted; empty pin becomes null", pinOn.ok && pinOn.line.Contains("\"pin\":\"claude-4\"") &&
        pinOff.ok && pinOff.line.Contains("\"pin\":null"), pinOn.line + " " + pinOff.line);
    Check("pin with a path or a number refused", !V("""{"op":"setAutoSwitch","provider":"claude","pin":"../x"}""").ok &&
        !V("""{"op":"setAutoSwitch","provider":"claude","pin":4}""").ok);
    Check("pin and room floor need no Face ID", !AccountsBridge.NeedsProof("setAutoSwitch", """{"pin":"claude-4"}"""));
    var undo = V("""{"op":"undoSwitch","provider":"claude"}""");
    Check("undoSwitch accepted with initiator phone", undo.ok && undo.line.Contains("\"initiator\":\"phone\""), undo.line);
    Check("log and prearm accepted", V("""{"op":"log","n":100}""").ok && V("""{"op":"prearm","provider":"claude","account":"claude-2"}""").ok);
    Check("which ops need Face ID", AccountsBridge.NeedsProof("switchAll", "{}") && AccountsBridge.NeedsProof("setActive", "{}") &&
        AccountsBridge.NeedsProof("undoSwitch", "{}") && AccountsBridge.NeedsProof("answerSuggestion", """{"accept":true}""") &&
        !AccountsBridge.NeedsProof("answerSuggestion", """{"accept":false}""") && !AccountsBridge.NeedsProof("setOrder", "{}") &&
        !AccountsBridge.NeedsProof("cancelSwitch", "{}"));
}

Console.WriteLine("Accounts: Move anyway needs the Face ID proof");
{
    var pairKey = Enumerable.Range(7, 32).Select(i => (byte)i).ToArray();
    var ck = ConfirmProof.DeriveKey(pairKey);
    var logs = new List<string>();
    using var bridge = new AccountsBridge(new AccountsBridge.Options("none", "/none", null), logs.Add,
        () => throw new InvalidOperationException("not started in this test"), confirmKey: ck);
    var got = new List<string>();
    void Req(string json) => bridge.Handle(MessageType.AccountsRequest, System.Text.Encoding.UTF8.GetBytes(json), (t, p) => got.Add(System.Text.Encoding.UTF8.GetString(p)));
    string Last() => got.Count > 0 ? got[^1] : "";
    const string sid = "0b1c2d3e-4f50-4617-8899-aabbccddeeff";
    Req($$"""{"id":"fm1","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
    using (var d = System.Text.Json.JsonDocument.Parse(Last()))
    {
        var r = d.RootElement;
        Check("forceMove without proof gets needsConfirm", r.GetProperty("needsConfirm").GetBoolean() && !r.GetProperty("ok").GetBoolean(), Last());
        var nonceHex = r.GetProperty("nonce").GetString()!;
        var nonce = Convert.FromHexString(nonceHex);
        var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["provider"] = "claude", ["sessionId"] = sid };
        var wrong = Convert.ToHexStringLower(ConfirmProof.Compute(ck, nonce, "fm1", "accounts.forceMove",
            new SortedDictionary<string, string>(StringComparer.Ordinal) { ["provider"] = "claude", ["sessionId"] = "0b1c2d3e-4f50-4617-8899-aabbccddee00" }));
        Req($$"""{"id":"fm1","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{nonceHex}}","proof":"{{wrong}}"}""");
        Check("proof for another session refused", Last().Contains("confirmation refused"), Last());
        Req($$"""{"id":"fm1","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{nonceHex}}","proof":"{{wrong}}"}""");
        Check("a refused nonce can't be retried", Last().Contains("no confirmation pending"), Last());
        Req($$"""{"id":"fm2","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
        using var d2 = System.Text.Json.JsonDocument.Parse(Last());
        var n2hex = d2.RootElement.GetProperty("nonce").GetString()!;
        var good = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(n2hex), "fm2", "accounts.forceMove", canon));
        Req($$"""{"id":"fm2","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{n2hex}}","proof":"{{good}}"}""");
        // The proof passed: the request went on to the helper (not running in this test).
        Check("valid proof passes the gate", Last().Contains("not running"), Last());
        Check("no confirmation left pending", bridge.PendingConfirms == 0);
        Req($$"""{"id":"fm3","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{n2hex}}","proof":"{{good}}"}""");
        Check("a proof for another id refused", Last().Contains("no confirmation pending"), Last());
        Req($$"""{"id":"fm4","op":"forceMove","provider":"claude","sessionId":"{{sid}}","proof":"xyz"}""");
        Check("malformed proof refused by validation", Last().Contains("64 lowercase hex"), Last());
        Req($$"""{"op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
        Check("forceMove without an id refused", Last().Contains("needs a request id"), Last());
        Req("""{"id":"x9","op":"rename","provider":"claude","account":"claude-2","label":"x","proof":"00"}""");
        Check("proof field refused on other ops", Last().Contains("unexpected field proof"), Last());
        var oldLife = AccountsBridge.NonceLifetime;
        AccountsBridge.NonceLifetime = TimeSpan.FromMilliseconds(1);
        Req($$"""{"id":"fm5","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
        using var d5 = System.Text.Json.JsonDocument.Parse(Last());
        var n5 = d5.RootElement.GetProperty("nonce").GetString()!;
        Thread.Sleep(20);
        var p5 = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(n5), "fm5", "accounts.forceMove", canon));
        Req($$"""{"id":"fm5","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{n5}}","proof":"{{p5}}"}""");
        Check("expired proof refused", Last().Contains("confirmation refused"), Last());
        AccountsBridge.NonceLifetime = oldLife;
    }
    using var noKey = new AccountsBridge(new AccountsBridge.Options("none", "/none", null), logs.Add, () => throw new InvalidOperationException());
    noKey.Handle(MessageType.AccountsRequest, System.Text.Encoding.UTF8.GetBytes($$"""{"id":"k1","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}"""),
        (t, p) => got.Add(System.Text.Encoding.UTF8.GetString(p)));
    Check("no confirm key: forceMove refused", Last().Contains("no confirm key"), Last());
    noKey.Handle(MessageType.AccountsRequest, System.Text.Encoding.UTF8.GetBytes("""{"id":"k2","op":"switchAll","provider":"claude"}"""),
        (t, p) => got.Add(System.Text.Encoding.UTF8.GetString(p)));
    Check("no confirm key: switchAll refused", Last().Contains("no confirm key"), Last());
}

Console.WriteLine("Accounts: switching accounts needs the Face ID proof");
{
    var ck = ConfirmProof.DeriveKey(Enumerable.Range(9, 32).Select(i => (byte)i).ToArray());
    using var bridge = new AccountsBridge(new AccountsBridge.Options("none", "/none", null), _ => { },
        () => throw new InvalidOperationException("not started in this test"), confirmKey: ck);
    var got = new List<string>();
    void Req(string json) => bridge.Handle(MessageType.AccountsRequest, System.Text.Encoding.UTF8.GetBytes(json), (t, p) => got.Add(System.Text.Encoding.UTF8.GetString(p)));
    string Nonce() { using var d = System.Text.Json.JsonDocument.Parse(got[^1]); return d.RootElement.TryGetProperty("nonce", out var n) ? n.GetString()! : ""; }
    string P(string id, string nonce, string op, params (string k, string v)[] kv)
    {
        var canon = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (var (k, v) in kv) canon[k] = v;
        return Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(nonce), id, "accounts." + op, canon));
    }
    Req("""{"id":"s1","op":"switchAll","provider":"claude","target":"claude-2"}""");
    var n1 = Nonce();
    Check("switchAll without proof gets needsConfirm", n1.Length == 64 && got[^1].Contains("needsConfirm"), got[^1]);
    Req($$"""{"id":"s1","op":"switchAll","provider":"claude","target":"claude-3","nonce":"{{n1}}","proof":"{{P("s1", n1, "switchAll", ("provider", "claude"), ("target", "claude-3"))}}"}""");
    Check("switchAll proof bound to the target: another target refused", got[^1].Contains("confirmation refused"), got[^1]);
    Req("""{"id":"s2","op":"switchAll","provider":"claude"}""");
    var n2 = Nonce();
    Req($$"""{"id":"s2","op":"switchAll","provider":"claude","nonce":"{{n2}}","proof":"{{P("s2", n2, "switchAll", ("provider", "claude"), ("target", ""))}}"}""");
    Check("switchAll to the best account with a good proof passes", got[^1].Contains("not running"), got[^1]);
    Req("""{"id":"u1","op":"undoSwitch","provider":"claude"}""");
    var n3 = Nonce();
    Req($$"""{"id":"u1","op":"undoSwitch","provider":"claude","nonce":"{{n3}}","proof":"{{P("u1", n3, "undoSwitch", ("provider", "claude"))}}"}""");
    Check("undoSwitch with a good proof passes", got[^1].Contains("not running"), got[^1]);
    Req("""{"id":"q1","op":"answerSuggestion","provider":"claude","accept":true}""");
    var n4 = Nonce();
    Req($$"""{"id":"q1","op":"answerSuggestion","provider":"claude","accept":true,"nonce":"{{n4}}","proof":"{{P("q1", n4, "answerSuggestion", ("provider", "claude"), ("accept", "true"))}}"}""");
    Check("accepting a suggestion with a good proof passes", got[^1].Contains("not running"), got[^1]);
    Req("""{"id":"q2","op":"answerSuggestion","provider":"claude","accept":false}""");
    Check("declining a suggestion needs no proof", got[^1].Contains("not running") && !got[^1].Contains("needsConfirm"), got[^1]);
    Req("""{"id":"a1","op":"setActive","provider":"claude","account":"claude-4"}""");
    var n5 = Nonce();
    Req($$"""{"id":"a1","op":"setActive","provider":"claude","account":"claude-4","nonce":"{{n5}}","proof":"{{P("a1", n5, "setActive", ("provider", "claude"), ("account", "claude-4"))}}"}""");
    Check("setActive with a good proof passes", got[^1].Contains("not running"), got[^1]);
    Req("""{"id":"o1","op":"setOrder","provider":"claude","order":["claude-2"]}""");
    Check("setOrder needs no proof", got[^1].Contains("not running"), got[^1]);
}

Console.WriteLine("Accounts requests go in the host's audit log");
{
    var dir = Path.Combine(Path.GetTempPath(), "cwbr-audit-" + Guid.NewGuid().ToString("N"));
    var audit = new WinRemote.Power.AuditLog(dir);
    var pairKey = Enumerable.Range(3, 32).Select(i => (byte)i).ToArray();
    var ck = ConfirmProof.DeriveKey(pairKey);
    var logs = new System.Collections.Concurrent.ConcurrentQueue<string>();
    // A stand-in helper that reads requests and says nothing (cmd's "more").
    var psi = new System.Diagnostics.ProcessStartInfo("cmd.exe", "/c more") { UseShellExecute = false, CreateNoWindow = true,
        RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
    using (var bridge = new AccountsBridge(new AccountsBridge.Options("none", "/none", null), logs.Enqueue, () => psi, confirmKey: ck) { Audit = audit })
    {
        bridge.Start();
        var end = Environment.TickCount64 + 10000;
        while (!bridge.Running && Environment.TickCount64 < end) Thread.Sleep(50);
        var got = new List<string>();
        void Req(string json) => bridge.Handle(MessageType.AccountsRequest, System.Text.Encoding.UTF8.GetBytes(json), (t, p) => got.Add(System.Text.Encoding.UTF8.GetString(p)), "test phone");
        const string sid = "0b1c2d3e-4f50-4617-8899-aabbccddeeff";
        Req("""{"id":"a1","op":"switchAll","provider":"claude","target":"claude-2"}""");
        using (var d = System.Text.Json.JsonDocument.Parse(got[^1]))
        {
            var nonce = d.RootElement.GetProperty("nonce").GetString()!;
            var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["provider"] = "claude", ["target"] = "claude-2" };
            var proof = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(nonce), "a1", "accounts.switchAll", canon));
            Req($$"""{"id":"a1","op":"switchAll","provider":"claude","target":"claude-2","nonce":"{{nonce}}","proof":"{{proof}}"}""");
        }
        Req("""{"id":"a2","op":"refresh"}""");
        Req("""{"id":"a3","op":"setActive","provider":"claude","account":"Bad Id"}""");
        Req($$"""{"id":"a4","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
        using (var d = System.Text.Json.JsonDocument.Parse(got[^1]))
        {
            var nonce = d.RootElement.GetProperty("nonce").GetString()!;
            Req($$"""{"id":"a4","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{nonce}}","proof":"{{new string('0', 64)}}"}""");
        }
        Req($$"""{"id":"a5","op":"forceMove","provider":"claude","sessionId":"{{sid}}"}""");
        using (var d = System.Text.Json.JsonDocument.Parse(got[^1]))
        {
            var nonce = d.RootElement.GetProperty("nonce").GetString()!;
            var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["provider"] = "claude", ["sessionId"] = sid };
            var proof = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(nonce), "a5", "accounts.forceMove", canon));
            Req($$"""{"id":"a5","op":"forceMove","provider":"claude","sessionId":"{{sid}}","nonce":"{{nonce}}","proof":"{{proof}}"}""");
        }
        bridge.Handle(MessageType.AccountsSignInInput, """{"signInId":"ab12","text":"SECRET-CODE-123"}"""u8.ToArray(), (t, p) => { }, "test phone");
        // The helper's answers.
        bridge.OnHelperLine("""{"type":"reply","id":"a1","op":"switchAll","ok":true}""");
        bridge.OnHelperLine("""{"type":"reply","id":"a5","op":"forceMove","ok":false,"error":"that session is not part of a running switch"}""");
        bridge.OnHelperLine("""{"type":"reply","id":"a2","op":"refresh","ok":true}""");
        var lines = audit.Tail(50).Select(e => e.ToString()).ToList();
        string? Line(string id, string state) => lines.FirstOrDefault(l => l.Contains($"\"id\":\"{id}\"") && l.Contains($"\"state\":\"{state}\""));
        Check("switchAll: who, fields and result", Line("a1", "done") is { } l1 && l1.Contains("accounts.switchAll") && l1.Contains("claude-2") && l1.Contains("test phone"), string.Join("\n", lines));
        Check("reads (refresh) are not audited", !lines.Any(l => l.Contains("\"a2\"")));
        Check("a refused request is audited", Line("a3", "refused") is not null);
        Check("a bad Face ID proof is audited", Line("a4", "refused") is { } l4 && l4.Contains("accounts.forceMove") && !l4.Contains("\"proof\""));
        Check("forceMove with the helper's answer", Line("a5", "failed") is { } l5 && l5.Contains("not part of a running switch") && l5.Contains(sid));
        Check("sign-in code: length only", lines.Any(l => l.Contains("accounts.signInInput") && l.Contains("15 chars")) && !lines.Any(l => l.Contains("SECRET-CODE")));
        Check("no needsConfirm or nonce lines", !lines.Any(l => l.Contains("nonce")));
    }
    try { Directory.Delete(dir, true); } catch { }
}

Console.WriteLine("Taskbar size for the phone's shelf (any DPI scale)");
{
    static Win32.RECT R(int l, int t, int r, int b) => new() { Left = l, Top = t, Right = r, Bottom = b };
    var tb = Displays.Taskbar(R(0, 0, 3840, 2160), R(0, 0, 3840, 2064));
    Check("150% bottom taskbar: 96 px, 4.4%", tb is ("bottom", 96, var f) && Math.Abs(f - 96.0 / 2160) < 1e-9, tb?.ToString());
    tb = Displays.Taskbar(R(-1920, 0, 0, 1080), R(-1920, 0, 0, 1032));
    Check("100% second monitor on the left: 48 px", tb is ("bottom", 48, _), tb?.ToString());
    tb = Displays.Taskbar(R(0, 0, 2560, 1440), R(0, 72, 2560, 1440));
    Check("top taskbar", tb is ("top", 72, _), tb?.ToString());
    tb = Displays.Taskbar(R(0, 0, 1920, 1080), R(62, 0, 1920, 1080));
    Check("left taskbar uses the width", tb is ("left", 62, var lf) && Math.Abs(lf - 62.0 / 1920) < 1e-9, tb?.ToString());
    Check("auto-hide (work = monitor): none", Displays.Taskbar(R(0, 0, 1920, 1080), R(0, 0, 1920, 1080)) is null);
    using var info = System.Text.Json.JsonDocument.Parse(Displays.InfoPayload(0, R(0, 0, 1920, 1080)));
    Check("displayInfo payload has display, size and scale", info.RootElement.GetProperty("display").GetInt32() == 0 && info.RootElement.TryGetProperty("scale", out _));
}

// End to end through wsl.exe with the real helper and a throwaway config.
// Set CWB_ACCOUNTS_E2E="<distro>|<linux path of cwb-accounts>|<linux path of a test config>".
if (Environment.GetEnvironmentVariable("CWB_ACCOUNTS_E2E") is { Length: > 0 } e2e)
{
    Console.WriteLine("Accounts bridge end to end (wsl.exe)");
    var parts = e2e.Split('|');
    var got = new System.Collections.Concurrent.ConcurrentQueue<(MessageType t, string json)>();
    var logs = new System.Collections.Concurrent.ConcurrentQueue<string>();
    using var bridge = new AccountsBridge(new AccountsBridge.Options(parts[0], parts[1], parts[2]), logs.Enqueue);
    bridge.Outgoing += (t, p) => got.Enqueue((t, System.Text.Encoding.UTF8.GetString(p)));
    bridge.Start();
    bool Wait(Func<bool> f, int ms) { var end = Environment.TickCount64 + ms; while (Environment.TickCount64 < end) { if (f()) return true; Thread.Sleep(100); } return f(); }
    Check("helper starts", Wait(() => bridge.Running, 20000), string.Join(" | ", logs));
    var replies = new List<(MessageType, byte[])>();
    bridge.Handle(MessageType.AccountsSubscribe, [1], (t, p) => replies.Add((t, p)));
    Check("snapshot arrives", Wait(() => got.Any(g => g.t == MessageType.AccountsSnapshot), 20000), string.Join(" | ", logs));
    var snap = got.First(g => g.t == MessageType.AccountsSnapshot).json;
    Check("snapshot has Claude 1 and no email", snap.Contains("\"Claude 1\"") && !snap.Contains("example.invalid"), snap.Length > 300 ? snap[..300] : snap);
    // setActive needs a Face ID proof now; setOrder needs none.
    bridge.Handle(MessageType.AccountsRequest, """{"id":"e1","op":"setOrder","provider":"claude","order":["claude-2","claude-1"]}"""u8.ToArray(), (t, p) => replies.Add((t, p)));
    Check("setOrder reply ok", Wait(() => got.Any(g => g.t == MessageType.AccountsReply && g.json.Contains("\"e1\"") && g.json.Contains("\"ok\":true")), 20000));
    bridge.Handle(MessageType.AccountsRequest, """{"id":"e2","op":"shell"}"""u8.ToArray(), (t, p) => replies.Add((t, p)));
    Check("bad op answered by the host itself", replies.Any(r => r.Item1 == MessageType.AccountsReply && System.Text.Encoding.UTF8.GetString(r.Item2).Contains("unknown op")));
    Check("log has op names only", logs.Any(l => l.Contains("request setOrder")) && !logs.Any(l => l.Contains("example.invalid")));
}

Console.WriteLine($"{passed} passed, {failed} failed");
return failed == 0 ? 0 : 1;
