using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Win32;

namespace WinRemote.Away;

/// The user's host asking WinRemoteSecure (LocalSystem) for one of its fixed
/// operations over \\.\pipe\WinRemoteSecure-ops. The pipe must be owned by
/// SYSTEM, so a squatting pipe can't pose as the service.
sealed class SvcOpsClient
{
    readonly string _pipe;
    readonly bool _testOwn;
    public SvcOpsClient(string pipe = AwayOps.OpsPipe, bool testOwnPipe = false) { _pipe = pipe; _testOwn = testOwnPipe; }

    public async Task<JsonObject> CallAsync(object request, int timeoutMs = 120_000)
    {
        using var cts = new CancellationTokenSource(timeoutMs);
        using var pipe = new NamedPipeClientStream(".", _pipe, PipeDirection.InOut, PipeOptions.Asynchronous);
        try { await pipe.ConnectAsync(3000, cts.Token); }
        catch (Exception e) when (e is TimeoutException or IOException or OperationCanceledException)
        { throw new InvalidOperationException("the secure service is not running or too old (run the elevated install once)"); }
        string want = _testOwn ? System.Security.Principal.WindowsIdentity.GetCurrent().User!.Value : SecureConstants.SystemSid;
        if (!PipeInterop.OwnerIs(pipe, want)) throw new InvalidOperationException("the service pipe is not owned by SYSTEM; refused");
        await pipe.WriteAsync(Framing.Encode((MessageType)AwayOps.Request, AwayOps.Encode(request)), cts.Token);
        var f = await Framing.ReadAsync(pipe, AwayOps.MaxReply, cts.Token) ?? throw new InvalidOperationException("the service closed the pipe");
        var o = JsonNode.Parse(f.payload) as JsonObject ?? throw new InvalidOperationException("bad reply from the service");
        if (o["ok"]?.GetValue<bool>() != true) throw new InvalidOperationException(o["error"]?.GetValue<string>() ?? "the service refused");
        return o;
    }
}

/// Reads the PC facts the health card and the checklist need. Each call is
/// small; the slow ones (PowerShell) run every few minutes from AwayHub.
static class WindowsProbes
{
    public static (long used, long total) Ram()
    {
        var mem = new Power.PowerWin32.MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<Power.PowerWin32.MEMORYSTATUSEX>() };
        Power.PowerWin32.GlobalMemoryStatusEx(ref mem);
        return ((long)(mem.ullTotalPhys - mem.ullAvailPhys), (long)mem.ullTotalPhys);
    }

    public static List<(string drive, long? free, long? total)> Drives(IEnumerable<string> drives)
    {
        var list = new List<(string, long?, long?)>();
        foreach (var d in drives)
        {
            try
            {
                var di = new DriveInfo(d);
                list.Add(di.IsReady ? (d, di.AvailableFreeSpace, di.TotalSize) : (d, null, null));
            }
            catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException) { list.Add((d, null, null)); }
        }
        return list;
    }

    static string? Run(string exe, IEnumerable<string> args, int ms = 15000)
    {
        var psi = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        try
        {
            using var p = Process.Start(psi);
            if (p is null) return null;
            try { p.PriorityClass = ProcessPriorityClass.BelowNormal; } catch (Exception) { }
            var outTask = p.StandardOutput.ReadToEndAsync();
            if (!p.WaitForExit(ms)) { try { p.Kill(true); } catch (Exception) { } return null; }
            return outTask.Result;
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { return null; }
    }

    static string Sys(string exe) => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), exe);

    /// Backend state, online and key expiry (no peers, names or addresses).
    public static (bool found, string? backend, bool? online, string? keyExpiry) Tailscale()
    {
        string exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe");
        if (!File.Exists(exe)) return (false, null, null, null);
        var text = Run(exe, ["status", "--json"]);
        if (text is null) return (true, null, null, null);
        try
        {
            using var doc = JsonDocument.Parse(text);
            var r = doc.RootElement;
            string? state = r.TryGetProperty("BackendState", out var bs) ? bs.GetString() : null;
            string? exp = null; bool? online = null;
            if (r.TryGetProperty("Self", out var self))
            {
                if (self.TryGetProperty("KeyExpiry", out var ke) && ke.ValueKind == JsonValueKind.String) exp = ke.GetString();
                if (self.TryGetProperty("Online", out var on) && on.ValueKind is JsonValueKind.True or JsonValueKind.False) online = on.GetBoolean();
            }
            return (true, state, online, exp);
        }
        catch (JsonException) { return (true, null, null, null); }
    }

    public static (DateTimeOffset? pausedUntil, bool rebootPending) WindowsUpdate()
    {
        DateTimeOffset? until = null;
        using (var k = Registry.LocalMachine.OpenSubKey(AwayOps.WuKey))
            if (k?.GetValue("PauseUpdatesExpiryTime") is string s && DateTimeOffset.TryParse(s, null, System.Globalization.DateTimeStyles.AssumeUniversal, out var t))
                until = t;
        bool reboot = Exists(@"SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired")
                      || Exists(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending");
        return (until, reboot);
    }

    static bool Exists(string path) { using var k = Registry.LocalMachine.OpenSubKey(path); return k is not null; }

    public static (bool? on, bool? nla) Rdp()
    {
        using var ts = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Terminal Server");
        using var tcp = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp");
        bool? on = ts?.GetValue("fDenyTSConnections") is int d ? d == 0 : null;
        bool? nla = tcp?.GetValue("UserAuthentication") is int u ? u == 1 : null;
        return (on, nla);
    }

    public static (string? maker, string? model) Board()
    {
        using var k = Registry.LocalMachine.OpenSubKey(@"HARDWARE\DESCRIPTION\System\BIOS");
        return (k?.GetValue("BaseBoardManufacturer") as string, k?.GetValue("BaseBoardProduct") as string);
    }

    /// The wired adapter that reaches the LAN (for Wake-on-LAN): its MAC,
    /// IPv4 broadcast address and name. Null when there is none.
    public static (string mac, string broadcast, string name)? WiredAdapter()
    {
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up) continue;
            if (ni.NetworkInterfaceType is not (NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet or NetworkInterfaceType.FastEthernetT)) continue;
            var d = ni.Description;
            if (d.Contains("Hyper-V", StringComparison.OrdinalIgnoreCase) || d.Contains("Virtual", StringComparison.OrdinalIgnoreCase)
                || d.Contains("Tailscale", StringComparison.OrdinalIgnoreCase) || d.Contains("VPN", StringComparison.OrdinalIgnoreCase)) continue;
            var props = ni.GetIPProperties();
            if (!props.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork)) continue;
            var ua = props.UnicastAddresses.FirstOrDefault(u => u.Address.AddressFamily == AddressFamily.InterNetwork);
            if (ua is null) continue;
            var ip = ua.Address.GetAddressBytes();
            var mask = ua.IPv4Mask.GetAddressBytes();
            var bc = new byte[4];
            for (int i = 0; i < 4; i++) bc[i] = (byte)(ip[i] | ~mask[i]);
            var mac = string.Join(":", ni.GetPhysicalAddress().GetAddressBytes().Select(b => b.ToString("x2")));
            if (mac.Length != 17) continue;
            return (mac, string.Join(".", bc), ni.Description);
        }
        return null;
    }

    public static string? TailscaleIp()
    {
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up) continue;
            foreach (var ua in ni.GetIPProperties().UnicastAddresses)
            {
                var b = ua.Address.GetAddressBytes();
                if (ua.Address.AddressFamily == AddressFamily.InterNetwork && b[0] == 100 && (b[1] & 0xC0) == 64) return ua.Address.ToString();
            }
        }
        return null;
    }

    /// Sleep, hibernate and wake settings plus the wired adapter's
    /// Wake-on-LAN, read without admin rights.
    public static AwayOps.PowerState PowerSettings(string? adapterDescription)
    {
        string pc = Sys("powercfg.exe");
        int? Ac(params string[] q) => Run(pc, ["/q", "SCHEME_CURRENT", .. q]) is { } t ? AwayOps.ParseAcIndex(t) : null;
        int? standby = Ac("SUB_SLEEP", "STANDBYIDLE");
        int? hibernate = Ac("SUB_SLEEP", "HIBERNATEIDLE");
        int? wake = Ac("SUB_SLEEP", "RTCWAKE");
        bool? hibOn = null;
        using (var k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Power"))
            if (k?.GetValue("HibernateEnabled") is int h) hibOn = h != 0;
        bool? armed = null, magic = null;
        if (adapterDescription is not null)
        {
            if (Run(pc, ["/devicequery", "wake_armed"]) is { } list)
                armed = list.Split('\n').Any(l => l.Trim().Equals(adapterDescription, StringComparison.OrdinalIgnoreCase));
            magic = MagicPacketEnabled(adapterDescription);
        }
        return new AwayOps.PowerState(standby, hibernate, hibOn, wake, magic, armed);
    }

    /// The adapter's "*WakeOnMagicPacket" in its driver key (no admin needed).
    static bool? MagicPacketEnabled(string description)
    {
        using var cls = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}");
        if (cls is null) return null;
        foreach (var sub in cls.GetSubKeyNames())
        {
            if (sub.Length != 4 || !sub.All(char.IsAsciiDigit)) continue;
            try
            {
                using var k = cls.OpenSubKey(sub);
                if (k?.GetValue("DriverDesc") as string != description) continue;
                return k.GetValue("*WakeOnMagicPacket") is string v ? v == "1" : null;
            }
            catch (System.Security.SecurityException) { }
        }
        return null;
    }

    /// The built-in Remote Desktop firewall rules accept only Tailscale
    /// addresses (PowerShell; every 10 minutes at most).
    public static bool? RdpTailscaleOnly()
    {
        const string script = "$r = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' }); " +
                              "if ($r.Count -eq 0) { 'none' } else { ($r | Get-NetFirewallAddressFilter | ForEach-Object { $_.RemoteAddress -join ',' }) -join ';' }";
        var outText = Run(Sys(@"WindowsPowerShell\v1.0\powershell.exe"), ["-NoProfile", "-NonInteractive", "-Command", script], 30000)?.Trim();
        if (outText is null || outText.Length == 0) return null;
        if (outText == "none") return false;
        return outText.Split(';').All(set => set.Split(',').All(a => a is "100.64.0.0/10" or "100.64.0.0/255.192.0.0" or "fd7a:115c:a1e0::/48"));
    }
}
