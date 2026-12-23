using System.ComponentModel;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using Microsoft.Win32;
using WinRemote;

namespace WinRemoteSvc;

/// What to do with the helper after an event. Pure, so it is unit-tested.
enum HelperAction { None, Start, Restart }

static class HelperPolicy
{
    public const uint NoConsole = 0xFFFFFFFF;

    /// console: WTSGetActiveConsoleSessionId(). helperSession: the running
    /// helper's session, or null if none is running. logonChange: someone
    /// signed in to or out of session `changedSession`.
    public static HelperAction Decide(uint console, uint? helperSession, bool logonChange = false, uint changedSession = 0)
    {
        if (console == NoConsole) return HelperAction.None;       // mid-switch: wait for the next event
        if (helperSession is null) return HelperAction.Start;
        if (helperSession != console) return HelperAction.Restart;
        // A fresh helper gets the new user's pipe ACL and stops (or starts)
        // the sign-in screen listener at once.
        if (logonChange && changedSession == console) return HelperAction.Restart;
        return HelperAction.None;
    }

    /// Seconds to wait before starting again after `quickExits` exits in a
    /// row that each came less than 10 s after their start.
    public static int Backoff(int quickExits) => quickExits <= 0 ? 0 : Math.Min(60, 1 << Math.Min(6, quickExits - 1));
}

sealed class SecureService : ServiceBase
{
    readonly object _lock = new();
    readonly CancellationTokenSource _cts = new();
    Helper? _helper;
    int _quickExits;
    DateTime _notBefore = DateTime.MinValue;
    System.Threading.Timer? _watchdog;
    StreamWriter? _log;
    readonly string _helperExe = Path.Combine(AppContext.BaseDirectory, "WinRemoteHost.exe");

    public SecureService()
    {
        ServiceName = SecureConstants.ServiceName;
        CanHandleSessionChangeEvent = true;
        CanShutdown = true;
        CanStop = true;
        AutoLog = false;
    }

    protected override void OnStart(string[] args)
    {
        OpenLog();
        Log($"service started, pid {Environment.ProcessId}; helper {_helperExe}");
        LogSasPolicy();
        _ = Task.Run(() => ControlPipeLoop(_cts.Token));
        StartAway();
        Ensure("service start");
        _watchdog = new System.Threading.Timer(_ => Ensure(null), null, 5000, 5000);
    }

    // MARK: away-ready (README-away.md): ops pipe and self-update

    Updater? _updater;
    System.Threading.Timer? _updateTimer;
    int _updating;

    void StartAway()
    {
        var paths = UpdateHooks.LoadPaths(Log);
        int port = UpdateHooks.Port(Log);
        if (paths is not null)
        {
            _updater = new Updater(paths, new Updater.Hooks(
                StopHost: () => UpdateHooks.StopHost(paths.AppDir, Log),
                StartHost: () => UpdateHooks.StartHost(Log),
                HostAccepts: () => UpdateHooks.HostAccepts(port),
                RestartHelper: () => { lock (_lock) StopHelper("update"); Ensure("update"); },
                AsUser: UpdateHooks.AsConsoleUser,
                Now: () => DateTime.UtcNow,
                Delay: t => Task.Delay(t)), Log);
            // Check the staging folder every 30 s.
            _updateTimer = new System.Threading.Timer(_ => _ = PollUpdate(), null, 30_000, 30_000);
            Log($"updates: watching {paths.Staging}");
        }
        var ops = new OpsPipe(_updater, Log) { ServiceReplaced = RestartSelf };
        _ = Task.Run(() => ops.RunAsync(_cts.Token));
    }

    async Task PollUpdate()
    {
        if (_updater is null || Interlocked.Exchange(ref _updating, 1) == 1) return;
        try
        {
            var r = await _updater.CheckAndApply(explicitRequest: false);
            if (r is { ServiceChanged: true, State: "applied" }) RestartSelf();
        }
        catch (Exception e) { Log($"updates: {e.Message}"); }
        finally { Interlocked.Exchange(ref _updating, 0); }
    }

    /// The update replaced this service's exe (the running one was renamed to
    /// .old): exit with an error so the service manager starts the new one
    /// (install.ps1 sets restart-on-failure).
    void RestartSelf()
    {
        Log("updates: restarting the service to run its new build");
        _ = Task.Run(async () => { await Task.Delay(3000); Environment.Exit(1); });
    }

    protected override void OnSessionChange(SessionChangeDescription d)
    {
        bool logon = d.Reason is SessionChangeReason.SessionLogon or SessionChangeReason.SessionLogoff;
        Log($"session change: {d.Reason} (session {d.SessionId}, console {WTSGetActiveConsoleSessionId()})");
        Ensure(d.Reason.ToString(), logon, (uint)d.SessionId);
    }

    protected override void OnStop() => Shutdown("service stop");
    protected override void OnShutdown() => Shutdown("system shutdown");

    void Shutdown(string why)
    {
        _cts.Cancel();
        _watchdog?.Dispose();
        lock (_lock) { StopHelper(why); }
        Log($"service stopped ({why})");
        _log?.Dispose();
    }

    // MARK: helper

    void Ensure(string? why, bool logonChange = false, uint changedSession = 0)
    {
        lock (_lock)
        {
            if (_cts.IsCancellationRequested) return;
            if (_helper is { } h && !h.Alive)
            {
                double up = (DateTime.UtcNow - h.Started).TotalSeconds;
                Log($"helper pid {h.Pid} exited with code {h.ExitCode} after {up:0} s");
                _quickExits = up < 10 ? _quickExits + 1 : 0;
                int wait = HelperPolicy.Backoff(_quickExits);
                _notBefore = DateTime.UtcNow.AddSeconds(wait);
                if (wait > 0) Log($"starting it again in {wait} s");
                h.Dispose();
                _helper = null;
            }
            uint console = WTSGetActiveConsoleSessionId();
            var action = HelperPolicy.Decide(console, _helper?.Session, logonChange, changedSession);
            if (action == HelperAction.None) return;
            if (action == HelperAction.Restart) StopHelper($"{why ?? "watchdog"}: console session {console}");
            if (DateTime.UtcNow < _notBefore) return;
            try
            {
                _helper = Helper.Launch(_helperExe, console);
                Log($"helper started in session {console} on winsta0\\winlogon, pid {_helper.Pid} ({why ?? "watchdog"})");
            }
            catch (Exception e)
            {
                _quickExits++;
                _notBefore = DateTime.UtcNow.AddSeconds(HelperPolicy.Backoff(_quickExits));
                Log($"starting the helper in session {console} failed: {e.Message}");
            }
        }
    }

    void StopHelper(string why)
    {
        if (_helper is not { } h) return;
        Log($"stopping helper pid {h.Pid} ({why})");
        h.Terminate();
        h.Dispose();
        _helper = null;
    }

    // MARK: Ctrl+Alt+Del

    async Task ControlPipeLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream pipe;
            try
            {
                var sec = new PipeSecurity();
                sec.SetSecurityDescriptorSddlForm(SecureConstants.ServicePipeSddl);
                pipe = NamedPipeServerStreamAcl.Create(SecureConstants.ServicePipe, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 4096, 4096, sec);
            }
            catch (Exception e)
            {
                Log($"control pipe unavailable: {e.Message}");
                try { await Task.Delay(5000, ct); } catch (OperationCanceledException) { return; }
                continue;
            }
            using (pipe)
            {
                try
                {
                    await pipe.WaitForConnectionAsync(ct);
                    GetNamedPipeClientProcessId(pipe.SafePipeHandle.DangerousGetHandle(), out uint pid);
                    uint helperPid;
                    lock (_lock) helperPid = _helper is { Alive: true } h ? h.Pid : 0;
                    using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    timeout.CancelAfter(5000);
                    var f = await Framing.ReadAsync(pipe, 64, timeout.Token);
                    if (f is null) continue;
                    if (pid == 0 || pid != helperPid)
                    {
                        Log($"control pipe: refused a request from pid {pid} (not the helper, pid {helperPid})");
                        await pipe.WriteAsync(Framing.Encode((MessageType)0x03, "not the helper"u8), ct);
                        continue;
                    }
                    if ((byte)f.Value.type != 0x01) { Log($"control pipe: unknown request 0x{(byte)f.Value.type:X2}"); continue; }
                    bool allowed = SasPolicyAllowsServices(out int value);
                    SendSAS(false);
                    Log($"SendSAS (Ctrl+Alt+Del) for helper pid {pid}" +
                        (allowed ? "" : $"; WARNING: SoftwareSASGeneration is {value}, so Windows likely ignored it (install.ps1 sets it)"));
                    await pipe.WriteAsync(Framing.Encode((MessageType)(allowed ? 0x02 : 0x03),
                        allowed ? [] : "SoftwareSASGeneration policy does not allow services"u8.ToArray()), ct);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
                catch (Exception e) { Log($"control pipe: {e.Message}"); }
            }
        }
    }

    const string PolicyKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System";

    static bool SasPolicyAllowsServices(out int value)
    {
        using var k = Registry.LocalMachine.OpenSubKey(PolicyKey);
        value = k?.GetValue("SoftwareSASGeneration") is int v ? v : 0;
        return AllowsServices(value);
    }

    /// SoftwareSASGeneration: 0 none, 1 services, 2 Ease of Access apps, 3 both.
    internal static bool AllowsServices(int value) => (value & 1) != 0;

    void LogSasPolicy()
    {
        bool ok = SasPolicyAllowsServices(out int v);
        Log($"SoftwareSASGeneration = {v}: Ctrl+Alt+Del from the phone {(ok ? "works" : "will be ignored by Windows")}");
    }

    // MARK: log

    void OpenLog()
    {
        try
        {
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "logs");
            Directory.CreateDirectory(dir);
            var path = Path.Combine(dir, "secure-service.log");
            if (File.Exists(path) && new FileInfo(path).Length > 5 * 1024 * 1024)
                File.Move(path, Path.Combine(dir, "secure-service.1.log"), overwrite: true);
            _log = new StreamWriter(new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) { AutoFlush = true };
        }
        catch { _log = null; }
    }

    readonly object _logLock = new();
    void Log(string m)
    {
        lock (_logLock) { try { _log?.WriteLine($"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} {m}"); } catch { } }
    }

    [DllImport("kernel32.dll")] static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("sas.dll")] static extern void SendSAS([MarshalAs(UnmanagedType.Bool)] bool asUser);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetNamedPipeClientProcessId(IntPtr pipe, out uint pid);
}

/// A helper process started into a session as SYSTEM, on winsta0\winlogon.
sealed class Helper : IDisposable
{
    public uint Pid { get; }
    public uint Session { get; }
    public DateTime Started { get; } = DateTime.UtcNow;
    readonly IntPtr _process;

    Helper(IntPtr process, uint pid, uint session) { _process = process; Pid = pid; Session = session; }

    public bool Alive => GetExitCodeProcess(_process, out var code) && code == StillActive;
    public uint ExitCode => GetExitCodeProcess(_process, out var code) ? code : 0;

    /// Our own SYSTEM token, duplicated, moved to the console session
    /// (TokenSessionId; needs SeTcbPrivilege, which LocalSystem has), then
    /// CreateProcessAsUser on winsta0\winlogon so the helper can reach the
    /// secure desktop.
    public static Helper Launch(string exe, uint session)
    {
        if (!File.Exists(exe)) throw new FileNotFoundException("helper not found", exe);
        IntPtr self = IntPtr.Zero, dup = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(GetCurrentProcess(), TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_ASSIGN_PRIMARY | TOKEN_ADJUST_SESSIONID | TOKEN_ADJUST_DEFAULT, out self))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcessToken");
            if (!DuplicateTokenEx(self, TOKEN_ALL_ACCESS, IntPtr.Zero, 2 /* SecurityImpersonation */, 1 /* TokenPrimary */, out dup))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "DuplicateTokenEx");
            uint sid = session;
            if (!SetTokenInformation(dup, 12 /* TokenSessionId */, ref sid, 4))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetTokenInformation(TokenSessionId)");
            var si = new STARTUPINFO { cb = Marshal.SizeOf<STARTUPINFO>(), lpDesktop = @"winsta0\winlogon" };
            var cmd = new System.Text.StringBuilder($"\"{exe}\" --secure-helper");
            if (!CreateProcessAsUser(dup, exe, cmd, IntPtr.Zero, IntPtr.Zero, false, CREATE_NO_WINDOW, IntPtr.Zero,
                    Path.GetDirectoryName(exe), ref si, out var pi))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcessAsUser");
            CloseHandle(pi.hThread);
            return new Helper(pi.hProcess, pi.dwProcessId, session);
        }
        finally
        {
            if (dup != IntPtr.Zero) CloseHandle(dup);
            if (self != IntPtr.Zero) CloseHandle(self);
        }
    }

    public void Terminate()
    {
        if (Alive) TerminateProcess(_process, 1);
        WaitForSingleObject(_process, 3000);
    }

    public void Dispose() => CloseHandle(_process);

    const uint StillActive = 259;
    const uint TOKEN_ASSIGN_PRIMARY = 0x0001, TOKEN_DUPLICATE = 0x0002, TOKEN_QUERY = 0x0008,
        TOKEN_ADJUST_DEFAULT = 0x0080, TOKEN_ADJUST_SESSIONID = 0x0100, TOKEN_ALL_ACCESS = 0xF01FF;
    const uint CREATE_NO_WINDOW = 0x08000000;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb;
        public string? lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public uint dwProcessId, dwThreadId; }

    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool DuplicateTokenEx(IntPtr token, uint access, IntPtr attrs, int level, int type, out IntPtr newToken);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetTokenInformation(IntPtr token, int infoClass, ref uint info, int length);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CreateProcessAsUserW")]
    static extern bool CreateProcessAsUser(IntPtr token, string app, System.Text.StringBuilder cmdLine, IntPtr procAttrs, IntPtr threadAttrs,
        bool inherit, uint flags, IntPtr env, string? cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
}
