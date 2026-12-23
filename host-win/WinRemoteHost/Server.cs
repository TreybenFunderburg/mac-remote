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

    /// The secure-desktop helper (lock screen, UAC), when this is the
    /// user-level host and the WinRemoteSecure service is installed.
    public SecureLink? Secure { get; init; }
    /// Ctrl+Alt+Del handler for a host that is itself on the secure desktop
    /// (the helper's sign-in screen listener).
    public Func<bool>? SecureAttention { get; init; }
    /// The helper's sign-in screen listener: raise the phone's keyboard at once.
    public bool AnnounceTextInput { get; init; }
    /// The helper's sign-in screen listener: type ASCII as real keys.
    public bool TypeAsciiAsKeys { get; init; }
    /// Power tools (actions, status, sessions); null = none (the secure helper's listener).
    public Power.PowerTools? Power { get; init; }

    // Control channels (clientCaps bit 0): no video, no displacement, at most two.
    const int MaxControlSessions = 2;
    readonly List<Session> _controls = new();

    /// The Accounts page's WSL helper (--accounts-helper), or null.
    public AccountsBridge? Accounts { get; init; }

    /// Away-ready (push alerts, health, before-trip; README-away.md), or null.
    public WinRemote.Away.AwayHub? Away { get; init; }
    /// The Files tab (0x78-0x7F), or null (no power-tools config, or the
    /// secure helper's listener).
    public Files.FilesService? Files { get; init; }

    // While the input desktop is a secure one, video and input go through the
    // helper instead of our own capture and SendInput (Windows lets neither a
    // user process see nor touch that desktop).
    bool _handedOff;
    int _handoffBps;   // what the helper was asked for, for the ping's bitrate field
    int _sentW, _sentH;

    public Server(Identity id, Options opt, Action<string> log)
    {
        _id = id; _opt = opt; _log = log;
    }

    void WireSecure()
    {
        var sec = Secure;
        if (sec is null) return;
        sec.DesktopChanged += name => OnDesktop(name);
        sec.Config += cfg =>
        {
            lock (_gate)
            {
                if (!_handedOff) return;
                _lastConfig = cfg;
                if (_active is { Ready: true } a) a.Enqueue(MessageType.VideoConfig, cfg);
            }
        };
        sec.Frame += (f, key) =>
        {
            Session? a;
            lock (_gate) a = _handedOff ? _active : null;
            if (a is { Ready: true }) a.EnqueueFrame(f, key);
        };
        sec.CursorPos += p =>
        {
            Session? a;
            lock (_gate) a = _handedOff ? _active : null;
            if (a is { Ready: true }) a.Enqueue(MessageType.CursorPos, p);
        };
        sec.Started += (w, h) => OnHelperStarted(w, h);
        sec.Refused += reason => OnHelperRefused(reason);
        sec.Lost += () => OnDesktop(SecureConstants.DefaultDesktop, "helper gone");
        sec.Start();
    }

    /// Lock screen, UAC, Ctrl+Alt+Del screen: 1 if the session is locked, else 3.
    static byte SecureStatus() => SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true ? (byte)1 : (byte)3;

    void OnDesktop(string name, string? why = null)
    {
        lock (_gate)
        {
            var s = _active;
            bool secure = SecureConstants.IsSecureDesktop(name);
            if (secure && !_handedOff && s is not null)
            {
                if (s.SecureToken is null)
                {
                    _log($"input desktop is {name}: this session has no helper token, so the phone can't see or use it");
                    s.Enqueue(MessageType.HostStatus, [SecureStatus()]);
                    return;
                }
                BeginHandoff(s, $"input desktop {name}");
            }
            else if (!secure && _handedOff) EndHandoff(why ?? $"input desktop {name}");
        }
    }

    /// Call under _gate.
    void BeginHandoff(Session s, string why)
    {
        _handedOff = true;
        s.ReleaseLocalInput();
        var old = _streamer;
        int bps = old?.Bitrate ?? (_ceilBps == 0 ? _opt.Bitrate : Math.Min(_ceilBps, 6_000_000));
        int width = old?.MaxWidth ?? (_ceilWidth == 0 ? _opt.MaxWidth : _ceilWidth);
        int fps = _ceilFps == 0 ? _opt.Fps : _ceilFps;
        _streamer = null;
        _lastConfig = null;
        try { old?.Dispose(); } catch (Exception e) { _log($"releasing capture failed: {e.Message}"); }
        _handoffBps = bps;
        Secure!.StartStream(s.SecureToken!, width, fps, bps, _display);
        byte status = SecureStatus();
        if (s.Ready)
        {
            s.Enqueue(MessageType.HostStatus, [status]);
            if (status == 1) s.Enqueue(MessageType.FocusState, [1]);   // PIN or password: raise the keyboard
        }
        _log($"handing video and input to the secure-desktop helper ({why}; {(status == 1 ? "locked" : "secure desktop")})");
    }

    /// Call under _gate.
    void EndHandoff(string why)
    {
        _handedOff = false;
        Secure?.StopStream();
        _lastConfig = null;
        var s = _active;
        _log($"taking video and input back from the helper ({why})");
        if (s is null) return;
        RestoreOwnCapture(s, 0);
    }

    /// Our own capture again after the secure desktop. The desktop switch can
    /// take a moment, so retry for a few seconds. Call under _gate.
    void RestoreOwnCapture(Session s, int attempt)
    {
        if (_handedOff || !ReferenceEquals(_active, s)) return;
        try
        {
            if (_ceilBps == 0) { _ceilBps = _opt.Bitrate; _ceilFps = _opt.Fps; _ceilWidth = _opt.MaxWidth; }
            _streamer ??= CreateStreamer(_ceilWidth, _ceilFps, _ceilBps);
        }
        catch (Exception e)
        {
            if (attempt < 20)
            {
                _ = Task.Delay(500).ContinueWith(_ => { lock (_gate) RestoreOwnCapture(s, attempt + 1); });
                if (attempt == 0) _log($"capture not back yet ({e.Message}); retrying");
            }
            else _log($"capture did not come back: {e.Message}");
            return;
        }
        if (!s.Ready) { CompleteActivation(s, _streamer.Width, _streamer.Height); return; }
        if (_streamer.Width != _sentW || _streamer.Height != _sentH) SendHelloOK(s, _streamer.Width, _streamer.Height);
        var cfg = _streamer.CurrentConfig;
        if (cfg is not null) s.Enqueue(MessageType.VideoConfig, cfg);
        _streamer.RequestKeyframe();
        s.Enqueue(MessageType.HostStatus, [2]);
        s.Enqueue(MessageType.FocusState, [(byte)(_focus?.Current == true ? 1 : 0)]);
        SendDisplayList(s);
    }

    void OnHelperStarted(int w, int h)
    {
        lock (_gate)
        {
            var s = _active;
            if (!_handedOff || s is null) return;
            _log($"helper is streaming the secure desktop at {w}x{h}");
            if (!s.Ready) { CompleteActivation(s, w, h); return; }
            if (w != _sentW || h != _sentH) SendHelloOK(s, w, h);
        }
    }

    void OnHelperRefused(string reason)
    {
        lock (_gate)
        {
            _log($"helper refused to stream: {reason}");
            if (!_handedOff) return;
            _handedOff = false;
            if (_active is { } s) RestoreOwnCapture(s, 0);
        }
    }

    /// Video and input for this message go to the helper while handed off.
    internal bool RouteSecureInput(Session s, MessageType type, byte[] payload)
    {
        lock (_gate)
        {
            if (!_handedOff || !ReferenceEquals(_active, s)) return false;
        }
        // Ctrl+Alt+Del typed here is caught by the helper's own injector,
        // which tracks the modifiers it holds.
        Secure!.Input(type, payload);
        return true;
    }

    /// Ctrl+Alt+Del from the phone (SecureAttention message or the keys).
    internal bool SendSecureAttention(Session s)
    {
        if (Secure is { Connected: true } sec && s.SecureToken is { } tok)
        {
            sec.SecureAttention(tok);
            _log($"{s.Who}: Ctrl+Alt+Del: asked the helper for the Secure Attention Sequence");
            return true;
        }
        if (SecureAttention is { } local) return local();
        _log($"{s.Who}: Ctrl+Alt+Del: no secure-desktop helper for this session (is the WinRemoteSecure service installed?)");
        return false;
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

    void WireAccounts()
    {
        var acc = Accounts;
        if (acc is null) return;
        acc.Outgoing += (type, payload) =>
        {
            // Every authenticated connection: the video session and the
            // control channels (the phone's panels can run on either).
            List<Session> targets;
            lock (_gate)
            {
                targets = _controls.Where(c => c.Ready).ToList();
                if (_active is { Ready: true } a) targets.Add(a);
            }
            foreach (var t in targets)
                // Replies, alerts, switch banners and the log (asked for) always;
                // the page's data only while it is subscribed.
                if (type is MessageType.AccountsReply or MessageType.AccountsAlert or MessageType.AccountsBanner
                        or MessageType.AccountsLog || t.AccountsSubscribed)
                    t.Enqueue(type, payload);
        };
        acc.Start();
    }

    void WireAway()
    {
        var away = Away;
        if (away is null) return;
        away.Broadcast = (type, payload) =>
        {
            List<Session> targets;
            lock (_gate)
            {
                targets = _controls.Where(c => c.Ready).ToList();
                if (_active is { Ready: true } a) targets.Add(a);
            }
            foreach (var t in targets) t.Enqueue(type, payload);
        };
    }

    /// Away messages (0x70-0x72) from an authenticated session.
    internal void OnAway(Session s, MessageType type, byte[] payload)
    {
        bool known;
        lock (_gate) known = ReferenceEquals(_active, s) || _controls.Contains(s);
        if (!known || !s.Ready) return;
        Away?.Handle(s, type, payload);
    }

    /// Accounts messages from an authenticated session (0x60-0x62): the video
    /// session or a control channel.
    internal void OnAccounts(Session s, MessageType type, byte[] payload)
    {
        bool known;
        lock (_gate) known = ReferenceEquals(_active, s) || _controls.Contains(s);
        if (!known || !s.Ready) return;
        if (type == MessageType.AccountsSubscribe) s.AccountsSubscribed = payload.Length >= 1 && payload[0] == 1;
        var acc = Accounts;
        if (acc is null)
        {
            if (type != MessageType.AccountsSubscribe)
                s.Enqueue(MessageType.AccountsReply, AccountsBridge.ErrorReply(null, null, "this PC has no accounts helper"));
            else if (s.AccountsSubscribed)
                s.Enqueue(MessageType.AccountsSnapshot, AccountsBridge.Unavailable("this PC has no accounts helper (host option --accounts-helper)"));
            return;
        }
        acc.Handle(type, payload, s.Enqueue, s.Who);
    }

    public async Task RunAsync(CancellationToken ct)
    {
        WireSecure();
        if (Power is not null) Power.WindowFocused = FollowWindow;
        WireAccounts();
        WireAway();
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
        _ = Task.Run(() => AdaptLoop(ct), ct);
        _ = Task.Run(() => PingLoop(ct), ct);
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
        byte[]? secureToken = null;
        uint clientCaps = 0;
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

                // The helper's nonce when there is a helper, so it can check
                // the phone's proof itself and trust this session.
                var helperNonce = Secure is { Connected: true } sec ? await sec.GetNonceAsync() : null;
                var nonce = helperNonce ?? RandomNumberGenerator.GetBytes(32);
                var challenge = new byte[33];
                challenge[0] = ProtocolConstants.Version2;
                nonce.CopyTo(challenge, 1);
                await ssl.WriteAsync(Framing.Encode(MessageType.AuthChallenge, challenge), pre.Token);

                var hello = await Framing.ReadAsync(ssl, ProtocolConstants.MaxPreAuthFrame, pre.Token);
                bool ok = hello is { type: MessageType.Hello } h && h.payload.Length >= 33 && h.payload[0] == 2 &&
                          CryptographicOperations.FixedTimeEquals(h.payload.AsSpan(1, 32), Auth.Response(_id.Key, nonce, _id.Pin));
                if (ok && hello!.Value.payload.Length >= 37)
                    clientCaps = BinaryPrimitives.ReadUInt32BigEndian(hello.Value.payload.AsSpan(33));
                if (!ok)
                {
                    RecordFailure(remote);
                    _log($"auth failed from {who}");
                    await ssl.WriteAsync(Framing.Encode(MessageType.HelloFail, "auth-failed"u8), pre.Token);
                    return;
                }
                lock (_backoff) _backoff.Remove(remote);
                if (helperNonce is not null && (clientCaps & ClientCaps.Control) == 0)
                {
                    secureToken = await Secure!.VerifyAsync(nonce, hello!.Value.payload.AsMemory(1, 32));
                    _log(secureToken is null ? $"{who}: secure desktop unavailable for this session"
                                             : $"{who}: helper confirmed the phone (lock screen and UAC reachable)");
                }
            }

            var injector = new InputInjector(_opt.DryInput, _opt.ScrollFactor, _opt.PointerScale, _log) { Verbose = _opt.InputLog, TypeAsciiAsKeys = TypeAsciiAsKeys };
            if ((clientCaps & ClientCaps.Control) != 0)
            {
                // Control channel: authenticated like any phone, but no video,
                // no helper token, and the video session stays where it is.
                session = new Session(ssl, tcp.Client, who + " (control)", injector, _log, _opt) { IsControl = true };
                ActivateControl(session);
                await session.RunAsync(this, ct);
                return;
            }
            session = new Session(ssl, tcp.Client, who, injector, _log, _opt) { SecureToken = secureToken };
            var sess = session;
            if (Secure is not null || SecureAttention is not null) injector.SecureAttention = () => SendSecureAttention(sess);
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

    // Quality: the client sets ceilings (setQuality2, or setQuality for a fixed
    // rate); with Auto on, the host adapts below them (AdaptLoop).
    int _ceilBps, _ceilFps, _ceilWidth;
    bool _auto = true;
    string? _display;   // DXGI device name chosen by the client; null = primary
    long _lastRebuild;

    Streamer CreateStreamer(int maxWidth, int fps, int bps)
    {
        var st = new Streamer(fps, bps, maxWidth, _opt.ConstantRate, _log, _opt.TestAllKeyframes, _display);
        StreamedMonitor.Rect = st.DesktopRect;
        st.Config += cfg =>
        {
            _lastConfig = cfg;
            var a = _active;
            if (a is { Ready: true }) a.Enqueue(MessageType.VideoConfig, cfg);
        };
        st.Frame += (f, key) =>
        {
            var a = _active;
            if (a is { Ready: true }) a.EnqueueFrame(f, key);
        };
        st.PointerMoved += (vis, nx, ny) =>
        {
            var a = _active;
            if (a is not { Ready: true }) return;
            var b = new byte[9];
            BinaryPrimitives.WriteSingleBigEndian(b, nx);
            BinaryPrimitives.WriteSingleBigEndian(b.AsSpan(4), ny);
            b[8] = (byte)(vis ? 1 : 0);
            a.Enqueue(MessageType.CursorPos, b);
        };
        st.Status += msg => _log(msg);
        return st;
    }

    /// Replaces the streamer with one at a new size or frame rate. Call under _gate.
    void RebuildStreamer(int maxWidth, int fps, int bps, string why)
    {
        var old = _streamer;
        _streamer = null;
        _lastConfig = null;
        try { old?.Dispose(); } catch (Exception e) { _log($"releasing capture failed: {e.Message}"); }
        _streamer = CreateStreamer(maxWidth, fps, bps);
        _lastRebuild = Environment.TickCount64;
        _log($"video now {_streamer.Width}x{_streamer.Height} {fps} fps {bps / 1e6:0.0#} Mbit/s ({why})");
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
            if (_handedOff)
            {
                // The previous phone was on the secure desktop: stop that stream;
                // this session decides afresh below.
                Secure?.StopStream();
                _handedOff = false;
            }
            if (_ceilBps == 0) { _ceilBps = _opt.Bitrate; _ceilFps = _opt.Fps; _ceilWidth = _opt.MaxWidth; }
            if (Secure is { } sec && SecureConstants.IsSecureDesktop(sec.Desktop) && s.SecureToken is not null)
            {
                // Connected while the PC is locked or a UAC prompt is up: the
                // helper streams; helloOK waits for its picture size.
                BeginHandoff(s, $"connected while the input desktop is {sec.Desktop}");
            }
            else
            {
                if (_streamer is null)
                {
                    _streamer = CreateStreamer(_ceilWidth, _ceilFps, _ceilBps);
                    _log($"streaming {_streamer.OutputName} at {_streamer.Width}x{_streamer.Height} {_ceilFps} fps, " +
                         $"{_ceilBps / 1_000_000.0:0.#} Mbit/s via {_streamer.EncoderName}");
                }
                CompleteActivation(s, _streamer.Width, _streamer.Height);
            }
        }
        old?.Close();
        _log($"client connected ({s.Who})");
    }

    void SendHelloOK(Session s, int w, int h)
    {
        var info = new HostInfo
        {
            DisplayWidth = w, DisplayHeight = h,
            HostName = Environment.MachineName, Os = "windows", ProtocolVersion = 2,
            Features = Files is null ? Power?.Features : [.. Power?.Features ?? [], "files"], Channel = s.IsControl ? "control" : null,
        };
        s.Enqueue(MessageType.HelloOK, JsonSerializer.SerializeToUtf8Bytes(info));
        if (!s.IsControl) { _sentW = w; _sentH = h; }
        // The action catalog follows the first helloOK, so the client knows the host by then.
        if (Power is not null && !s.CatalogSent)
        {
            s.CatalogSent = true;
            Power.Attach(s);
        }
    }

    /// A control channel joins; a third one replaces the oldest.
    void ActivateControl(Session s)
    {
        Session? oldest = null;
        lock (_gate)
        {
            _controls.Add(s);
            if (_controls.Count > MaxControlSessions) { oldest = _controls[0]; _controls.RemoveAt(0); }
            s.Ready = true;
            SendHelloOK(s, 0, 0);
        }
        oldest?.Close();
        _log($"control channel connected ({s.Who}); {_controls.Count} open, video session {(_active is null ? "none" : "unchanged")}");
    }

    /// claude.focus brought a window forward: stream its monitor if a phone is watching another one.
    void FollowWindow(IntPtr hwnd)
    {
        lock (_gate)
        {
            if (_active is not { } s || _streamer is null || _handedOff) return;
            var mon = WinRemote.Power.PowerWin32.MonitorFromWindow(hwnd, WinRemote.Power.PowerWin32.MONITOR_DEFAULTTONEAREST);
            var mi = new Win32.MONITORINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<Win32.MONITORINFO>() };
            if (!Win32.GetMonitorInfo(mon, ref mi)) return;
            var list = Displays.Enumerate();
            int index = list.FindIndex(d => d.Rect.Left == mi.rcMonitor.Left && d.Rect.Top == mi.rcMonitor.Top);
            if (index < 0 || list[index].DeviceName == _streamer.OutputName) return;
            _ = Task.Run(() => SelectDisplay(s, index));
        }
    }

    /// helloOK first, then the parameter sets, then a fresh keyframe. Video
    /// for this session is gated on Ready so nothing overtakes helloOK. Call under _gate.
    void CompleteActivation(Session s, int w, int h)
    {
        SendHelloOK(s, w, h);
        var cfg = _lastConfig ?? _streamer?.CurrentConfig;
        if (cfg is not null) s.Enqueue(MessageType.VideoConfig, cfg);
        s.Ready = true;
        if (_handedOff)
        {
            Secure?.Keyframe();
            byte status = SecureStatus();
            s.Enqueue(MessageType.HostStatus, [status]);
            if (status == 1) s.Enqueue(MessageType.FocusState, [1]);
            return;
        }
        SendDisplayList(s);
        _streamer?.RequestKeyframe();
        if (AnnounceTextInput) s.Enqueue(MessageType.FocusState, [1]);
        if (_opt.FocusDetection)
        {
            if (_focus is null)
            {
                _focus = new FocusMonitor(_log);
                _focus.Changed += isText =>
                {
                    Session? a;
                    lock (_gate) a = _handedOff ? null : _active;
                    if (a is { Ready: true }) a.Enqueue(MessageType.FocusState, [(byte)(isText ? 1 : 0)]);
                };
            }
            else if (_focus.Current is bool cur) s.Enqueue(MessageType.FocusState, [(byte)(cur ? 1 : 0)]);
        }
    }

    /// setQuality2 / setQuality from the client: new ceilings. Auto adapts below them.
    internal void ApplyQuality(Session s, int maxBps, int maxFps, int maxWidth, bool auto)
    {
        lock (_gate)
        {
            if (!ReferenceEquals(_active, s) || _streamer is null) return;
            _ceilBps = Math.Clamp(maxBps, MinBps, 50_000_000);
            _ceilFps = Math.Clamp(maxFps, 5, 60);
            _ceilWidth = Math.Clamp(maxWidth, 640, 3840);
            _auto = auto;
            int bps = auto ? Math.Min(_streamer.Bitrate, _ceilBps) : _ceilBps;
            _log($"client ceiling: {_ceilBps / 1e6:0.0#} Mbit/s, {_ceilFps} fps, {_ceilWidth} px wide, auto {(auto ? "on" : "off")}");
            int width = auto ? WidthFor(bps, _ceilWidth, _streamer.MaxWidth) : _ceilWidth;
            if (width != _streamer.MaxWidth || _ceilFps != _streamer.Fps)
                RebuildStreamer(width, _ceilFps, bps, "client ceiling");
            else
                _streamer.SetBitrate(bps);
        }
    }

    const int MinBps = 300_000;

    /// Tells the client which monitors there are and which one it sees. Call under _gate.
    void SendDisplayList(Session s)
    {
        if (_streamer is null) return;
        try
        {
            var list = Displays.Enumerate();
            s.Enqueue(MessageType.DisplayList, Displays.Payload(list, _streamer.OutputName));
            int index = list.FindIndex(d => d.DeviceName == _streamer.OutputName);
            if (index >= 0) s.Enqueue(MessageType.DisplayInfo, Displays.InfoPayload(index, list[index].Rect));
        }
        catch (Exception e) { _log($"listing monitors failed: {e.Message}"); }
    }

    /// selectDisplay from the client: stream another monitor; input follows it.
    internal void SelectDisplay(Session s, int index)
    {
        lock (_gate)
        {
            if (!ReferenceEquals(_active, s) || _streamer is null) return;
            var list = Displays.Enumerate();
            if (index < 0 || index >= list.Count) { _log($"selectDisplay {index + 1}: no such monitor"); SendDisplayList(s); return; }
            var target = list[index];
            if (target.DeviceName == _streamer.OutputName) { SendDisplayList(s); return; }
            var previous = _display;
            _display = target.DeviceName;
            int width = _streamer.MaxWidth, fps = _streamer.Fps, bps = _streamer.Bitrate;
            try { RebuildStreamer(width, fps, bps, $"monitor {index + 1} of {list.Count}, {target.Rect.Width}x{target.Rect.Height}"); }
            catch (Exception e)
            {
                _log($"switching to monitor {index + 1} failed: {e.Message}; staying on the previous one");
                _display = previous;
                RebuildStreamer(width, fps, bps, "back to the previous monitor");
            }
            SendDisplayList(s);
        }
    }

    /// Step the picture down at low bitrates (plan 2, adaptive bitrate), with
    /// hysteresis so it doesn't flap: down below 1.5 / 0.6 Mbit/s, back up above 2.0 / 0.9.
    static int WidthFor(int bps, int ceiling, int current)
    {
        int target = bps < 600_000 ? 960 : bps < 1_500_000 ? 1280 : ceiling;
        if (target > current)
        {
            // Going up needs a margin above the threshold.
            if (current <= 960 && bps < 900_000) target = current;
            else if (current <= 1280 && bps < 2_000_000) target = Math.Min(1280, ceiling);
        }
        return Math.Min(target, ceiling);
    }

    /// Every 500 ms: measures the send queue and RTT and adapts the bitrate.
    /// Queue over 150 ms of video, or RTT 250 ms above its recent floor: x0.7 and
    /// halve the capture rate. Queue over 1 s: drop queued video, x0.5, new IDR.
    /// After 3 clean seconds: x1.1 per second up to the ceiling.
    async Task AdaptLoop(CancellationToken ct)
    {
        long cleanSince = Environment.TickCount64;
        long lastStep = 0;
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(500, ct);
            lock (_gate)
            {
                var s = _active;
                var st = _streamer;
                if (s is null || st is null || !_auto) { cleanSince = Environment.TickCount64; continue; }
                long now = Environment.TickCount64;
                int bps = st.Bitrate;
                double queueMs = s.QueuedBytes * 8000.0 / Math.Max(bps, MinBps);
                double rttMs = s.RttMs, floorMs = s.RttFloorMs;
                bool rttHigh = rttMs > 0 && floorMs > 0 && rttMs > floorMs + 250;
                int next = bps;
                string? why = null;
                if (queueMs > 1000)
                {
                    s.FlushVideo();
                    st.RequestKeyframe();
                    next = Math.Max(MinBps, bps / 2);
                    st.CaptureFps = Math.Max(5, _ceilFps / 2);
                    why = $"queue {queueMs:0} ms: dropped queued video";
                    cleanSince = now;
                }
                else if (queueMs > 150 || rttHigh)
                {
                    if (now - lastStep >= 500)
                    {
                        next = Math.Max(MinBps, (int)(bps * 0.7));
                        st.CaptureFps = Math.Max(5, _ceilFps / 2);
                        why = queueMs > 150 ? $"queue {queueMs:0} ms" : $"rtt {rttMs:0} ms (floor {floorMs:0})";
                    }
                    cleanSince = now;
                }
                else if (now - cleanSince >= 3000)
                {
                    st.CaptureFps = _ceilFps;
                    if (bps < _ceilBps && now - lastStep >= 1000)
                    {
                        next = Math.Min(_ceilBps, (int)(bps * 1.1) + 1);
                        why = "clean";
                    }
                }
                s.TuneSendBuffer(next, floorMs);
                if (next != bps)
                {
                    lastStep = now;
                    _log($"adapt: {bps / 1e6:0.00} -> {next / 1e6:0.00} Mbit/s ({why})");
                    int width = WidthFor(next, _ceilWidth, st.MaxWidth);
                    if (width != st.MaxWidth && now - _lastRebuild > 5000)
                        RebuildStreamer(width, _ceilFps, next, $"bitrate {next / 1e6:0.00} Mbit/s");
                    else
                        st.SetBitrate(next);
                }
            }
        }
    }

    /// Every second: ping the active client (RTT, and the heartbeat). A client
    /// silent for 10 s is dropped, which releases its keys and buttons.
    async Task PingLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(1000, ct);
            Session? s;
            int bps;
            List<Session> controls;
            lock (_gate) { s = _active; bps = _handedOff ? _handoffBps : _streamer?.Bitrate ?? 0; controls = _controls.ToList(); }
            foreach (var c in controls)
            {
                if (c.SilentMs > 10_000) { _log($"{c.Who}: no reply for {c.SilentMs / 1000} s; closing it"); c.Close(); }
                else c.SendPing(0);
            }
            if (s is null || !s.Ready) continue;
            if (s.SilentMs > 10_000)
            {
                _log($"{s.Who}: no reply for {s.SilentMs / 1000} s; closing the session");
                s.Close();
                continue;
            }
            s.SendPing(bps);
        }
    }

    void Deactivate(Session s)
    {
        Power?.Detach(s);
        Away?.Detach(s);
        Files?.Detach(s);
        lock (_gate)
        {
            if (s.IsControl)
            {
                if (_controls.Remove(s)) _log($"control channel left ({s.Who})");
                return;
            }
            if (!ReferenceEquals(_active, s)) return;
            _active = null;
            if (_handedOff) { Secure?.StopStream(); _handedOff = false; }
            if (s.SecureToken is not null) Secure?.EndSession();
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

    internal void RequestKeyframe()
    {
        lock (_gate)
        {
            if (_handedOff) Secure?.Keyframe();
            else _streamer?.RequestKeyframe();
        }
    }

    async Task StatsLoop(CancellationToken ct)
    {
        var proc = Process.GetCurrentProcess();
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(5000, ct);
            Streamer? s;
            Session? a;
            lock (_gate) { s = _streamer; a = _active; }
            proc.Refresh();
            string mem = $"ws {proc.WorkingSet64 / 1048576} MB, private {proc.PrivateMemorySize64 / 1048576} MB";
            if (s is null) continue;
            var (frames, bytes, meanMs, maxMs) = s.TakeStats();
            _log($"stats: {frames / 5.0:0.0} fps, {bytes * 8 / 5.0 / 1e6:0.00} Mbit/s, " +
                 $"encode {meanMs:0.0} ms mean / {maxMs:0.0} max, target {s.Bitrate / 1e6:0.00} Mbit/s " +
                 $"{s.Width}x{s.Height}@{s.CaptureFps}" +
                 (a is null ? "" : $", rtt {a.RttMs:0} ms, queue {a.QueuedBytes / 1024} KB") + $", {mem}");
        }
    }

    public sealed record Options(int Port, int Fps, int Bitrate, int MaxWidth, bool LoopbackOnly, int IdleGraceSeconds,
        bool ConstantRate, bool DryInput, bool InputLog, double ScrollFactor, double PointerScale, bool FocusDetection,
        bool TestAllKeyframes = false, double TestStallAfterSeconds = 0, double TestStallSeconds = 0);
}

/// One authenticated client: a bounded send queue drained by a writer task,
/// and a reader that handles input and control messages.
sealed class Session : Power.IPowerClient, Files.IFilesClient
{
    public string Who { get; }
    /// A control channel (clientCaps bit 0): actions, status, text and keys; no video.
    public bool IsControl { get; init; }
    /// The action catalog went out after this session's first helloOK.
    public bool CatalogSent { get; set; }
    public InputInjector Input => _input;
    public void Send(MessageType type, byte[] payload) => Enqueue(type, payload);
    readonly SslStream _ssl;
    readonly Action<string> _log;
    readonly Server.Options _opt;
    readonly record struct Item(byte[] Frame, bool IsVideo, int Gen);
    readonly Channel<Item> _queue = Channel.CreateUnbounded<Item>(new UnboundedChannelOptions { SingleReader = true });
    long _queuedBytes;
    bool _waitForKey;
    volatile int _flushGen;
    readonly CancellationTokenSource _cts = new();
    Server? _server;
    readonly long _created = Environment.TickCount64;
    long _lastHeard = Environment.TickCount64;
    double _rttMs, _rttFloorMs;
    readonly Queue<(long at, double ms)> _rttWindow = new();
    static int s_stallUsed;   // test hook: the stall applies to one session per process
    long _stallFrom = long.MaxValue, _stallUntil;

    // Backstop for the adaptive loop: if more than this is waiting, drop queued
    // video, skip deltas until the next keyframe, and ask for one. Never drop a
    // single delta frame on its own: the next one would decode corrupt.
    const long MaxQueuedBytes = 1_500_000;

    readonly InputInjector _input;
    readonly Socket _socket;
    int _sendBuffer;

    public Session(SslStream ssl, Socket socket, string who, InputInjector input, Action<string> log, Server.Options opt)
    {
        _ssl = ssl; _socket = socket; Who = who; _input = input; _log = log; _opt = opt;
        if (opt.TestStallSeconds > 0 && Interlocked.Exchange(ref s_stallUsed, 1) == 0)
        {
            _stallFrom = _created + (long)(opt.TestStallAfterSeconds * 1000);
            _stallUntil = _stallFrom + (long)(opt.TestStallSeconds * 1000);
        }
    }

    /// Set once helloOK is queued; video is withheld until then.
    public volatile bool Ready;
    /// The phone's Accounts page is open (accountsSubscribe 1).
    public volatile bool AccountsSubscribed;

    /// From the secure-desktop helper, if it confirmed this phone itself.
    public byte[]? SecureToken { get; init; }

    /// Before the helper takes over input: nothing stays pressed here.
    public void ReleaseLocalInput() => _input.ReleaseAll();

    public long QueuedBytes => Interlocked.Read(ref _queuedBytes);
    public double RttMs => _rttMs;
    /// Lowest RTT seen in the last 30 s: the path's base latency.
    public double RttFloorMs => _rttFloorMs;
    public long SilentMs => Environment.TickCount64 - Interlocked.Read(ref _lastHeard);

    public void Enqueue(MessageType type, byte[] payload) => Push(Framing.Encode(type, payload), false);

    void Push(byte[] frame, bool isVideo)
    {
        Interlocked.Add(ref _queuedBytes, frame.Length);
        _queue.Writer.TryWrite(new Item(frame, isVideo, _flushGen));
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
        Push(Framing.Encode(MessageType.VideoFrame, payload), true);
    }

    /// Drops every queued video frame and waits for the next keyframe.
    public void FlushVideo()
    {
        lock (this)
        {
            _flushGen++;
            _waitForKey = true;
        }
    }

    public void SendPing(int bps)
    {
        var b = new byte[16];
        BinaryPrimitives.WriteInt64BigEndian(b, Stopwatch.GetTimestamp() * 1_000_000 / Stopwatch.Frequency);
        BinaryPrimitives.WriteUInt32BigEndian(b.AsSpan(8), (uint)Math.Min(uint.MaxValue, Math.Max(0, _rttMs * 1000)));
        BinaryPrimitives.WriteUInt32BigEndian(b.AsSpan(12), (uint)bps);
        Enqueue(MessageType.Ping, b);
    }

    void OnPong(byte[] p)
    {
        if (p.Length < 8) return;
        long sent = BinaryPrimitives.ReadInt64BigEndian(p);
        long nowUs = Stopwatch.GetTimestamp() * 1_000_000 / Stopwatch.Frequency;
        double ms = (nowUs - sent) / 1000.0;
        if (ms < 0 || ms > 60_000) return;
        _rttMs = ms;
        long now = Environment.TickCount64;
        _rttWindow.Enqueue((now, ms));
        while (_rttWindow.Count > 0 && now - _rttWindow.Peek().at > 30_000) _rttWindow.Dequeue();
        _rttFloorMs = _rttWindow.Min(x => x.ms);
    }

    public void Close() => _cts.Cancel();

    /// Keeps the kernel send buffer near 150 ms of video (or two base RTTs,
    /// enough to fill the path). A fixed 256 KB buffer is 1.4 s of video at
    /// 1.5 Mbit/s: lag our own queue can't see or drop.
    public void TuneSendBuffer(int bps, double rttFloorMs)
    {
        double secs = Math.Max(0.15, 2 * rttFloorMs / 1000);
        int size = (int)Math.Clamp(bps / 8.0 * secs, 16 * 1024, 512 * 1024);
        if (_sendBuffer != 0 && Math.Abs(size - _sendBuffer) < _sendBuffer / 4) return;
        try { _socket.SendBufferSize = size; _sendBuffer = size; }
        catch (Exception) { }
    }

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

    /// Test hook (--test-stall): stop sending and reading for a while, the way
    /// a dead network path behaves, without closing the socket.
    async Task StallIfDue(CancellationToken ct)
    {
        long now = Environment.TickCount64;
        if (now < _stallFrom || now >= _stallUntil) return;
        _log($"{Who}: TEST stall: sending and reading paused for {(_stallUntil - now) / 1000.0:0.#} s");
        await Task.Delay((int)(_stallUntil - now), ct);
        _log($"{Who}: TEST stall over");
    }

    async Task WriteLoop(CancellationToken ct)
    {
        try
        {
            await foreach (var item in _queue.Reader.ReadAllAsync(ct))
            {
                await StallIfDue(ct);
                if (!item.IsVideo || item.Gen == _flushGen)
                    await _ssl.WriteAsync(item.Frame, ct);
                Interlocked.Add(ref _queuedBytes, -item.Frame.Length);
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
                await StallIfDue(ct);
                var f = await Framing.ReadAsync(_ssl, ProtocolConstants.MaxFrame, ct);
                if (f is null) return;
                Interlocked.Exchange(ref _lastHeard, Environment.TickCount64);
                var (type, payload) = f.Value;
                switch (type)
                {
                    case MessageType.MouseMove or MessageType.MouseDown or MessageType.MouseUp
                        or MessageType.MouseMoveRel or MessageType.Scroll or MessageType.ScrollPhased when IsControl:
                        break;   // a control channel has no picture to point at
                    case MessageType.MouseMove or MessageType.MouseDown or MessageType.MouseUp
                        or MessageType.MouseMoveRel or MessageType.Scroll or MessageType.ScrollPhased
                        or MessageType.Key or MessageType.Text:
                        if (_server is null || !_server.RouteSecureInput(this, type, payload)) _input.Handle(type, payload);
                        break;
                    case MessageType.ActionRequest or MessageType.ActionInput or MessageType.StatusSubscribe
                        or MessageType.RoutineRequest:
                        _server?.Power?.Handle(this, type, payload);
                        break;
                    case MessageType.SecureAttention:
                        _server?.SendSecureAttention(this);
                        break;
                    case MessageType.FilesRequest or MessageType.FilesUpload or MessageType.FilesRead:
                        _server?.Files?.Handle(this, type, payload);
                        break;
                    case MessageType.Pong:
                        OnPong(payload);
                        break;
                    case MessageType.SetQuality or MessageType.SetQuality2 or MessageType.SelectDisplay when IsControl:
                        break;
                    case MessageType.SetQuality when payload.Length >= 4:
                        _server?.ApplyQuality(this, payload[0] * 1_000_000, payload[1],
                            BinaryPrimitives.ReadUInt16BigEndian(payload.AsSpan(2)), auto: false);
                        break;
                    case MessageType.SetQuality2 when payload.Length >= 7:
                        _server?.ApplyQuality(this, (int)Math.Min(int.MaxValue, BinaryPrimitives.ReadUInt32BigEndian(payload)),
                            payload[4], BinaryPrimitives.ReadUInt16BigEndian(payload.AsSpan(5)),
                            auto: payload.Length < 8 || (payload[7] & 1) != 0);
                        break;
                    case MessageType.ClipboardRequest:
                        _ = Task.Run(() =>
                        {
                            var text = ClipboardAccess.GetText(_log);
                            var bytes = System.Text.Encoding.UTF8.GetBytes(text ?? "");
                            _log($"{Who}: clipboard sent to the client ({bytes.Length} bytes)");
                            Enqueue(MessageType.ClipboardText, bytes);
                        });
                        break;
                    case MessageType.ClipboardText:
                        {
                            var text = System.Text.Encoding.UTF8.GetString(payload);
                            if (_opt.DryInput) _log($"{Who}: [dry-run] would set the clipboard ({payload.Length} bytes)");
                            else _ = Task.Run(() =>
                            {
                                bool ok = ClipboardAccess.SetText(text, _log);
                                _log($"{Who}: clipboard {(ok ? "set" : "NOT set")} from the client ({payload.Length} bytes)");
                            });
                            break;
                        }
                    case MessageType.SelectDisplay when payload.Length >= 1:
                        _server?.SelectDisplay(this, payload[0]);
                        break;
                    case MessageType.AccountsSubscribe or MessageType.AccountsRequest or MessageType.AccountsSignInInput:
                        _server?.OnAccounts(this, type, payload);
                        break;
                    case MessageType.PushRegister or MessageType.AwaySubscribe or MessageType.AwaySettings:
                        _server?.OnAway(this, type, payload);
                        break;
                    // Unknown types are ignored.
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
        catch (InvalidDataException) { }
    }
}
