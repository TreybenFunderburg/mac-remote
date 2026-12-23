using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32;

namespace WinRemote.Power;

/// The dashboard snapshot (plan section 2). Cheap sources every call; slow
/// ones (GPU, WSL stats, Tailscale, Windows Update, Mac) on their own timers,
/// refreshed in the background so a call never waits on them.
sealed class StatusCollector
{
    readonly PowerConfig _cfg;
    readonly Func<WslHelper?> _helper;
    readonly Action<string> _log;
    long _lastIdle, _lastKernel, _lastUser;
    double _cpu;
    readonly Dictionary<string, (long at, object? value)> _slow = new();
    readonly HashSet<string> _refreshing = new();

    public StatusCollector(PowerConfig cfg, Func<WslHelper?> helper, Action<string> log)
    {
        _cfg = cfg; _helper = helper; _log = log;
        SampleCpu();
    }

    void SampleCpu()
    {
        if (!PowerWin32.GetSystemTimes(out var idle, out var kernel, out var user)) return;
        long di = idle - _lastIdle, dk = kernel - _lastKernel, du = user - _lastUser;
        if (_lastKernel != 0 && dk + du > 0) _cpu = Math.Round(100.0 * (dk + du - di) / (dk + du), 1);
        _lastIdle = idle; _lastKernel = kernel; _lastUser = user;
    }

    object? Slow(string key, int everyMs, Func<Task<object?>> fetch)
    {
        long now = Environment.TickCount64;
        (long at, object? value) cur;
        lock (_slow)
        {
            _slow.TryGetValue(key, out cur);
            if ((cur.at == 0 || now - cur.at >= everyMs) && _refreshing.Add(key))
                _ = Task.Run(async () =>
                {
                    object? v = null;
                    try { v = await fetch(); } catch (Exception e) { v = new { error = e.Message }; }
                    lock (_slow) { _slow[key] = (Environment.TickCount64, v); _refreshing.Remove(key); }
                });
        }
        return cur.value;
    }

    public object Collect()
    {
        SampleCpu();
        var mem = new PowerWin32.MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<PowerWin32.MEMORYSTATUSEX>() };
        PowerWin32.GlobalMemoryStatusEx(ref mem);
        var lii = new PowerWin32.LASTINPUTINFO { cbSize = (uint)Marshal.SizeOf<PowerWin32.LASTINPUTINFO>() };
        PowerWin32.GetLastInputInfo(ref lii);
        long idleMs = (uint)Environment.TickCount - lii.dwTime;
        var locked = SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId());

        var disks = new List<object>();
        long? floorDriveFree = null;
        foreach (var d in _cfg.Drives)
        {
            try
            {
                var di = new DriveInfo(d);
                if (!di.IsReady) continue;
                disks.Add(new { drive = d, freeBytes = di.AvailableFreeSpace, totalBytes = di.TotalSize });
                floorDriveFree ??= di.AvailableFreeSpace;
            }
            catch (Exception) { }
        }

        var helper = _helper();
        object? wslStats = helper is null ? null : Slow("wsl", 10_000, async () => (object?)await helper.CallAsync("stats"));
        string wslState = helper?.State ?? "off";
        var gpu = Slow("gpu", 10_000, () => Task.FromResult(Gpu()));
        var ts = Slow("tailscale", 15_000, () => Task.FromResult(Tailscale()));
        var wu = Slow("wu", 60_000, () => Task.FromResult<object?>(WindowsUpdate()));
        object? mac = helper is not null && _cfg.MacHost.Length > 0
            ? Slow("mac", 60_000, async () => (object?)await helper.CallAsync("mac.check", null, 20_000)) : null;

        long floor = (long)_cfg.DiskFloorGiB << 30;
        long? linuxFree = wslStats is JsonElement w && w.TryGetProperty("rootFreeBytes", out var rf) && rf.TryGetInt64(out var lf) ? lf : null;
        bool? storageOk = floorDriveFree is null || linuxFree is null ? null : floorDriveFree >= floor && linuxFree >= floor;

        var alerts = new List<string>();
        if (floorDriveFree < floor) alerts.Add($"{_cfg.Drives[0]} below {_cfg.DiskFloorGiB} GiB free");
        if (linuxFree < floor) alerts.Add($"Linux disk below {_cfg.DiskFloorGiB} GiB free");
        if (helper is not null && wslState == "down") alerts.Add("WSL helper is down");
        if (wu is WuStatus { RebootRequired: true, PausedUntil: null }) alerts.Add("Windows Update reboot pending, updates not paused");

        return new
        {
            pc = new
            {
                name = Environment.MachineName,
                locked,
                uptimeSeconds = Environment.TickCount64 / 1000,
                idleSeconds = idleMs / 1000,
                cpuPercent = _cpu,
                ramUsedBytes = (long)(mem.ullTotalPhys - mem.ullAvailPhys),
                ramTotalBytes = (long)mem.ullTotalPhys,
            },
            gpu,
            disks,
            wsl = new { state = wslState, stats = wslStats },
            storageOk,
            tailscale = ts,
            windowsUpdate = wu,
            mac,
            alerts,
        };
    }

    static object? Gpu()
    {
        string exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "nvidia-smi.exe");
        if (!File.Exists(exe)) return null;
        var psi = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
        foreach (var a in new[] { "--query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu", "--format=csv,noheader,nounits" })
            psi.ArgumentList.Add(a);
        using var p = Process.Start(psi);
        if (p is null) return null;
        var line = p.StandardOutput.ReadLine();
        p.WaitForExit(3000);
        var f = line?.Split(',').Select(s => s.Trim()).ToArray();
        if (f is null || f.Length < 4) return null;
        static int? N(string s) => int.TryParse(s, out var v) ? v : null;
        return new { utilPercent = N(f[0]), vramUsedMB = N(f[1]), vramTotalMB = N(f[2]), tempC = N(f[3]) };
    }

    /// Backend state and key expiry only: no peers, names or addresses.
    static object? Tailscale()
    {
        string exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe");
        if (!File.Exists(exe)) return null;
        var psi = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
        psi.ArgumentList.Add("status"); psi.ArgumentList.Add("--json");
        using var p = Process.Start(psi);
        if (p is null) return null;
        var text = p.StandardOutput.ReadToEnd();
        p.WaitForExit(5000);
        using var doc = JsonDocument.Parse(text);
        var root = doc.RootElement;
        string? state = root.TryGetProperty("BackendState", out var bs) ? bs.GetString() : null;
        string? expiry = null; bool? online = null;
        if (root.TryGetProperty("Self", out var self))
        {
            if (self.TryGetProperty("KeyExpiry", out var ke) && ke.ValueKind == JsonValueKind.String) expiry = ke.GetString();
            if (self.TryGetProperty("Online", out var on) && on.ValueKind is JsonValueKind.True or JsonValueKind.False) online = on.GetBoolean();
        }
        return new { backendState = state, online, keyExpiry = expiry };
    }

    public sealed record WuStatus(bool RebootRequired, string? PausedUntil);

    static WuStatus WindowsUpdate()
    {
        bool reboot = KeyExists(@"SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired")
                   || KeyExists(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending");
        string? pause = null;
        using (var k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"))
        {
            if (k?.GetValue("PauseUpdatesExpiryTime") is string s && DateTime.TryParse(s, out var t) && t > DateTime.UtcNow)
                pause = t.ToUniversalTime().ToString("O");
        }
        return new WuStatus(reboot, pause);
    }

    static bool KeyExists(string path)
    {
        using var k = Registry.LocalMachine.OpenSubKey(path);
        return k is not null;
    }
}
