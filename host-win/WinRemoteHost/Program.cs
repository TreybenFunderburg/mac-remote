// WinRemoteHost: Windows host for the MacRemote iOS client (protocol v2).
// A console process; WinRemoteTray runs it in the background with a tray icon,
// and install.ps1 starts the tray at logon.
//
// Usage:
//   WinRemoteHost [--fps 30] [--mbps 6] [--max-width 1920] [--port 7788]
//                 [--loopback-only] [--write-pairing <file> [--pair-host <name>]]
//                 [--repair] [--identity-dir <dir>] [--constant-rate] [--dry-input] [--input-log] [--no-focus]
//                 [--scroll-factor 2.0] [--pointer-scale 1.0] [--focus-selftest <pid>]
//                 [--write-pairing-qr <file.png>] [--quit-on-stdin-eof]
//                 [--test-all-keyframes] [--test-stall <after s>,<for s>]
//
// --write-pairing-qr writes the same link as a QR code to scan with the
// iPhone/iPad (Scan pairing QR). It contains the key too.
// --test-all-keyframes and --test-stall are for tests only: every frame an
// IDR (a full-bitrate stream from a still desktop), and one session that
// stops sending and reading for a while, like a dead network path.
//
// --write-pairing writes the mrw2:// pairing link (it contains the key: keep
// the file private and delete it once the device is paired).
// --repair generates a new certificate and key, revoking every paired device.
// --identity-dir <dir> uses (or makes) the certificate and key in <dir>
// instead of %LOCALAPPDATA%\WinRemoteHost: for tests, so --write-pairing
// never exports the real pairing key. A phone paired with it can't reach the
// real host.
// --quit-on-stdin-eof stops cleanly (held keys released) when standard input
// closes: how WinRemoteTray stops it, and it also stops if the tray dies.
//
// Secure desktop (lock screen, UAC, sign-in screen; see Secure/SecureHelper.cs):
//   --secure-helper        the SYSTEM helper the WinRemoteSecure service starts
//   --provision-secure     install.ps1's elevated step: copy this user's identity
//                          for the helper (SYSTEM and Administrators only)
//   --no-secure            don't look for the helper
// Power tools (PLAN-power-tools.md: actions, status, sessions over the
// control channel or the video connection):
//   --power-tools <file>   settings (default %LOCALAPPDATA%\WinRemoteHost\power-tools.json)
//   --no-power-tools       offer no actions
//   --dry-actions          log PC, power, WSL-mode/restart, app and kill actions instead of running them
//   --audit-dir <dir>      audit log folder (default %LOCALAPPDATA%\WinRemoteHost\audit)
// Away-ready (README-away.md: push alerts, health, before-trip checklist):
//   --no-away              none of it
//   --away-dir <dir>       tests: the push key folder, settings, devices and alert inbox in <dir>
//   --update-keygen        install.ps1: make the self-update signing key if missing
//                          (%LOCALAPPDATA%\WinRemoteHost\update-signing)
//   --stage-update <dir> --update-version <v>
//                          tools/stage-update.ps1: sign the build in <dir> and put it in
//                          %ProgramData%\WinRemoteHost\update\staging (the service installs it)
// Tests only: --test-user (helper as this user, its own identity),
//   --test-desktop <name> and --test-desktop-flip <s> (pretend the input desktop
//   is <name>, then Default after <s> seconds), --secure-pipe <name>,
//   --secure-test-pipe (the host accepts a helper owned by this user).

using System.IO;
using System.Security.Cryptography;
using WinRemote;

static void Log(string msg) => Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {msg}");

int fps = 30, mbps = 6, maxWidth = 1920, port = ProtocolConstants.DefaultPort;
bool loopbackOnly = false, repair = false, constantRate = false, dryInput = false, inputLog = false, focus = true;
double scrollFactor = 2.0, pointerScale = 1.0;
string? pairingFile = null, pairHost = null, qrFile = null, identityDir = null;
bool testAllKeyframes = false, quitOnStdinEof = false;
double stallAfter = 0, stallFor = 0;
bool secureHelper = false, provisionSecure = false, noSecure = false, testUser = false, secureTestPipe = false;
string? testDesktop = null, securePipe = null;
string? accountsHelper = null, accountsConfig = null, wslDistro = "Ubuntu";
double testDesktopFlip = 0;
string? powerToolsFile = null, auditDir = null;
bool noPowerTools = false, dryActions = false, noAway = false;
string? awayDir = null, stageUpdate = null, updateVersion = null;
bool updateKeygen = false;
for (int i = 0; i < args.Length; i++)
{
    string Next() => i + 1 < args.Length ? args[++i] : throw new ArgumentException($"{args[i]} needs a value");
    switch (args[i])
    {
        case "--fps": fps = int.Parse(Next()); break;
        case "--mbps": mbps = int.Parse(Next()); break;
        case "--max-width": maxWidth = int.Parse(Next()); break;
        case "--port": port = int.Parse(Next()); break;
        case "--loopback-only": loopbackOnly = true; break;
        case "--write-pairing": pairingFile = Next(); break;
        case "--pair-host": pairHost = Next(); break;
        case "--repair": repair = true; break;
        case "--identity-dir": identityDir = Next(); break;
        case "--constant-rate": constantRate = true; break;   // diagnostic: encode every interval even when idle
        case "--dry-input": dryInput = true; break;           // log the SendInput records instead of injecting
        case "--input-log": inputLog = true; break;           // log each injected event (never typed text)
        case "--no-focus": focus = false; break;
        case "--scroll-factor": scrollFactor = double.Parse(Next(), System.Globalization.CultureInfo.InvariantCulture); break;
        case "--pointer-scale": pointerScale = double.Parse(Next(), System.Globalization.CultureInfo.InvariantCulture); break;
        case "--focus-selftest": return FocusSelfTest.Run(Next());
        case "--write-pairing-qr": qrFile = Next(); break;
        case "--test-all-keyframes": testAllKeyframes = true; break;
        case "--quit-on-stdin-eof": quitOnStdinEof = true; break;
        case "--secure-helper": secureHelper = true; break;
        case "--provision-secure": provisionSecure = true; break;
        case "--no-secure": noSecure = true; break;
        case "--test-user": testUser = true; break;
        case "--test-desktop": testDesktop = Next(); break;
        case "--test-desktop-flip": testDesktopFlip = double.Parse(Next(), System.Globalization.CultureInfo.InvariantCulture); break;
        case "--secure-pipe": securePipe = Next(); break;
        case "--secure-test-pipe": secureTestPipe = true; break;
        case "--power-tools": powerToolsFile = Next(); break;
        case "--no-power-tools": noPowerTools = true; break;
        case "--dry-actions": dryActions = true; break;
        case "--audit-dir": auditDir = Next(); break;
        case "--no-away": noAway = true; break;          // no push alerts, health or checklist
        case "--away-dir": awayDir = Next(); break;      // tests: keep apns, settings, devices and inbox in <dir>
        case "--update-keygen": updateKeygen = true; break;
        case "--stage-update": stageUpdate = Next(); break;
        case "--update-version": updateVersion = Next(); break;
        case "--accounts-helper": accountsHelper = Next(); break;   // Linux path of host-win/wsl/cwb-accounts
        case "--accounts-config": accountsConfig = Next(); break;   // Linux path of the accounts config
        case "--wsl-distro": wslDistro = Next(); break;
        case "--test-stall":
            {
                var parts = Next().Split(',');
                stallAfter = double.Parse(parts[0], System.Globalization.CultureInfo.InvariantCulture);
                stallFor = double.Parse(parts[1], System.Globalization.CultureInfo.InvariantCulture);
                break;
            }
        default: Console.Error.WriteLine($"unknown option {args[i]}"); return 64;
    }
}
fps = Math.Clamp(fps, 1, 60);

if (updateKeygen) return WinRemote.Away.UpdateStaging.KeyGen(null, Log);
if (stageUpdate is not null)
{
    if (updateVersion is null) { Log("--stage-update needs --update-version"); return 64; }
    try { return WinRemote.Away.UpdateStaging.Stage(Path.GetFullPath(stageUpdate), updateVersion, null, null, Log); }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException or ArgumentException)
    { Log($"--stage-update failed: {e.Message}"); return 1; }
}

if (provisionSecure)
{
    if (!Identity.IsElevated()) { Log("--provision-secure needs administrator rights (install.ps1 runs it elevated)"); return 65; }
    try { Identity.ProvisionMachineCopy(Log); return 0; }
    catch (Exception e) { Log($"--provision-secure failed: {e.Message}"); return 1; }
}

if (secureHelper)
{
    // Real runs (SYSTEM, no console) log to a file; tests log to the console.
    Action<string> hlog = Log;
    StreamWriter? file = null;
    if (!testUser)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(SecureHelper.LogPath)!);
            if (File.Exists(SecureHelper.LogPath) && new FileInfo(SecureHelper.LogPath).Length > 5 * 1024 * 1024)
                File.Move(SecureHelper.LogPath, Path.ChangeExtension(SecureHelper.LogPath, ".1.log"), overwrite: true);
            file = new StreamWriter(new FileStream(SecureHelper.LogPath, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) { AutoFlush = true };
            var sync = new object();
            hlog = m => { lock (sync) file.WriteLine($"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} {m}"); };
        }
        catch { }
    }
    using var hcts = new CancellationTokenSource();
    Console.CancelKeyPress += (_, e) => { e.Cancel = true; hcts.Cancel(); };
    if (quitOnStdinEof)
        new Thread(() => { try { while (Console.In.ReadLine() is not null) { } } catch (IOException) { } hcts.Cancel(); }) { IsBackground = true }.Start();
    var helper = new SecureHelper(new SecureHelper.Options(testUser, testDesktop, testDesktopFlip, securePipe, dryInput, inputLog,
        scrollFactor, pointerScale, port), hlog);
    int rc = await helper.RunAsync(hcts.Token);
    file?.Dispose();
    return rc;
}

if (identityDir is not null && !noSecure) { Log("--identity-dir needs --no-secure (the secure-desktop helper only knows the real identity)"); return 64; }
using var id = Identity.LoadOrCreate(repair, Log, identityDir);
if (pairingFile is not null || qrFile is not null)
{
    var host = pairHost ?? Environment.MachineName.ToLowerInvariant();
    var link = new PairingLink(host, port, id.Key, id.Pin).ToString();
    if (pairingFile is not null)
    {
        File.WriteAllText(pairingFile, link + Environment.NewLine);
        Log($"pairing link written to {pairingFile} (contains the key; delete it after pairing)");
    }
    if (qrFile is not null)
    {
        using var gen = new QRCoder.QRCodeGenerator();
        using var data = gen.CreateQrCode(link, QRCoder.QRCodeGenerator.ECCLevel.M);
        File.WriteAllBytes(qrFile, new QRCoder.PngByteQRCode(data).GetGraphic(8));
        Log($"pairing QR written to {qrFile} (contains the key; delete it after pairing)");
    }
}
if (repair && pairingFile is null && qrFile is null) { Log("new identity generated"); return 0; }
if (dryInput) Log("input is DRY-RUN: events are logged, never injected");

using var cts = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; cts.Cancel(); };
if (quitOnStdinEof)
{
    var stdinReader = new Thread(() =>
    {
        try { while (Console.In.ReadLine() is not null) { } } catch (IOException) { }
        Log("standard input closed: stopping");
        cts.Cancel();
    }) { IsBackground = true, Name = "stdin-eof" };
    stdinReader.Start();
}
Log($"WinRemoteHost pid {Environment.ProcessId}");
using var secure = noSecure ? null
    : new SecureLink(securePipe ?? SecureConstants.HelperPipe(SecureWin32.CurrentSessionId()), secureTestPipe, Log);
WinRemote.Power.PowerTools? power = null;
WinRemote.Files.FilesService? files = null;
if (!noPowerTools)
{
    var cfg = WinRemote.Power.PowerConfig.Load(powerToolsFile ?? WinRemote.Power.PowerConfig.DefaultPath, Log);
    if (cfg is not null)
    {
        power = new WinRemote.Power.PowerTools(cfg, id.Key,
            new WinRemote.Power.PowerTools.Options(dryActions, auditDir ?? WinRemote.Power.AuditLog.DefaultDir), Log);
        var pt = power;
        var hostDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost");
        files = new WinRemote.Files.FilesService(
            async () => WinRemote.Files.FilesService.StandardRoots(cfg, await pt.WslHomeAsync()), id.Key,
            new WinRemote.Files.FilesService.Options(Path.Combine(hostDir, "uploads"), Path.Combine(hostDir, "files-temp"), dryActions), Log,
            new WinRemote.Power.AuditLog(auditDir ?? WinRemote.Power.AuditLog.DefaultDir));
    }
}
using var powerScope = power;
using var filesScope = files;
using var accounts = accountsHelper is null ? null
    : new AccountsBridge(new AccountsBridge.Options(wslDistro!, accountsHelper, accountsConfig), Log,
        confirmKey: ConfirmProof.DeriveKey(id.Key))
    { Audit = new WinRemote.Power.AuditLog(auditDir ?? WinRemote.Power.AuditLog.DefaultDir) };
WinRemote.Away.AwayHub? away = null;
if (power is not null && !noAway)
{
    var aopt = awayDir is null ? WinRemote.Away.AwayHub.Options.Default(port)
        : new WinRemote.Away.AwayHub.Options(Path.Combine(awayDir, "apns"), Path.Combine(awayDir, "away-settings.json"),
            Path.Combine(awayDir, "push-devices.json"), Path.Combine(awayDir, "inbox"), port);
    away = new WinRemote.Away.AwayHub(power.Config, () => power.WslHelperOrNull, accounts, id.Key, aopt, Log);
    power.Away = away;
}
using var awayScope = away;
if (power is not null)
{
    // Routines live next to power-tools.json; the accounts steps read the accounts helper's last snapshot.
    power.RoutinesFile = WinRemote.Power.RoutineConfig.DefaultPath(powerToolsFile ?? WinRemote.Power.PowerConfig.DefaultPath);
    power.AccountsSnapshot = () => accounts?.LastSnapshot;
}
var server = new Server(id, new Server.Options(port, fps, mbps * 1_000_000, maxWidth, loopbackOnly, 30, constantRate,
    dryInput, inputLog, scrollFactor, pointerScale, focus, testAllKeyframes, stallAfter, stallFor), Log) { Secure = secure, Power = power, Accounts = accounts, Away = away, Files = files };
try { await server.RunAsync(cts.Token); }
catch (OperationCanceledException) { }
Log("stopped");
return 0;
