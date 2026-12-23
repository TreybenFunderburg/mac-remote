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

Console.WriteLine($"{passed} passed, {failed} failed");
return failed == 0 ? 0 : 1;
