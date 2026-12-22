// WinRemoteHost: Windows host for the MacRemote iOS client (protocol v2).
// M1: console process. The tray UI, pairing QR and logon task arrive in M5.
//
// Usage:
//   WinRemoteHost [--fps 30] [--mbps 6] [--max-width 1920] [--port 7788]
//                 [--loopback-only] [--write-pairing <file> [--pair-host <name>]]
//                 [--repair] [--constant-rate]
//
// --write-pairing writes the mrw2:// pairing link (it contains the key: keep
// the file private and delete it once the device is paired).
// --repair generates a new certificate and key, revoking every paired device.

using WinRemote;

static void Log(string msg) => Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {msg}");

int fps = 30, mbps = 6, maxWidth = 1920, port = ProtocolConstants.DefaultPort;
bool loopbackOnly = false, repair = false, constantRate = false;
string? pairingFile = null, pairHost = null;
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
        default: Console.Error.WriteLine($"unknown option {args[i]}"); return 64;
    }
}
fps = Math.Clamp(fps, 1, 60);

using var id = Identity.LoadOrCreate(repair, Log);
if (pairingFile is not null)
{
    var host = pairHost ?? Environment.MachineName.ToLowerInvariant();
    File.WriteAllText(pairingFile, new PairingLink(host, port, id.Key, id.Pin) + Environment.NewLine);
    Log($"pairing link written to {pairingFile} (contains the key; delete it after pairing)");
}
if (repair && pairingFile is null) { Log("new identity generated"); return 0; }

using var cts = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; cts.Cancel(); };
Log($"WinRemoteHost pid {Environment.ProcessId}");
var server = new Server(id, new Server.Options(port, fps, mbps * 1_000_000, maxWidth, loopbackOnly, 30, constantRate), Log);
try { await server.RunAsync(cts.Token); }
catch (OperationCanceledException) { }
Log("stopped");
return 0;
