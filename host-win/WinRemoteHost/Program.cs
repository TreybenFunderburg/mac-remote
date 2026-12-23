// WinRemoteHost: Windows host for the MacRemote iOS client (protocol v2).
// A console process; WinRemoteTray runs it in the background with a tray icon,
// and install.ps1 starts the tray at logon.
//
// Usage:
//   WinRemoteHost [--fps 30] [--mbps 6] [--max-width 1920] [--port 7788]
//                 [--loopback-only] [--write-pairing <file> [--pair-host <name>]]
//                 [--repair] [--constant-rate] [--dry-input] [--input-log] [--no-focus]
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
// --quit-on-stdin-eof stops cleanly (held keys released) when standard input
// closes: how WinRemoteTray stops it, and it also stops if the tray dies.

using System.IO;
using WinRemote;

static void Log(string msg) => Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {msg}");

int fps = 30, mbps = 6, maxWidth = 1920, port = ProtocolConstants.DefaultPort;
bool loopbackOnly = false, repair = false, constantRate = false, dryInput = false, inputLog = false, focus = true;
double scrollFactor = 2.0, pointerScale = 1.0;
string? pairingFile = null, pairHost = null, qrFile = null;
bool testAllKeyframes = false, quitOnStdinEof = false;
double stallAfter = 0, stallFor = 0;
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

using var id = Identity.LoadOrCreate(repair, Log);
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
var server = new Server(id, new Server.Options(port, fps, mbps * 1_000_000, maxWidth, loopbackOnly, 30, constantRate,
    dryInput, inputLog, scrollFactor, pointerScale, focus, testAllKeyframes, stallAfter, stallFor), Log);
try { await server.RunAsync(cts.Token); }
catch (OperationCanceledException) { }
Log("stopped");
return 0;
