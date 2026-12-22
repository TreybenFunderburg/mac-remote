using System.IO;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading.Channels;

namespace WinRemote;

/// Protocol v2 server: TLS 1.3 (Schannel) with a pinned self-signed cert, then
/// a 256-bit key challenge. Listens only on Tailscale addresses (100.64.0.0/10)
/// and loopback, never on 0.0.0.0 or the LAN (plan 1.6).
sealed class Server
{
    readonly Identity _id;
    readonly Options _opt;
    readonly Action<string> _log;
    readonly object _gate = new();
    Session? _active;
    Streamer? _streamer;
    byte[]? _lastConfig;
    readonly Dictionary<IPAddress, (int fails, DateTime until)> _backoff = new();
    CancellationTokenSource? _idleStop;
    FocusMonitor? _focus;

    public Server(Identity id, Options opt, Action<string> log)
    {
        _id = id; _opt = opt; _log = log;
    }

    public static List<IPAddress> TailscaleAddresses()
    {
        var list = new List<IPAddress>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            foreach (var ua in nic.GetIPProperties().UnicastAddresses)
            {
                var a = ua.Address;
                if (a.AddressFamily != AddressFamily.InterNetwork) continue;
                var b = a.GetAddressBytes();
                if (b[0] == 100 && (b[1] & 0xC0) == 64) list.Add(a);   // 100.64.0.0/10
            }
        }
        return list;
    }

    public async Task RunAsync(CancellationToken ct)
    {
        var addrs = new List<IPAddress> { IPAddress.Loopback };
        if (!_opt.LoopbackOnly)
        {
            List<IPAddress> ts;
            while ((ts = TailscaleAddresses()).Count == 0)
            {
                _log("no Tailscale address yet; retrying in 5 s");
                await Task.Delay(5000, ct);
            }
            addrs.AddRange(ts);
        }

        var listeners = new List<TcpListener>();
        foreach (var a in addrs)
        {
            var l = new TcpListener(a, _opt.Port);
            l.Server.ExclusiveAddressUse = true;
            l.Start();
            listeners.Add(l);
            _log($"listening on {(IPAddress.IsLoopback(a) ? "loopback" : "Tailscale address")}:{_opt.Port}");
        }
        using var reg = ct.Register(() => listeners.ForEach(l => l.Stop()));
        _ = Task.Run(() => StatsLoop(ct), ct);
        await Task.WhenAll(listeners.Select(l => AcceptLoop(l, ct)));
    }

    async Task AcceptLoop(TcpListener l, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient c;
            try { c = await l.AcceptTcpClientAsync(ct); }
            catch when (ct.IsCancellationRequested) { return; }
            catch (Exception e) { _log($"accept failed: {e.Message}"); continue; }
            _ = Task.Run(() => HandleAsync(c, ct));
        }
    }

    async Task HandleAsync(TcpClient tcp, CancellationToken ct)
    {
        var remote = ((IPEndPoint)tcp.Client.RemoteEndPoint!).Address;
        string who = IPAddress.IsLoopback(remote) ? "loopback" : "tailnet peer";
        lock (_backoff)
        {
            if (_backoff.TryGetValue(remote, out var b) && b.until > DateTime.UtcNow)
            {
                tcp.Dispose();
                return;
            }
        }
        tcp.NoDelay = true;
        tcp.SendBufferSize = 256 * 1024;
        var ssl = new SslStream(tcp.GetStream(), leaveInnerStreamOpen: false);
        Session? session = null;
        try
        {
            // Pre-auth: TLS handshake plus hello within 5 s, frames of 1 KB or less.
            using (var pre = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                pre.CancelAfter(TimeSpan.FromSeconds(5));
                await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
                {
                    ServerCertificate = _id.Certificate,
                    EnabledSslProtocols = SslProtocols.Tls13,
                    ClientCertificateRequired = false,
                    CertificateRevocationCheckMode = System.Security.Cryptography.X509Certificates.X509RevocationMode.NoCheck,
                }, pre.Token);

                var nonce = RandomNumberGenerator.GetBytes(32);
                var challenge = new byte[33];
                challenge[0] = ProtocolConstants.Version2;
                nonce.CopyTo(challenge, 1);
                await ssl.WriteAsync(Framing.Encode(MessageType.AuthChallenge, challenge), pre.Token);

                var hello = await Framing.ReadAsync(ssl, ProtocolConstants.MaxPreAuthFrame, pre.Token);
                bool ok = hello is { type: MessageType.Hello } h && h.payload.Length >= 33 && h.payload[0] == 2 &&
                          CryptographicOperations.FixedTimeEquals(h.payload.AsSpan(1, 32), Auth.Response(_id.Key, nonce, _id.Pin));
                if (!ok)
                {
                    RecordFailure(remote);
                    _log($"auth failed from {who}");
                    await ssl.WriteAsync(Framing.Encode(MessageType.HelloFail, "auth-failed"u8), pre.Token);
                    return;
                }
                lock (_backoff) _backoff.Remove(remote);
            }

            var injector = new InputInjector(_opt.DryInput, _opt.ScrollFactor, _opt.PointerScale, _log) { Verbose = _opt.InputLog };
            session = new Session(ssl, who, injector, _log);
            Activate(session);
            await session.RunAsync(this, ct);
        }
        catch (OperationCanceledException) { _log($"{who}: timed out or cancelled before auth"); RecordFailure(remote); }
        catch (AuthenticationException e) { _log($"{who}: TLS failed: {e.Message}"); }
        catch (IOException) { }
        catch (Exception e) { _log($"{who}: {e}"); }
        finally
        {
            if (session is not null) Deactivate(session);
            ssl.Dispose();
            tcp.Dispose();
        }
    }

    void RecordFailure(IPAddress remote)
    {
        lock (_backoff)
        {
            var fails = _backoff.TryGetValue(remote, out var b) ? b.fails + 1 : 1;
            var wait = TimeSpan.FromSeconds(Math.Min(60, Math.Pow(2, fails - 1)));
            _backoff[remote] = (fails, DateTime.UtcNow + wait);
        }
    }

    /// A new client displaces the old one only after it authenticates.
    void Activate(Session s)
    {
        Session? old;
        lock (_gate)
        {
            old = _active;
            _active = s;
            _idleStop?.Cancel();
            _idleStop = null;
            if (_streamer is null)
            {
                _streamer = new Streamer(_opt.Fps, _opt.Bitrate, _opt.MaxWidth, _opt.ConstantRate, _log);
                _log($"streaming {_streamer.OutputName} at {_streamer.Width}x{_streamer.Height} {_opt.Fps} fps, " +
                     $"{_opt.Bitrate / 1_000_000.0:0.#} Mbit/s via {_streamer.EncoderName}");
                _streamer.Config += cfg =>
                {
                    _lastConfig = cfg;
                    var a = _active;
                    if (a is { Ready: true }) a.Enqueue(MessageType.VideoConfig, cfg);
                };
                _streamer.Frame += (f, key) =>
                {
                    var a = _active;
                    if (a is { Ready: true }) a.EnqueueFrame(f, key);
                };
                _streamer.Status += msg => _log(msg);
            }
            // helloOK goes first, then the parameter sets, then a fresh keyframe.
            // Video for this session is gated on Ready so nothing overtakes helloOK.
            var info = new HostInfo
            {
                DisplayWidth = _streamer.Width, DisplayHeight = _streamer.Height,
                HostName = Environment.MachineName, Os = "windows", ProtocolVersion = 2,
            };
            s.Enqueue(MessageType.HelloOK, JsonSerializer.SerializeToUtf8Bytes(info));
            var cfg = _lastConfig ?? _streamer.CurrentConfig;
            if (cfg is not null) s.Enqueue(MessageType.VideoConfig, cfg);
            s.Ready = true;
            _streamer.RequestKeyframe();
            if (_opt.FocusDetection)
            {
                if (_focus is null)
                {
                    _focus = new FocusMonitor(_log);
                    _focus.Changed += isText =>
                    {
                        var a = _active;
                        if (a is { Ready: true }) a.Enqueue(MessageType.FocusState, [(byte)(isText ? 1 : 0)]);
                    };
                }
                else if (_focus.Current is bool cur) s.Enqueue(MessageType.FocusState, [(byte)(cur ? 1 : 0)]);
            }
        }
        old?.Close();
        _log($"client connected ({s.Who})");
    }

    void Deactivate(Session s)
    {
        lock (_gate)
        {
            if (!ReferenceEquals(_active, s)) return;
            _active = null;
            _log($"client left ({s.Who}); capture stops in {_opt.IdleGraceSeconds} s unless a client returns");
            var cts = new CancellationTokenSource();
            _idleStop = cts;
            _ = Task.Delay(TimeSpan.FromSeconds(_opt.IdleGraceSeconds), cts.Token).ContinueWith(t =>
            {
                if (t.IsCanceled) return;
                lock (_gate)
                {
                    if (_active is not null || _streamer is null) return;
                    _focus?.Dispose();
                    _focus = null;
                    try { _streamer.Dispose(); }
                    catch (Exception e) { _log($"releasing capture failed: {e}"); }
                    _streamer = null;
                    _lastConfig = null;
                    _log("capture and encoder released");
                }
            });
        }
    }

    internal void RequestKeyframe() { lock (_gate) _streamer?.RequestKeyframe(); }

    async Task StatsLoop(CancellationToken ct)
    {
        var proc = Process.GetCurrentProcess();
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(5000, ct);
            Streamer? s;
            lock (_gate) s = _streamer;
            proc.Refresh();
            string mem = $"ws {proc.WorkingSet64 / 1048576} MB, private {proc.PrivateMemorySize64 / 1048576} MB";
            if (s is null) continue;
            var (frames, bytes, meanMs, maxMs) = s.TakeStats();
            _log($"stats: {frames / 5.0:0.0} fps, {bytes * 8 / 5.0 / 1e6:0.00} Mbit/s, " +
                 $"encode {meanMs:0.0} ms mean / {maxMs:0.0} max, {mem}");
        }
    }

    public sealed record Options(int Port, int Fps, int Bitrate, int MaxWidth, bool LoopbackOnly, int IdleGraceSeconds,
        bool ConstantRate, bool DryInput, bool InputLog, double ScrollFactor, double PointerScale, bool FocusDetection);
}

/// One authenticated client: a bounded send queue drained by a writer task,
/// and a reader that handles control messages (input arrives in M2).
sealed class Session
{
    public string Who { get; }
    readonly SslStream _ssl;
    readonly Action<string> _log;
    readonly Channel<byte[]> _queue = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
    long _queuedBytes;
    bool _waitForKey;
    readonly CancellationTokenSource _cts = new();
    Server? _server;

    // If more than this is waiting, the network can't keep up: drop queued
    // video, skip deltas until the next keyframe, and ask for one. Never drop a
    // single delta frame on its own: the next one would decode corrupt.
    const long MaxQueuedBytes = 1_500_000;

    readonly InputInjector _input;

    public Session(SslStream ssl, string who, InputInjector input, Action<string> log)
    {
        _ssl = ssl; Who = who; _input = input; _log = log;
    }

    /// Set once helloOK is queued; video is withheld until then.
    public volatile bool Ready;

    public void Enqueue(MessageType type, byte[] payload)
    {
        var frame = Framing.Encode(type, payload);
        Interlocked.Add(ref _queuedBytes, frame.Length);
        _queue.Writer.TryWrite(frame);
    }

    public void EnqueueFrame(byte[] payload, bool isKey)
    {
        lock (this)
        {
            if (_waitForKey && !isKey) return;
            if (isKey) _waitForKey = false;
            if (Interlocked.Read(ref _queuedBytes) > MaxQueuedBytes && !isKey)
            {
                _waitForKey = true;
                _log($"{Who}: send queue over {MaxQueuedBytes / 1000} KB; skipping to the next keyframe");
                _server?.RequestKeyframe();
                return;
            }
        }
        Enqueue(MessageType.VideoFrame, payload);
    }

    public void Close() => _cts.Cancel();

    public async Task RunAsync(Server server, CancellationToken ct)
    {
        _server = server;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _cts.Token);
        var writer = WriteLoop(linked.Token);
        var reader = ReadLoop(linked.Token);
        await Task.WhenAny(writer, reader);
        linked.Cancel();
        // Whatever ended the session, nothing stays pressed on the PC.
        _input.Dispose();
        _queue.Writer.TryComplete();
        try { await Task.WhenAll(writer, reader); } catch { }
    }

    async Task WriteLoop(CancellationToken ct)
    {
        try
        {
            await foreach (var frame in _queue.Reader.ReadAllAsync(ct))
            {
                await _ssl.WriteAsync(frame, ct);
                Interlocked.Add(ref _queuedBytes, -frame.Length);
            }
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
    }

    async Task ReadLoop(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                var f = await Framing.ReadAsync(_ssl, 64 * 1024, ct);
                if (f is null) return;
                var (type, payload) = f.Value;
                switch (type)
                {
                    case MessageType.MouseMove or MessageType.MouseDown or MessageType.MouseUp
                        or MessageType.MouseMoveRel or MessageType.Scroll or MessageType.ScrollPhased
                        or MessageType.Key or MessageType.Text:
                        _input.Handle(type, payload);
                        break;
                    // setQuality / selectDisplay / pong: M3 and later. Unknown types are ignored.
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
        catch (InvalidDataException) { }
    }
}
