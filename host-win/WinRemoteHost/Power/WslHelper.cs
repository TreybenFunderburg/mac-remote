using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;

namespace WinRemote.Power;

sealed class HelperException(string message) : Exception(message);

/// One long-lived `wsl.exe -d <distro> -e /usr/bin/python3 <helper> serve`
/// with JSON lines over stdin/stdout (no port, no per-call wsl.exe spawn).
/// If it dies the state goes "down" and it restarts with backoff (1, 2, 4 ...
/// 60 s), except while a WSL restart is running ("restarting"), so it never
/// boots WSL in the middle of restart-and-reopen.
sealed class WslHelper : IDisposable
{
    readonly string _distro, _path;
    readonly object _configure;
    readonly Action<string> _log;
    readonly object _lock = new();
    readonly ConcurrentDictionary<long, TaskCompletionSource<JsonElement>> _pending = new();
    Process? _proc;
    long _nextId;
    int _failures;
    bool _disposed;
    long _restartingUntil;

    public WslHelper(string distro, string helperPath, object configureArgs, Action<string> log)
    {
        _distro = distro; _path = helperPath; _configure = configureArgs; _log = log;
    }

    /// A WSL restart is running: don't start the helper (that would boot WSL).
    public Func<bool>? RestartInProgress { get; set; }

    public string State
    {
        get
        {
            if (Restarting) return "restarting";
            lock (_lock) return _proc is { HasExited: false } ? "up" : "down";
        }
    }

    bool Restarting => Environment.TickCount64 < Interlocked.Read(ref _restartingUntil) || RestartInProgress?.Invoke() == true;

    /// Hold off restarts for a while (wsl.restart sets this).
    public void MarkRestarting(TimeSpan forHowLong) =>
        Interlocked.Exchange(ref _restartingUntil, Environment.TickCount64 + (long)forHowLong.TotalMilliseconds);

    public void ClearRestarting() => Interlocked.Exchange(ref _restartingUntil, 0);

    public void Start()
    {
        lock (_lock)
        {
            if (_disposed || _proc is { HasExited: false } || Restarting) return;
            var psi = new ProcessStartInfo("wsl.exe")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardInputEncoding = new UTF8Encoding(false),
            };
            foreach (var a in new[] { "-d", _distro, "-e", "/usr/bin/python3", _path, "serve" }) psi.ArgumentList.Add(a);
            try { _proc = Process.Start(psi); }
            catch (Exception e) { _log($"wsl helper: could not start wsl.exe: {e.Message}"); ScheduleRestart(); return; }
            if (_proc is null) { ScheduleRestart(); return; }
            var p = _proc;
            new Thread(() => ReadLoop(p)) { IsBackground = true, Name = "wsl-helper" }.Start();
            p.ErrorDataReceived += (_, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) _log($"wsl helper stderr: {e.Data.Trim()[..Math.Min(e.Data.Trim().Length, 200)]}"); };
            p.BeginErrorReadLine();
            _log($"wsl helper started (pid {p.Id})");
        }
        _ = ConfigureAsync();
    }

    async Task ConfigureAsync()
    {
        try
        {
            var r = await CallAsync("configure", _configure, 30_000);
            _failures = 0;
            _log($"wsl helper ready: {r.GetProperty("roots").GetArrayLength()} Claude root(s)");
        }
        catch (Exception e) { _log($"wsl helper: configure failed: {e.Message}"); }
    }

    void ReadLoop(Process p)
    {
        try
        {
            string? line;
            while ((line = p.StandardOutput.ReadLine()) is not null)
            {
                JsonElement msg;
                try { using var doc = JsonDocument.Parse(line); msg = doc.RootElement.Clone(); }
                catch (JsonException) { continue; }
                if (!msg.TryGetProperty("id", out var idEl) || idEl.ValueKind != JsonValueKind.Number) continue;
                if (_pending.TryRemove(idEl.GetInt64(), out var tcs))
                {
                    if (msg.TryGetProperty("ok", out var ok) && ok.ValueKind == JsonValueKind.True)
                        tcs.TrySetResult(msg.TryGetProperty("result", out var res) ? res : default);
                    else
                        tcs.TrySetException(new HelperException(msg.TryGetProperty("error", out var err) ? err.GetString() ?? "error" : "error"));
                }
            }
        }
        catch (Exception) { }
        foreach (var kv in _pending) if (_pending.TryRemove(kv.Key, out var t)) t.TrySetException(new HelperException("WSL helper stopped"));
        _log($"wsl helper exited{(Restarting ? " (WSL restart in progress)" : "")}");
        ScheduleRestart();
    }

    void ScheduleRestart()
    {
        if (_disposed) return;
        int n = Interlocked.Increment(ref _failures);
        int secs = (int)Math.Min(60, Math.Pow(2, Math.Max(0, n - 1)));
        _ = Task.Delay(TimeSpan.FromSeconds(secs)).ContinueWith(_ => RetryStart());
    }

    void RetryStart()
    {
        if (_disposed) return;
        if (Restarting) { _ = Task.Delay(5000).ContinueWith(_ => RetryStart()); return; }
        Start();
    }

    public async Task<JsonElement> CallAsync(string verb, object? args = null, int timeoutMs = 15_000)
    {
        Process? p;
        lock (_lock) p = _proc;
        if (p is null || p.HasExited) throw new HelperException(Restarting ? "WSL is restarting" : "WSL helper is not running");
        long id = Interlocked.Increment(ref _nextId);
        var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pending[id] = tcs;
        var line = JsonSerializer.Serialize(new { id, verb, args = args ?? new { } });
        try
        {
            lock (_lock)
            {
                p.StandardInput.WriteLine(line);
                p.StandardInput.Flush();
            }
        }
        catch (Exception e) { _pending.TryRemove(id, out _); throw new HelperException($"WSL helper unreachable: {e.Message}"); }
        var done = await Task.WhenAny(tcs.Task, Task.Delay(timeoutMs));
        if (done != tcs.Task) { _pending.TryRemove(id, out _); throw new HelperException($"WSL helper did not answer {verb} in {timeoutMs / 1000} s"); }
        return await tcs.Task;
    }

    public void Dispose()
    {
        _disposed = true;
        lock (_lock)
        {
            try { _proc?.StandardInput.Close(); } catch { }
            try { if (_proc is { HasExited: false } && !_proc.WaitForExit(2000)) _proc.Kill(); } catch { }
            _proc?.Dispose();
            _proc = null;
        }
    }
}
