using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.IO;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Threading.Channels;

namespace WinRemote;

/// WinRemoteHost --secure-helper: runs as SYSTEM in the console session on
/// winsta0\winlogon, started (and restarted) by the WinRemoteSecure service.
///
/// - Serves \\.\pipe\WinRemoteSecure-<session> to the user-level host only
///   (ACL: SYSTEM + the session's user; owner SYSTEM; remote clients rejected).
/// - Issues authChallenge nonces and checks the phone's hello HMAC against its
///   own copy of the pairing key and pin; only then hands out a session token.
/// - With a token, streams the input desktop and injects input, but only
///   while that desktop is not the user's "Default" one.
/// - Ctrl+Alt+Del: asks the service (\\.\pipe\WinRemoteSecure-svc) for SendSAS.
/// - Optional (install.ps1 -SignInScreen): while nobody is signed in to the
///   console, serves the phone itself on the same port with the same
///   certificate and key, so the sign-in screen after a reboot is reachable.
///
/// Logs what it does to %ProgramData%\WinRemoteHost\logs\secure-helper.log,
/// never typed text or keys.
sealed class SecureHelper
{
    public sealed record Options(bool TestUser, string? TestDesktopName, double TestDesktopFlipSeconds, string? PipeName,
        bool DryInput, bool InputLog, double ScrollFactor, double PointerScale, int Port);

    readonly Options _opt;
    readonly Action<string> _log;
    readonly uint _session;
    readonly NonceBook _nonces = new();
    Identity? _id;
    volatile string _desktop = "";
    readonly object _connLock = new();
    Connection? _conn;

    public SecureHelper(Options opt, Action<string> log)
    {
        _opt = opt;
        _log = log;
        _session = SecureWin32.CurrentSessionId();
    }

    public static string LogPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "logs", "secure-helper.log");
    static string ConfigPath => Path.Combine(Identity.MachineDir, "config.txt");

    public async Task<int> RunAsync(CancellationToken ct)
    {
        _log($"secure helper pid {Environment.ProcessId}, session {_session}, " +
             $"{(SecureWin32.IsSystem ? "SYSTEM" : "TEST as " + WindowsIdentity.GetCurrent().Name)}");
        if (!SecureWin32.IsSystem && !_opt.TestUser)
        {
            _log("refusing to run: the secure helper runs as SYSTEM (started by the WinRemoteSecure service); --test-user is for tests");
            return 64;
        }
        try { _id = _opt.TestUser ? Identity.LoadOrCreate(false, _log) : Identity.LoadMachine(); }
        catch (Exception e)
        {
            _log($"no usable identity ({e.GetType().Name}: {e.Message}); run install.ps1 again to copy it. " +
                 "Every phone is refused until then.");
        }

        var watcher = new Thread(() => WatchDesktop(ct)) { IsBackground = true, Name = "desktop-watch" };
        watcher.Start();
        var signIn = SignInListenerEnabled() ? Task.Run(() => SignInListenerLoop(ct), ct) : Task.CompletedTask;
        try { await PipeLoop(ct); }
        catch (OperationCanceledException) { }
        try { await signIn; } catch (OperationCanceledException) { }
        _log("secure helper stopped");
        return 0;
    }

    // MARK: desktop

    void WatchDesktop(CancellationToken ct)
    {
        long start = Environment.TickCount64;
        while (!ct.IsCancellationRequested)
        {
            string name = _opt.TestDesktopName ?? SecureWin32.InputDesktopName() ?? "(unknown)";
            if (_opt.TestDesktopName is not null && _opt.TestDesktopFlipSeconds > 0 &&
                Environment.TickCount64 - start > _opt.TestDesktopFlipSeconds * 1000)
                name = SecureConstants.DefaultDesktop;
            if (name != _desktop)
            {
                var old = _desktop;
                _desktop = name;
                _log($"input desktop: {(old == "" ? "" : old + " -> ")}{name}{(_opt.TestDesktopName is null ? "" : " (TEST, simulated)")}");
                Connection? c;
                lock (_connLock) c = _conn;
                c?.OnDesktopChanged(name);
            }
            Thread.Sleep(200);
        }
    }

    // MARK: pipe

    async Task PipeLoop(CancellationToken ct)
    {
        string name = _opt.PipeName ?? SecureConstants.HelperPipe(_session);
        int failures = 0;
        while (!ct.IsCancellationRequested)
        {
            string? user = _opt.TestUser ? WindowsIdentity.GetCurrent().User!.Value : SecureWin32.SessionUserSid(_session);
            NamedPipeServerStream pipe;
            try { pipe = CreatePipe(name, user); failures = 0; }
            catch (Exception e)
            {
                // FirstPipeInstance: another process holding the name is refused, not shared.
                if (failures++ % 30 == 0) _log($"cannot create pipe {name}: {e.Message} (name taken by another process?)");
                await Task.Delay(2000, ct);
                continue;
            }
            using (pipe)
            {
                try
                {
                    using var waitUser = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    // Re-create every 30 s while idle so a user who signs in later is let in.
                    waitUser.CancelAfter(TimeSpan.FromSeconds(30));
                    try { await pipe.WaitForConnectionAsync(waitUser.Token); }
                    catch (OperationCanceledException) when (!ct.IsCancellationRequested) { continue; }
                    uint clientPid = PipeInterop.ClientProcessId(pipe);
                    _log($"host connected over the pipe (pid {clientPid}, user {(user is null ? "none" : "console user")})");
                    var conn = new Connection(this, pipe);
                    lock (_connLock) _conn = conn;
                    await conn.RunAsync(ct);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
                catch (Exception e) { _log($"pipe session ended: {e.Message}"); }
                finally
                {
                    lock (_connLock) _conn = null;
                    _log("host disconnected from the pipe");
                }
            }
        }
    }

    NamedPipeServerStream CreatePipe(string name, string? userSid)
    {
        var sec = new PipeSecurity();
        sec.SetSecurityDescriptorSddlForm(_opt.TestUser
            ? "D:P(D;;GA;;;NU)(A;;GA;;;SY)(A;;GA;;;" + userSid + ")"   // a test can't make SYSTEM the owner
            : SecureConstants.HelperPipeSddl(userSid));
        return NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 1 << 20, 1 << 20, sec);
    }

    // MARK: SendSAS

    internal bool RequestSas(string why)
    {
        if (_opt.TestUser)
        {
            _log($"Ctrl+Alt+Del ({why}): TEST mode, would ask the service for SendSAS");
            return true;
        }
        try
        {
            using var c = new NamedPipeClientStream(".", SecureConstants.ServicePipe, PipeDirection.InOut);
            c.Connect(2000);
            if (!PipeInterop.OwnerIs(c, SecureConstants.SystemSid)) { _log("service pipe is not owned by SYSTEM; not using it"); return false; }
            c.Write(Framing.Encode((MessageType)0x01, []));
            var reply = Framing.ReadAsync(c, 1024, CancellationToken.None).GetAwaiter().GetResult();
            bool ok = reply is { type: (MessageType)0x02 };
            _log($"Ctrl+Alt+Del ({why}): service {(ok ? "sent SendSAS" : "refused: " + (reply is { } r ? System.Text.Encoding.UTF8.GetString(r.payload) : "no reply"))}");
            return ok;
        }
        catch (Exception e)
        {
            _log($"Ctrl+Alt+Del ({why}): service unreachable ({e.Message})");
            return false;
        }
    }

    // MARK: sign-in screen listener (opt-in)

    bool SignInListenerEnabled()
    {
        if (_opt.TestUser) return false;
        try { return File.Exists(ConfigPath) && File.ReadAllLines(ConfigPath).Any(l => l.Trim() == "signin-listener=1"); }
        catch { return false; }
    }

    /// While nobody is signed in to the console session, serve the phone
    /// directly (same port, Tailscale + loopback only, same certificate and
    /// key). Stops as soon as someone signs in, so the user's own host can
    /// take the port.
    async Task SignInListenerLoop(CancellationToken ct)
    {
        _log("sign-in screen listener enabled (install.ps1 -SignInScreen)");
        while (!ct.IsCancellationRequested)
        {
            if (_id is null || SecureWin32.SessionUserSid(_session) is not null) { await Task.Delay(2000, ct); continue; }
            _log("nobody is signed in: serving the sign-in screen on the network port");
            using var stop = CancellationTokenSource.CreateLinkedTokenSource(ct);
            var server = new Server(_id, new Server.Options(_opt.Port, 30, 4_000_000, 1920, false, 10, false,
                _opt.DryInput, _opt.InputLog, _opt.ScrollFactor, _opt.PointerScale, FocusDetection: false), m => _log("[sign-in] " + m))
            {
                SecureAttention = () => RequestSas("sign-in screen session"),
                AnnounceTextInput = true,
                TypeAsciiAsKeys = true,
            };
            var run = server.RunAsync(stop.Token);
            while (!ct.IsCancellationRequested && !run.IsCompleted)
            {
                await Task.WhenAny(run, Task.Delay(2000, ct));
                if (SecureWin32.SessionUserSid(_session) is not null)
                {
                    _log("someone signed in: closing the sign-in screen listener");
                    stop.Cancel();
                }
            }
            try { await run; }
            catch (OperationCanceledException) { }
            catch (Exception e) { _log($"sign-in listener stopped: {e.Message}"); await Task.Delay(5000, ct); }
        }
    }

    /// One user-level host on the pipe.
    sealed class Connection
    {
        readonly SecureHelper _h;
        readonly NamedPipeServerStream _pipe;
        readonly Channel<byte[]> _out = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
        long _queued;
        bool _waitKey;
        byte[]? _token;
        volatile Streamer? _streamer;
        InputInjector? _input;
        readonly object _lock = new();
        readonly InputThread _inputThread;
        (int maxWidth, int fps, int bps, string? display) _want;

        public Connection(SecureHelper h, NamedPipeServerStream pipe)
        {
            _h = h;
            _pipe = pipe;
            _inputThread = new InputThread(h._log);
        }

        void Send(SecureMsg t, ReadOnlySpan<byte> p)
        {
            var f = Framing.Encode((MessageType)t, p);
            Interlocked.Add(ref _queued, f.Length);
            _out.Writer.TryWrite(f);
        }

        public async Task RunAsync(CancellationToken ct)
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
            var writer = Task.Run(async () =>
            {
                await foreach (var f in _out.Reader.ReadAllAsync(linked.Token))
                {
                    await _pipe.WriteAsync(f, linked.Token);
                    Interlocked.Add(ref _queued, -f.Length);
                }
            }, linked.Token);
            Send(SecureMsg.Desktop, System.Text.Encoding.UTF8.GetBytes(_h._desktop));
            try
            {
                while (!linked.IsCancellationRequested)
                {
                    var f = await Framing.ReadAsync(_pipe, SecureConstants.MaxPipeFrame, linked.Token);
                    if (f is null) break;
                    Handle((SecureMsg)f.Value.type, f.Value.payload);
                }
            }
            finally
            {
                StopStreaming("pipe closed");
                _token = null;
                _out.Writer.TryComplete();
                linked.Cancel();
                try { await writer; } catch { }
                _inputThread.Dispose();
            }
        }

        void Handle(SecureMsg type, byte[] p)
        {
            switch (type)
            {
                case SecureMsg.NonceRequest:
                    Send(SecureMsg.Nonce, _h._nonces.Issue());
                    break;
                case SecureMsg.Verify when p.Length == 64:
                    {
                        var id = _h._id;
                        if (id is null) { Send(SecureMsg.Denied, "helper has no identity (run install.ps1 again)"u8); _h._log("verify: no identity"); break; }
                        if (!_h._nonces.Consume(p.AsSpan(0, 32))) { Send(SecureMsg.Denied, "unknown or expired nonce"u8); _h._log("verify: unknown or expired nonce"); break; }
                        var expect = Auth.Response(id.Key, p.AsSpan(0, 32), id.Pin);
                        if (!CryptographicOperations.FixedTimeEquals(expect, p.AsSpan(32, 32)))
                        {
                            Send(SecureMsg.Denied, "phone's proof doesn't match this helper's key (re-paired? run install.ps1 again)"u8);
                            _h._log("verify: phone's HMAC does not match the helper's key and pin");
                            break;
                        }
                        lock (_lock) _token = RandomNumberGenerator.GetBytes(32);
                        Send(SecureMsg.Verified, _token);
                        _h._log("verify: phone authenticated; session token issued");
                        break;
                    }
                case SecureMsg.Start:
                    {
                        if (!SecureCodec.TryParseStart(p, out var tok, out var w, out var fps, out var bps, out var display) || !TokenOk(tok))
                        { Send(SecureMsg.Refused, "no valid session token"u8); _h._log("start refused: no valid session token"); break; }
                        if (!SecureConstants.IsSecureDesktop(_h._desktop))
                        { Send(SecureMsg.Refused, "the input desktop is the user's own"u8); _h._log($"start refused: input desktop is {_h._desktop}"); break; }
                        _want = (w == 0 ? 1920 : w, fps == 0 ? 30 : fps, bps == 0 ? 4_000_000 : bps, display);
                        StartStreaming("host asked");
                        break;
                    }
                case SecureMsg.Stop:
                    StopStreaming("host asked");
                    break;
                case SecureMsg.EndSession:
                    StopStreaming("phone left");
                    lock (_lock) _token = null;
                    _h._log("session token revoked (phone left)");
                    break;
                case SecureMsg.Input:
                    {
                        if (!SecureCodec.TryParseInput(p, out var t, out var payload)) break;
                        InputInjector? inj;
                        lock (_lock) inj = _streamer is not null && _token is not null ? _input : null;
                        if (inj is null || !SecureConstants.IsSecureDesktop(_h._desktop)) break;   // only on the secure desktop
                        _inputThread.Post(() => inj.Handle(t, payload));
                        break;
                    }
                case SecureMsg.SecureAttention when p.Length == 32:
                    if (TokenOk(p)) _inputThread.Post(() => _h.RequestSas("phone"));
                    else _h._log("Ctrl+Alt+Del refused: no valid session token");
                    break;
                case SecureMsg.SetBitrate when p.Length == 4:
                    lock (_lock) _streamer?.SetBitrate((int)Math.Min(int.MaxValue, BinaryPrimitives.ReadUInt32BigEndian(p)));
                    break;
                case SecureMsg.Keyframe:
                    lock (_lock) _streamer?.RequestKeyframe();
                    break;
                default:
                    _h._log($"pipe: ignored message 0x{(byte)type:X2} ({p.Length} bytes)");
                    break;
            }
        }

        bool TokenOk(ReadOnlySpan<byte> tok)
        {
            lock (_lock) return _token is not null && tok.Length == 32 && CryptographicOperations.FixedTimeEquals(_token, tok);
        }

        public void OnDesktopChanged(string name)
        {
            Send(SecureMsg.Desktop, System.Text.Encoding.UTF8.GetBytes(name));
            if (!SecureConstants.IsSecureDesktop(name)) StopStreaming($"desktop is now {name}");
            else
            {
                bool streaming;
                lock (_lock) streaming = _streamer is not null;
                // Lock screen -> UAC or similar: a new desktop needs a new capture.
                if (streaming) StartStreaming($"desktop is now {name}");
            }
        }

        void StartStreaming(string why)
        {
            // Desktop Duplication must be created on a thread attached to the
            // input desktop; the input thread is, so build the streamer there.
            _inputThread.Post(() =>
            {
                lock (_lock)
                {
                    DisposeStreamer();
                    try
                    {
                        var st = new Streamer(_want.fps, _want.bps, _want.maxWidth, false, _h._log, false, _want.display);
                        StreamedMonitor.Rect = st.DesktopRect;
                        st.Config += cfg => Send(SecureMsg.VideoConfig, cfg);
                        st.Frame += OnFrame;
                        st.PointerMoved += (vis, nx, ny) =>
                        {
                            var b = new byte[9];
                            BinaryPrimitives.WriteSingleBigEndian(b, nx);
                            BinaryPrimitives.WriteSingleBigEndian(b.AsSpan(4), ny);
                            b[8] = (byte)(vis ? 1 : 0);
                            Send(SecureMsg.CursorPos, b);
                        };
                        st.Status += msg =>
                        {
                            _h._log(msg);
                            // Lock screen <-> UAC: same desktop name, new surface. Rebuild once.
                            if (msg.StartsWith("capture lost") && SecureConstants.IsSecureDesktop(_h._desktop))
                                _inputThread.Post(() => { Thread.Sleep(300); if (SecureConstants.IsSecureDesktop(_h._desktop)) StartStreaming("capture lost"); });
                        };
                        _streamer = st;
                        _input = new InputInjector(_h._opt.DryInput, _h._opt.ScrollFactor, _h._opt.PointerScale, _h._log)
                        {
                            Verbose = _h._opt.InputLog,
                            SecureAttention = () => _h.RequestSas("Ctrl+Alt+Del keys"),
                            TypeAsciiAsKeys = true,
                        };
                        _waitKey = false;
                        st.RequestKeyframe();
                        Send(SecureMsg.Started, SecureCodec.Size(st.Width, st.Height));
                        _h._log($"streaming the {_h._desktop} desktop ({st.OutputName}, {st.Width}x{st.Height} {_want.fps} fps, " +
                                $"{_want.bps / 1e6:0.0} Mbit/s, {st.EncoderName}); {why}");
                    }
                    catch (Exception e)
                    {
                        _h._log($"capture on the {_h._desktop} desktop failed: {e.Message}");
                        Send(SecureMsg.Refused, System.Text.Encoding.UTF8.GetBytes("capture failed: " + e.Message));
                    }
                }
            }, attach: true);
        }

        void OnFrame(byte[] f, bool key)
        {
            // Backpressure: never drop a lone delta (the next one would decode
            // corrupt); past 4 MB queued, skip to the next keyframe.
            if (_waitKey && !key) return;
            if (key) _waitKey = false;
            if (!key && Interlocked.Read(ref _queued) > 4_000_000)
            {
                _waitKey = true;
                _streamer?.RequestKeyframe();   // no lock: Dispose may hold it while joining this thread
                return;
            }
            Send(SecureMsg.VideoFrame, f);
        }

        void StopStreaming(string why)
        {
            lock (_lock)
            {
                if (_streamer is null && _input is null) return;
                DisposeStreamer();
                _h._log($"stopped streaming the secure desktop ({why})");
            }
        }

        void DisposeStreamer()
        {
            var inj = _input;
            _input = null;
            if (inj is not null) _inputThread.Post(() => inj.Dispose());   // release held keys on the right desktop
            try { _streamer?.Dispose(); } catch (Exception e) { _h._log($"releasing capture failed: {e.Message}"); }
            _streamer = null;
        }
    }

    /// One thread for input and capture setup, attached to the input desktop
    /// (SetThreadDesktop needs a thread with no windows, so a dedicated one).
    sealed class InputThread : IDisposable
    {
        readonly BlockingCollection<(Action act, bool attach)> _q = new();
        readonly Thread _t;
        readonly Action<string> _log;
        string? _attached;

        public InputThread(Action<string> log)
        {
            _log = log;
            _t = new Thread(Loop) { IsBackground = true, Name = "secure-input" };
            _t.Start();
        }

        public void Post(Action a, bool attach = false)
        {
            try { _q.Add((a, attach)); } catch (InvalidOperationException) { }
        }

        void Loop()
        {
            foreach (var (act, attach) in _q.GetConsumingEnumerable())
            {
                try
                {
                    if (attach || _attached is null || _attached != SecureWin32.InputDesktopName())
                    {
                        var name = SecureWin32.AttachThreadToInputDesktop(_log);
                        if (name is not null && name != _attached) { _attached = name; _log($"input thread attached to the {name} desktop"); }
                    }
                    act();
                }
                catch (Exception e) { _log($"secure input: {e.Message}"); }
            }
        }

        public void Dispose()
        {
            _q.CompleteAdding();
            _t.Join(3000);
        }
    }
}

/// Pipe peer checks.
static partial class PipeInterop
{
    [System.Runtime.InteropServices.LibraryImport("kernel32.dll", SetLastError = true)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static partial bool GetNamedPipeClientProcessId(IntPtr pipe, out uint pid);

    [System.Runtime.InteropServices.LibraryImport("kernel32.dll", SetLastError = true)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static partial bool GetNamedPipeServerProcessId(IntPtr pipe, out uint pid);

    public static uint ClientProcessId(PipeStream p) =>
        GetNamedPipeClientProcessId(p.SafePipeHandle.DangerousGetHandle(), out var pid) ? pid : 0;

    public static uint ServerProcessId(PipeStream p) =>
        GetNamedPipeServerProcessId(p.SafePipeHandle.DangerousGetHandle(), out var pid) ? pid : 0;

    /// The pipe object's owner: SYSTEM for the real helper and service. A
    /// normal user's process can't create a pipe owned by SYSTEM, so this
    /// tells a squatter from the real thing.
    public static bool OwnerIs(PipeStream p, string sid)
    {
        try { return p.GetAccessControl().GetOwner(typeof(SecurityIdentifier))?.Value == sid; }
        catch { return false; }
    }
}
