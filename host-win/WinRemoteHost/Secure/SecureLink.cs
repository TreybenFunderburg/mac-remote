using System.Buffers.Binary;
using System.IO;
using System.IO.Pipes;
using System.Security.Principal;
using System.Threading.Channels;

namespace WinRemote;

/// The user-level host's side of the secure-desktop pipe. Connects to the
/// helper of this session (retrying every 2 s; the helper may not be installed
/// at all), checks the pipe is owned by SYSTEM so a squatting process can't
/// pose as the helper, and turns helper messages into events.
sealed class SecureLink : IDisposable
{
    readonly string _name;
    readonly bool _testOwnPipe;
    readonly Action<string> _log;
    readonly CancellationTokenSource _cts = new();
    readonly SemaphoreSlim _request = new(1, 1);
    readonly object _lock = new();
    NamedPipeClientStream? _pipe;
    Channel<byte[]>? _out;
    TaskCompletionSource<(SecureMsg, byte[])>? _pending;
    volatile string? _desktop;

    public event Action<string>? DesktopChanged;
    public event Action<byte[]>? Config;
    public event Action<byte[], bool>? Frame;
    public event Action<byte[]>? CursorPos;
    public event Action<int, int>? Started;
    public event Action<string>? Refused;
    public event Action? Lost;

    public bool Connected => _pipe is { IsConnected: true };
    /// The input desktop as the helper last reported it; null if no helper.
    public string? Desktop => Connected ? _desktop : null;

    /// testOwnPipe: accept a helper running as this same user (--test-user);
    /// for tests only.
    public SecureLink(string pipeName, bool testOwnPipe, Action<string> log)
    {
        _name = pipeName;
        _testOwnPipe = testOwnPipe;
        _log = log;
    }

    public void Start() => _ = Task.Run(() => ConnectLoop(_cts.Token));

    async Task ConnectLoop(CancellationToken ct)
    {
        bool reportedMissing = false;
        while (!ct.IsCancellationRequested)
        {
            var pipe = new NamedPipeClientStream(".", _name, PipeDirection.InOut, PipeOptions.Asynchronous);
            try { await pipe.ConnectAsync(1000, ct); }
            catch (Exception e) when (e is TimeoutException or IOException or UnauthorizedAccessException)
            {
                pipe.Dispose();
                if (!reportedMissing) { _log($"secure desktop: no helper on \\\\.\\pipe\\{_name} yet ({e.GetType().Name}); lock screen and UAC stay out of reach until it runs"); reportedMissing = true; }
                try { await Task.Delay(2000, ct); } catch (OperationCanceledException) { return; }
                continue;
            }
            catch (OperationCanceledException) { pipe.Dispose(); return; }

            string want = _testOwnPipe ? WindowsIdentity.GetCurrent().User!.Value : SecureConstants.SystemSid;
            if (!PipeInterop.OwnerIs(pipe, want))
            {
                _log($"secure desktop: \\\\.\\pipe\\{_name} is not owned by {(_testOwnPipe ? "this user (test)" : "SYSTEM")}; ignoring it (server pid {PipeInterop.ServerProcessId(pipe)})");
                pipe.Dispose();
                try { await Task.Delay(10_000, ct); } catch (OperationCanceledException) { return; }
                continue;
            }
            reportedMissing = false;
            _log($"secure desktop: connected to the helper (pid {PipeInterop.ServerProcessId(pipe)})");
            var outQ = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
            lock (_lock) { _pipe = pipe; _out = outQ; }
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
            var writer = Task.Run(async () =>
            {
                try { await foreach (var f in outQ.Reader.ReadAllAsync(linked.Token)) await pipe.WriteAsync(f, linked.Token); }
                catch { }
            });
            try { await ReadLoop(pipe, linked.Token); }
            catch (Exception e) when (e is IOException or InvalidDataException or ObjectDisposedException) { }
            catch (OperationCanceledException) { }
            linked.Cancel();
            lock (_lock) { _pipe = null; _out = null; }
            outQ.Writer.TryComplete();
            try { await writer; } catch { }
            pipe.Dispose();
            _pending?.TrySetCanceled();
            _desktop = null;
            if (!ct.IsCancellationRequested)
            {
                _log("secure desktop: helper pipe closed");
                Lost?.Invoke();
                try { await Task.Delay(1000, ct); } catch (OperationCanceledException) { return; }
            }
        }
    }

    async Task ReadLoop(Stream pipe, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            var f = await Framing.ReadAsync(pipe, SecureConstants.MaxPipeFrame, ct);
            if (f is null) return;
            var (t, p) = ((SecureMsg)f.Value.type, f.Value.payload);
            switch (t)
            {
                case SecureMsg.Nonce or SecureMsg.Verified or SecureMsg.Denied:
                    _pending?.TrySetResult((t, p));
                    break;
                case SecureMsg.Desktop:
                    {
                        var name = System.Text.Encoding.UTF8.GetString(p);
                        if (name != _desktop) { _desktop = name; DesktopChanged?.Invoke(name); }
                        break;
                    }
                case SecureMsg.VideoConfig: Config?.Invoke(p); break;
                case SecureMsg.VideoFrame when p.Length > 0: Frame?.Invoke(p, p[0] == 1); break;
                case SecureMsg.CursorPos: CursorPos?.Invoke(p); break;
                case SecureMsg.Started when p.Length >= 4:
                    Started?.Invoke(BinaryPrimitives.ReadUInt16BigEndian(p), BinaryPrimitives.ReadUInt16BigEndian(p.AsSpan(2)));
                    break;
                case SecureMsg.Refused: Refused?.Invoke(System.Text.Encoding.UTF8.GetString(p)); break;
            }
        }
    }

    void Send(SecureMsg t, ReadOnlySpan<byte> p)
    {
        Channel<byte[]>? q;
        lock (_lock) q = _out;
        q?.Writer.TryWrite(Framing.Encode((MessageType)t, p));
    }

    async Task<(SecureMsg type, byte[] payload)?> RequestAsync(SecureMsg t, byte[] p, int timeoutMs)
    {
        if (!Connected) return null;
        if (!await _request.WaitAsync(timeoutMs)) return null;
        try
        {
            var tcs = new TaskCompletionSource<(SecureMsg, byte[])>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pending = tcs;
            Send(t, p);
            var done = await Task.WhenAny(tcs.Task, Task.Delay(timeoutMs));
            if (done != tcs.Task) { _log($"secure desktop: helper didn't answer {t} within {timeoutMs} ms"); return null; }
            return tcs.Task.IsCompletedSuccessfully ? tcs.Task.Result : null;
        }
        finally { _pending = null; _request.Release(); }
    }

    /// An authChallenge nonce from the helper, or null (no helper: use our own).
    public async Task<byte[]?> GetNonceAsync(int timeoutMs = 300)
    {
        var r = await RequestAsync(SecureMsg.NonceRequest, [], timeoutMs);
        return r is { type: SecureMsg.Nonce, payload.Length: 32 } ? r.Value.payload : null;
    }

    /// Passes the phone's hello HMAC to the helper; returns its session token,
    /// or null if the helper doesn't accept it (logged with the reason).
    public async Task<byte[]?> VerifyAsync(byte[] nonce, ReadOnlyMemory<byte> hmac, int timeoutMs = 500)
    {
        var p = new byte[64];
        nonce.CopyTo(p, 0);
        hmac.Span[..32].CopyTo(p.AsSpan(32));
        var r = await RequestAsync(SecureMsg.Verify, p, timeoutMs);
        if (r is { type: SecureMsg.Verified, payload.Length: 32 }) return r.Value.payload;
        if (r is { type: SecureMsg.Denied }) _log($"secure desktop: helper refused this phone: {System.Text.Encoding.UTF8.GetString(r.Value.payload)}");
        return null;
    }

    public void StartStream(byte[] token, int maxWidth, int fps, int bps, string? display) =>
        Send(SecureMsg.Start, SecureCodec.Start(token, maxWidth, fps, bps, display));
    public void StopStream() => Send(SecureMsg.Stop, []);
    public void EndSession() => Send(SecureMsg.EndSession, []);
    public void Input(MessageType t, byte[] payload) => Send(SecureMsg.Input, SecureCodec.Input(t, payload));
    public void SecureAttention(byte[] token) => Send(SecureMsg.SecureAttention, token);
    public void Keyframe() => Send(SecureMsg.Keyframe, []);

    public void Dispose()
    {
        _cts.Cancel();
        lock (_lock) _pipe?.Dispose();
    }
}
