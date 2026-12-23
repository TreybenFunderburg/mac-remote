// Probe: protocol v2 test client for WinRemoteHost (the counterpart of
// host-cli/Sources/probe for the Mac host). Connects, pins the cert, answers
// the key challenge, then reports helloOK, SPS/PPS and frame stats.
//
// Usage: Probe <host> --pair <file with mrw2:// link> [--port 7788]
//              [--frames 60] [--dump out.h264] [--frame first-keyframe.h264]
//              [--seconds S] [--wrong-key] [--script input.txt --snap-dir <dir>]
// --script sends input once video is flowing (see InputScript.cs for the
// commands); `snap <name>` there writes <dir>/<name>.h264, which decodes to the
// picture at that moment (ffmpeg -i name.h264 -update 1 name.png).
// An idle desktop sends frames only when something changes, so on a still
// screen use --seconds to report what arrived instead of waiting for N frames.
// --throttle-kbps N [--throttle-after S] [--throttle-for S] reads no faster
// than N kbit/s for a while (a slow network, to watch the host adapt).
// --clipboard-get asks for the PC's clipboard and prints its size, not its text.
// The probe answers the host's pings and prints its RTT and bitrate.
// --control connects as a control channel (no video); --actions <file> then
// runs power-tools steps (see ControlScript.cs) and exits 0 if all matched,
// 6 if any expectation failed. --show-names prints session names and results.
// Exit codes: 0 OK, 1 connect/TLS failure, 3 helloFail, 4 connection ended, 5 timeout.

using System.Diagnostics;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using WinRemote;

string? host = null, pairFile = null, dump = null, frameOut = null, scriptFile = null, snapDir = null, actionsFile = null;
bool control = false, showNames = false;
int port = 0, frames = 60;
double seconds = 0;   // with --seconds, stop after this long instead of after N frames
bool wrongKey = false, clipboardGet = false;
int selectDisplay = 0;     // 1-based monitor to switch to 3 s after the first frame
double throttleKbps = 0, throttleAfter = 0, throttleFor = 1e9;
for (int i = 0; i < args.Length; i++)
{
    switch (args[i])
    {
        case "--pair": pairFile = args[++i]; break;
        case "--port": port = int.Parse(args[++i]); break;
        case "--frames": frames = int.Parse(args[++i]); break;
        case "--seconds": seconds = double.Parse(args[++i], System.Globalization.CultureInfo.InvariantCulture); frames = int.MaxValue; break;
        case "--dump": dump = args[++i]; break;
        case "--frame": frameOut = args[++i]; break;
        case "--wrong-key": wrongKey = true; break;
        case "--script": scriptFile = args[++i]; break;
        case "--snap-dir": snapDir = args[++i]; break;
        case "--throttle-kbps": throttleKbps = double.Parse(args[++i], System.Globalization.CultureInfo.InvariantCulture); break;
        case "--throttle-after": throttleAfter = double.Parse(args[++i], System.Globalization.CultureInfo.InvariantCulture); break;
        case "--throttle-for": throttleFor = double.Parse(args[++i], System.Globalization.CultureInfo.InvariantCulture); break;
        case "--clipboard-get": clipboardGet = true; break;
        case "--select-display": selectDisplay = int.Parse(args[++i]); break;
        case "--control": control = true; break;
        case "--actions": actionsFile = args[++i]; break;
        case "--show-names": showNames = true; break;
        default: host = args[i]; break;
    }
}
if (host is null || pairFile is null)
{
    Console.Error.WriteLine("usage: Probe <host> --pair <file> [--frames 60] [--dump out.h264] [--frame key.h264] [--wrong-key]");
    return 64;
}
var link = PairingLink.Parse(File.ReadAllText(pairFile));
if (port == 0) port = link.Port;
var key = wrongKey ? RandomNumberGenerator.GetBytes(32) : link.Key;

using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20 + seconds + (scriptFile is null ? 0 : 120) + (actionsFile is null ? 0 : 900)));
var ct = timeout.Token;
var sw = Stopwatch.StartNew();
using var tcp = new TcpClient { NoDelay = true };
// A small receive window so a throttled reader pushes back on the host quickly.
if (throttleKbps > 0) tcp.ReceiveBufferSize = 64 * 1024;
try { await tcp.ConnectAsync(host, port, ct); }
catch (Exception e) { Console.WriteLine($"FAILED to connect: {e.Message}"); return 1; }

byte[]? seenPin = null;
using var ssl = new SslStream(tcp.GetStream(), false, (_, cert, _, _) =>
{
    if (cert is null) return false;
    using var c2 = new System.Security.Cryptography.X509Certificates.X509Certificate2(cert);
    seenPin = Auth.SpkiPin(c2);
    return CryptographicOperations.FixedTimeEquals(seenPin, link.Pin);
});
try
{
    await ssl.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
    {
        TargetHost = "winremotehost",
        EnabledSslProtocols = SslProtocols.Tls13,
        CertificateRevocationCheckMode = System.Security.Cryptography.X509Certificates.X509RevocationMode.NoCheck,
    }, ct);
}
catch (Exception e) { Console.WriteLine($"FAILED TLS: {e.Message} (pin match: {(seenPin is null ? "no cert" : seenPin.AsSpan().SequenceEqual(link.Pin))})"); return 1; }
Console.WriteLine($"connected: {ssl.SslProtocol}, {ssl.NegotiatedCipherSuite}, pin OK, {sw.ElapsedMilliseconds} ms");

FileStream? dumpStream = dump is null ? null : File.Create(dump);
byte[]? config = null;
int seen = 0;
long videoBytes = 0;
Stopwatch? streamClock = null;
long firstFrameMs = -1;
var gop = new List<byte[]>();          // Annex-B frames since the last keyframe, for snaps
var gopLock = new object();
int width = 0, height = 0;
Task? scriptTask = null;
var writeLock = new SemaphoreSlim(1, 1);
async Task SendAsync(MessageType t, byte[] payload)
{
    await writeLock.WaitAsync();
    try { await ssl.WriteAsync(Framing.Encode(t, payload)); }
    finally { writeLock.Release(); }
}
void Snap(string name)
{
    if (snapDir is null || config is null) return;
    lock (gopLock)
    {
        using var fs = File.Create(Path.Combine(snapDir, name + ".h264"));
        WriteConfig(fs, config);
        foreach (var f in gop) fs.Write(f);
        Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} snap {name}: {gop.Count} frames since the last keyframe");
    }
}

ControlScript? controlScript = null;
Task? controlTask = null;
var runClock = Stopwatch.StartNew();
long throttledBytes = 0;
double throttleStart = -1;
bool throttleAnnounced = false, throttleEndAnnounced = false;
long windowBytes = 0;
var windowClock = Stopwatch.StartNew();
while (true)
{
    (MessageType type, byte[] payload)? f;
    double t = runClock.Elapsed.TotalSeconds;
    if (throttleKbps > 0 && t >= throttleAfter && t < throttleAfter + throttleFor)
    {
        if (!throttleAnnounced) { Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} throttle ON: reading at most {throttleKbps} kbit/s"); throttleAnnounced = true; throttleStart = t; }
        // Sleep until the bytes read so far fit the allowed rate.
        double allowedSecs = throttledBytes * 8 / (throttleKbps * 1000);
        double ahead = allowedSecs - (t - throttleStart);
        if (ahead > 0) await Task.Delay(TimeSpan.FromSeconds(ahead));
    }
    else if (throttleAnnounced && !throttleEndAnnounced)
    {
        Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} throttle OFF");
        throttleEndAnnounced = true;
    }
    try { f = await Framing.ReadAsync(ssl, ProtocolConstants.MaxFrame, ct); }
    catch (OperationCanceledException) { Console.WriteLine($"TIMEOUT after 20 s; saw {seen} frames"); return 5; }
    catch (Exception e) { Console.WriteLine($"connection ended: {e.Message}"); return 4; }
    if (f is null) { Console.WriteLine($"connection ended by host after {seen} frames, {videoBytes} video bytes"); return wrongKey && videoBytes == 0 ? 0 : 4; }
    var (type, p) = f.Value;
    if (throttleAnnounced && !throttleEndAnnounced) throttledBytes += p.Length + 5;
    windowBytes += p.Length + 5;
    if (windowClock.Elapsed.TotalSeconds >= 2 && (seconds > 0 || throttleKbps > 0))
    {
        Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} received {windowBytes * 8 / windowClock.Elapsed.TotalSeconds / 1e6:0.00} Mbit/s");
        windowBytes = 0; windowClock.Restart();
    }
    switch (type)
    {
        case MessageType.Ping:
            await SendAsync(MessageType.Pong, p.AsSpan(0, 8).ToArray());
            if (p.Length >= 16)
            {
                uint rttUs = (uint)((p[8] << 24) | (p[9] << 16) | (p[10] << 8) | p[11]);
                uint bps = (uint)((p[12] << 24) | (p[13] << 16) | (p[14] << 8) | p[15]);
                Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} ping: host rtt {rttUs / 1000.0:0} ms, host bitrate {bps / 1e6:0.00} Mbit/s");
            }
            break;
        case MessageType.CursorPos:
            break;
        case MessageType.DisplayList:
            {
                var sb = new StringBuilder($"{DateTime.Now:HH:mm:ss.fff} displayList: {p[0]} monitor(s), current {p[1] + 1}:");
                for (int d = 0; d < p[0] && 2 + 5 * d + 5 <= p.Length; d++)
                    sb.Append($" [{d + 1}] {(p[2 + 5 * d] << 8) | p[3 + 5 * d]}x{(p[4 + 5 * d] << 8) | p[5 + 5 * d]}{((p[6 + 5 * d] & 1) != 0 ? " primary" : "")}");
                Console.WriteLine(sb);
                if (selectDisplay > 0)
                {
                    int want = selectDisplay - 1;
                    selectDisplay = 0;
                    _ = Task.Run(async () =>
                    {
                        await Task.Delay(3000);
                        Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} sending selectDisplay {want + 1}");
                        await SendAsync(MessageType.SelectDisplay, [(byte)want]);
                    });
                }
                break;
            }
        case MessageType.ClipboardText:
            Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} clipboardText: {p.Length} bytes (text not shown)");
            break;
        case MessageType.AuthChallenge:
            var nonce = p.AsSpan(1, 32);
            var hello = new byte[1 + 32 + 4];
            hello[0] = 2;
            Auth.Response(key, nonce, link.Pin).CopyTo(hello, 1);
            if (control) hello[36] = (byte)ClientCaps.Control;   // u32 big-endian clientCaps
            await SendAsync(MessageType.Hello, hello);
            Console.WriteLine($"authChallenge answered{(wrongKey ? " (with a WRONG key on purpose)" : "")}");
            break;
        case MessageType.HelloOK:
            var info = JsonSerializer.Deserialize<HostInfo>(p)!;
            width = info.DisplayWidth; height = info.DisplayHeight;
            Console.WriteLine($"helloOK: {info.HostName} {info.DisplayWidth}x{info.DisplayHeight} os={info.Os} v={info.ProtocolVersion} " +
                              $"features=[{string.Join(",", info.Features ?? [])}] channel={info.Channel ?? "video"} at {sw.ElapsedMilliseconds} ms");
            if (actionsFile is not null && controlScript is null)
            {
                controlScript = new ControlScript(link.Key, SendAsync, showNames);
                var steps = File.ReadAllLines(actionsFile);
                var cs = controlScript;
                controlTask = Task.Run(async () =>
                {
                    try { await cs.RunAsync(steps); }
                    catch (Exception e) { Console.WriteLine($"actions failed: {e.Message}"); Environment.Exit(6); }
                    Console.WriteLine(cs.Failures == 0 ? "actions done: all expectations met" : $"actions done: {cs.Failures} FAILED");
                    Environment.Exit(cs.Failures == 0 ? 0 : 6);
                });
            }
            break;
        case MessageType.ActionCatalog or MessageType.StatusSnapshot or MessageType.ActionUpdate or MessageType.SessionList
            or MessageType.DisplayInfo or MessageType.AccountsSnapshot or MessageType.AccountsReply or MessageType.AccountsSwitch
            or MessageType.AccountsSignIn or MessageType.AccountsAlert or MessageType.AccountsBanner
            or MessageType.AccountsRemoteLinks or MessageType.AccountsLog:
            if (controlScript is not null) controlScript.OnMessage(type, p);
            else if (type == MessageType.DisplayInfo) Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} displayInfo: {Encoding.UTF8.GetString(p)}");
            else Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {type}: {p.Length} bytes");
            break;
        case MessageType.HelloFail:
            Console.WriteLine($"helloFail: {Encoding.UTF8.GetString(p)} (video bytes received: {videoBytes})");
            return wrongKey && videoBytes == 0 ? 0 : 3;
        case MessageType.FocusState:
            Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} focusState: textInput={p.Length > 0 && p[0] == 1}");
            break;
        case MessageType.VideoConfig:
            config = p;
            int spsLen = (p[0] << 8) | p[1];
            int ppsLen = (p[2 + spsLen] << 8) | p[3 + spsLen];
            Console.WriteLine($"videoConfig: SPS {spsLen}B (profile_idc {p[3]}, level {p[5]}), PPS {ppsLen}B");
            break;
        case MessageType.VideoFrame:
            seen++;
            videoBytes += p.Length;
            bool isKey = p[0] == 1;
            if (seen == 1)
            {
                firstFrameMs = sw.ElapsedMilliseconds;
                streamClock = Stopwatch.StartNew();
                Console.WriteLine($"first frame: {p.Length} bytes, keyframe={isKey}, at {firstFrameMs} ms after connect");
                if (clipboardGet) await SendAsync(MessageType.ClipboardRequest, []);
            }
            var annexB = H264.AvccToAnnexB(p.AsSpan(1));
            lock (gopLock) { if (isKey) gop.Clear(); gop.Add(annexB); }
            if (scriptFile is not null && scriptTask is null)
            {
                var lines = File.ReadAllLines(scriptFile);
                scriptTask = Task.Run(async () =>
                {
                    try { await InputScript.RunAsync(lines, width, height, SendAsync, Snap); }
                    catch (Exception e) { Console.WriteLine($"script failed: {e.Message}"); }
                    Console.WriteLine("script done");
                    Environment.Exit(0);
                });
            }
            if (dumpStream is not null)
            {
                if (isKey && config is not null) WriteConfig(dumpStream, config);
                dumpStream.Write(annexB);
            }
            if (isKey && frameOut is not null && config is not null)
            {
                using var fs = File.Create(frameOut);
                WriteConfig(fs, config);
                fs.Write(annexB);
                Console.WriteLine($"wrote one keyframe to {frameOut}");
                frameOut = null;
            }
            if (scriptFile is null && seen >= frames || scriptFile is null && (seconds > 0 && streamClock!.Elapsed.TotalSeconds >= seconds))
            {
                double secs = streamClock!.Elapsed.TotalSeconds;
                Console.WriteLine($"{seen} frames in {secs:0.0}s after the first: {(seen - 1) / Math.Max(secs, 0.001):0.0} fps, " +
                                  $"avg {videoBytes / seen / 1024.0:0} KB/frame, {videoBytes * 8 / Math.Max(secs, 0.001) / 1e6:0.00} Mbit/s");
                Console.WriteLine("OK");
                dumpStream?.Dispose();
                return 0;
            }
            break;
    }
}

static void WriteConfig(Stream s, byte[] cfg)
{
    int spsLen = (cfg[0] << 8) | cfg[1];
    int ppsLen = (cfg[2 + spsLen] << 8) | cfg[3 + spsLen];
    s.Write(H264.StartCode); s.Write(cfg, 2, spsLen);
    s.Write(H264.StartCode); s.Write(cfg, 4 + spsLen, ppsLen);
}
