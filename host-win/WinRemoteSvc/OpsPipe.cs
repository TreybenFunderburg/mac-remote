using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Win32;
using WinRemote;

namespace WinRemoteSvc;

/// \\.\pipe\WinRemoteSecure-ops (README-away.md): fixed operations for the
/// signed-in user's host. Each is safe for any local user to ask for: an
/// update must carry a valid signature, the Windows Update pause is at most
/// 35 days, and the power and Remote Desktop settings are fixed. One at a time.
sealed class OpsPipe
{
    readonly Action<string> _log;
    readonly Updater? _updater;
    readonly SemaphoreSlim _one = new(1, 1);
    /// Set after an update replaced the service's own exe and the host is back.
    public Action? ServiceReplaced { get; set; }

    public OpsPipe(Updater? updater, Action<string> log) { _updater = updater; _log = log; }

    public async Task RunAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream pipe;
            try
            {
                var sec = new PipeSecurity();
                sec.SetSecurityDescriptorSddlForm(AwayOps.OpsPipeSddl);
                pipe = NamedPipeServerStreamAcl.Create(AwayOps.OpsPipe, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 4096, AwayOps.MaxReply, sec);
            }
            catch (Exception e)
            {
                _log($"ops pipe unavailable: {e.Message}");
                try { await Task.Delay(5000, ct); } catch (OperationCanceledException) { return; }
                continue;
            }
            using (pipe)
            {
                try
                {
                    await pipe.WaitForConnectionAsync(ct);
                    using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    timeout.CancelAfter(5000);
                    var f = await Framing.ReadAsync(pipe, AwayOps.MaxRequest, timeout.Token);
                    if (f is null || (byte)f.Value.type != AwayOps.Request) continue;
                    var reply = await Handle(f.Value.payload);
                    await pipe.WriteAsync(Framing.Encode((MessageType)AwayOps.Reply, AwayOps.Encode(reply)), ct);
                    await pipe.FlushAsync(ct);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
                catch (Exception e) { _log($"ops pipe: {e.Message}"); }
            }
        }
    }

    internal async Task<object> Handle(byte[] payload)
    {
        JsonObject? req;
        try { req = JsonNode.Parse(payload) as JsonObject; }
        catch (JsonException) { req = null; }
        if (req is null) return new { ok = false, error = "bad request" };
        if (AwayOps.Validate(req, out var op, out var days) is { } bad) return new { ok = false, error = bad };
        if (op != "status" && !await _one.WaitAsync(0)) return new { ok = false, error = "another operation is running" };
        try
        {
            _log($"ops: {op}{(op == "wu.pause" ? $" {days} days" : "")}");
            object? result = op switch
            {
                "status" => new { service = typeof(OpsPipe).Assembly.GetName().Version?.ToString(), update = _updater?.Status() },
                "update.apply" => await ApplyUpdate(),
                "wu.pause" => PauseUpdates(days),
                "power.apply" => SystemTweaks.ApplyPower(_log),
                "rdp.enable" => SystemTweaks.EnableRdp(_log),
                _ => throw new InvalidOperationException("unknown op"),
            };
            return new { ok = true, result };
        }
        catch (Exception e) when (e is InvalidOperationException or IOException or UnauthorizedAccessException or Win32Exception)
        {
            _log($"ops: {op} failed: {e.Message}");
            return new { ok = false, error = e.Message };
        }
        finally { if (op != "status") _one.Release(); }
    }

    async Task<object> ApplyUpdate()
    {
        if (_updater is null) throw new InvalidOperationException("updates are not set up (run the elevated install once)");
        var r = await _updater.CheckAndApply(explicitRequest: true) ?? new Updater.Result("none", "nothing to do");
        if (r.State == "failed" || r.State == "refused" || r.State == "busy") throw new InvalidOperationException(r.Detail);
        if (r.ServiceChanged) ServiceReplaced?.Invoke();
        return new { state = r.State, detail = r.Detail, version = r.Version };
    }

    object PauseUpdates(int days)
    {
        var values = AwayOps.PauseValues(DateTime.UtcNow, days);
        using var k = Registry.LocalMachine.CreateSubKey(AwayOps.WuKey, writable: true)
            ?? throw new InvalidOperationException("could not open the Windows Update settings");
        foreach (var (name, value) in values) k.SetValue(name, value, RegistryValueKind.String);
        return new { pausedUntil = values["PauseUpdatesExpiryTime"] };
    }
}

/// Fixed machine settings the service applies (README-away.md).
static class SystemTweaks
{
    static string Sys(string exe) => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), exe);

    static (int code, string output) Run(string exe, IEnumerable<string> args, IDictionary<string, string>? env = null, int ms = 60_000)
    {
        var psi = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        if (env is not null) foreach (var (k, v) in env) psi.Environment[k] = v;
        using var p = Process.Start(psi) ?? throw new InvalidOperationException($"{exe} did not start");
        var o = p.StandardOutput.ReadToEndAsync();
        var e = p.StandardError.ReadToEndAsync();
        if (!p.WaitForExit(ms)) { try { p.Kill(true); } catch (Exception) { } throw new InvalidOperationException($"{Path.GetFileName(exe)} timed out"); }
        return (p.ExitCode, (o.Result + e.Result).Trim());
    }

    /// The wired adapter that reaches the LAN (its driver description).
    public static string? WiredAdapterDescription()
    {
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up) continue;
            if (ni.NetworkInterfaceType is not (NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet or NetworkInterfaceType.FastEthernetT)) continue;
            var d = ni.Description;
            if (d.Contains("Hyper-V", StringComparison.OrdinalIgnoreCase) || d.Contains("Virtual", StringComparison.OrdinalIgnoreCase)
                || d.Contains("Tailscale", StringComparison.OrdinalIgnoreCase) || d.Contains("VPN", StringComparison.OrdinalIgnoreCase)) continue;
            if (!ni.GetIPProperties().GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork)) continue;
            return d;
        }
        return null;
    }

    public static object ApplyPower(Action<string> log)
    {
        var done = new List<string>();
        foreach (var args in AwayOps.PowerCommands)
        {
            var (code, output) = Run(Sys("powercfg.exe"), args);
            if (code != 0) throw new InvalidOperationException($"powercfg {string.Join(' ', args)} failed: {output}");
            done.Add(string.Join(' ', args));
        }
        string? nic = WiredAdapterDescription();
        string wol = "no wired adapter found";
        if (nic is not null)
        {
            // The adapter description goes in through the environment, never
            // into the script text.
            const string script =
                "$ErrorActionPreference='Stop'; $a = Get-NetAdapter -Physical | Where-Object { $_.InterfaceDescription -eq $env:CWBR_NIC } | Select-Object -First 1; " +
                "if (-not $a) { 'adapter not found'; exit 3 }; " +
                "$p = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*WakeOnMagicPacket' -ErrorAction SilentlyContinue; " +
                "if ($p -and $p.RegistryValue -ne '1') { Set-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*WakeOnMagicPacket' -RegistryValue 1 }; " +
                "Enable-NetAdapterPowerManagement -Name $a.Name -WakeOnMagicPacket -ErrorAction SilentlyContinue; 'ok'";
            var (code, output) = Run(Sys(@"WindowsPowerShell\v1.0\powershell.exe"), ["-NoProfile", "-NonInteractive", "-Command", script],
                new Dictionary<string, string> { ["CWBR_NIC"] = nic });
            var (c2, o2) = Run(Sys("powercfg.exe"), ["/deviceenablewake", nic]);
            wol = code == 0 && c2 == 0 ? "on" : $"not fully set ({output} {o2})".Trim();
        }
        log($"power settings applied; Wake-on-LAN: {wol}");
        return new { applied = done, wakeOnLan = wol };
    }

    public static object EnableRdp(Action<string> log)
    {
        using (var ts = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Terminal Server", writable: true)
                        ?? throw new InvalidOperationException("Remote Desktop is not available on this Windows edition"))
            ts.SetValue("fDenyTSConnections", 0, RegistryValueKind.DWord);
        using (var tcp = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp", writable: true))
            tcp?.SetValue("UserAuthentication", 1, RegistryValueKind.DWord);   // Network Level Authentication
        // The built-in "Remote Desktop" rule group, by its language-independent
        // name, limited to Tailscale addresses.
        const string script =
            "$ErrorActionPreference='Stop'; $r = Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752'; " +
            "$r | Set-NetFirewallRule -RemoteAddress @('100.64.0.0/10','fd7a:115c:a1e0::/48'); $r | Enable-NetFirewallRule; 'ok'";
        var (code, output) = Run(Sys(@"WindowsPowerShell\v1.0\powershell.exe"), ["-NoProfile", "-NonInteractive", "-Command", script]);
        if (code != 0) throw new InvalidOperationException("firewall rules not set: " + output);
        Run(Sys("sc.exe"), ["config", "TermService", "start=", "demand"]);
        log("Remote Desktop on (NLA, Tailscale addresses only)");
        return new { on = true, nla = true, tailscaleOnly = true };
    }
}

/// The machine side of an update: the user's tray and host, the helper, the
/// logon task, impersonation, and the health probe.
static class UpdateHooks
{
    public static Updater.Paths? LoadPaths(Action<string> log)
    {
        var data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost");
        var cfgPath = Path.Combine(data, "secure", "update.json");
        if (!File.Exists(cfgPath)) { log("updates: no secure\\update.json (the elevated install writes it); self-update off"); return null; }
        try
        {
            var o = JsonNode.Parse(File.ReadAllBytes(cfgPath)) as JsonObject;
            var appDir = o?["appDir"]?.GetValue<string>();
            if (appDir is null || !Path.IsPathFullyQualified(appDir)) { log("updates: update.json has no appDir"); return null; }
            var u = Path.Combine(data, "update");
            return new Updater.Paths(Path.Combine(u, "staging"), Path.Combine(u, "work"), Path.Combine(u, "backup"), appDir,
                AppContext.BaseDirectory.TrimEnd('\\'), Path.Combine(data, "secure", "update-pub.pem"), Path.Combine(u, "status.json"));
        }
        catch (Exception e) when (e is IOException or JsonException or InvalidOperationException) { log($"updates: update.json unreadable: {e.Message}"); return null; }
    }

    public static int Port(Action<string> log)
    {
        var cfgPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "secure", "update.json");
        try { return JsonNode.Parse(File.ReadAllBytes(cfgPath))?["port"]?.GetValue<int>() ?? ProtocolConstants.DefaultPort; }
        catch (Exception) { return ProtocolConstants.DefaultPort; }
    }

    public static void StopHost(string appDir, Action<string> log)
    {
        foreach (var name in new[] { "WinRemoteTray", "WinRemoteHost" })
            foreach (var p in Process.GetProcessesByName(name))
            {
                try
                {
                    var path = p.MainModule?.FileName;
                    if (path is null || !string.Equals(Path.GetDirectoryName(path), appDir.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)) continue;
                    p.Kill(entireProcessTree: true);
                    p.WaitForExit(5000);
                    log($"updates: stopped {name} pid {p.Id}");
                }
                catch (Exception e) when (e is Win32Exception or InvalidOperationException) { }
                finally { p.Dispose(); }
            }
    }

    public static void StartHost(Action<string> log)
    {
        var psi = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "schtasks.exe"))
        { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in new[] { "/run", "/tn", "WinRemoteHost" }) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi);
        p?.WaitForExit(15000);
        log($"updates: logon task started (exit {p?.ExitCode})");
    }

    public static bool HostAccepts(int port)
    {
        try
        {
            using var c = new TcpClient();
            return c.ConnectAsync("127.0.0.1", port).Wait(2000) && c.Connected;
        }
        catch (Exception) { return false; }
    }

    /// Runs `a` as the user signed in at the console (their own token), so
    /// SYSTEM never writes into the user's folder with its own rights.
    public static void AsConsoleUser(Action a)
    {
        uint session = WTSGetActiveConsoleSessionId();
        if (!WTSQueryUserToken(session, out var token)) throw new InvalidOperationException("nobody is signed in at the console; the user's app folder can't be updated now");
        using var safe = new Microsoft.Win32.SafeHandles.SafeAccessTokenHandle(token);
        WindowsIdentity.RunImpersonated(safe, a);
    }

    [DllImport("kernel32.dll")] static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQueryUserToken(uint session, out IntPtr token);
}
