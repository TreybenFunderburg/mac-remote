namespace WinRemote.Away;

/// One row of the Health card.
sealed record HealthItem(string Id, string Label, string State, string Value, string? Detail = null);

/// What the checks read, once a minute. Null = could not be read.
sealed record HealthInputs(
    long UptimeSeconds,
    IReadOnlyList<(string drive, long? free, long? total)> Drives,
    long? LinuxFree,
    string WslState,
    string? TailscaleBackend,
    bool? TailscaleOnline,
    long RamUsed,
    long RamTotal,
    int? Sessions,
    int? Waiting,
    long? WatchdogSyncAgeSeconds,
    bool WatchdogConfigured);

/// Host-side health checks (README-away.md): host, WSL, Tailscale, disks
/// against the floor, RAM, sessions, watchdog. Pure evaluation plus change
/// detection: a row must stay bad for two checks in a row before it alerts,
/// so one slow probe does not wake anyone.
sealed class HealthMonitor
{
    readonly long _floor;
    readonly Dictionary<string, (string? state, int count, string? alerted)> _prev = new();
    public IReadOnlyList<HealthItem> Items { get; private set; } = [];
    public long CheckedAt { get; private set; }
    public string Worst { get; private set; } = "unknown";

    public HealthMonitor(int floorGiB) { _floor = (long)floorGiB << 30; }

    static string GiB(long b) => b >= 10L << 30 ? $"{b >> 30} GiB" : $"{b / (double)(1L << 30):0.0} GiB";

    public List<HealthItem> Evaluate(HealthInputs h)
    {
        var items = new List<HealthItem>
        {
            new("host", "Host", "ok", "up " + Uptime(h.UptimeSeconds)),
            h.WslState switch
            {
                "up" => new HealthItem("wsl", "WSL", "ok", "up"),
                "restarting" or "starting" => new HealthItem("wsl", "WSL", "warn", h.WslState),
                "down" => new HealthItem("wsl", "WSL", "bad", "down", "The WSL helper is not answering"),
                _ => new HealthItem("wsl", "WSL", "unknown", "not set up"),
            },
            h.TailscaleBackend is null
                ? new HealthItem("tailscale", "Tailscale", "unknown", "not found")
                : h.TailscaleBackend == "Running" && h.TailscaleOnline != false
                    ? new HealthItem("tailscale", "Tailscale", "ok", "connected")
                    : new HealthItem("tailscale", "Tailscale", "bad", h.TailscaleBackend == "Running" ? "offline" : h.TailscaleBackend),
        };
        foreach (var (drive, free, total) in h.Drives)
            items.Add(Disk("disk." + drive, drive, free));
        items.Add(Disk("disk.linux", "Linux", h.LinuxFree));
        if (h.RamTotal > 0)
        {
            double pct = 100.0 * h.RamUsed / h.RamTotal;
            items.Add(new HealthItem("ram", "RAM", pct >= 97 ? "bad" : pct >= 90 ? "warn" : "ok",
                $"{pct:0}% used", $"{GiB(h.RamUsed)} of {GiB(h.RamTotal)}"));
        }
        items.Add(h.Sessions is { } n
            ? new HealthItem("sessions", "Sessions", "ok", $"{n} running" + (h.Waiting is > 0 ? $", {h.Waiting} waiting" : ""))
            : new HealthItem("sessions", "Sessions", "unknown", "no WSL helper"));
        items.Add(!h.WatchdogConfigured
            ? new HealthItem("watchdog", "Mac watchdog", "unknown", "no Mac configured")
            : h.WatchdogSyncAgeSeconds is not { } age
                ? new HealthItem("watchdog", "Mac watchdog", "unknown", "not synced yet")
                : age <= 15 * 60
                    ? new HealthItem("watchdog", "Mac watchdog", "ok", "synced")
                    : new HealthItem("watchdog", "Mac watchdog", "warn", $"last sync {Uptime(age)} ago", "The Mac may be off or unreachable"));
        return items;

        HealthItem Disk(string id, string label, long? free)
        {
            if (free is not { } f) return new HealthItem(id, label, "unknown", "not read");
            string state = f < 10L << 30 ? "bad" : f < _floor ? "warn" : "ok";
            return new HealthItem(id, label, state, GiB(f) + " free",
                state == "ok" ? null : $"below the {_floor >> 30} GiB floor");
        }
    }

    static string Uptime(long s) => s >= 86400 ? $"{s / 86400} d {s % 86400 / 3600} h" : s >= 3600 ? $"{s / 3600} h {s % 3600 / 60} min" : $"{Math.Max(1, s / 60)} min";

    static int Rank(string s) => s switch { "bad" => 3, "warn" => 2, "ok" => 1, _ => 0 };

    /// Runs the checks and returns the alerts for rows whose state changed
    /// (confirmed on two checks in a row).
    public List<Alert> Check(HealthInputs h, DateTimeOffset now)
    {
        var items = Evaluate(h);
        Items = items;
        CheckedAt = now.ToUnixTimeMilliseconds();
        Worst = items.Count == 0 ? "unknown" : items.OrderByDescending(i => Rank(i.State)).First().State;
        var alerts = new List<Alert>();
        foreach (var it in items)
        {
            _prev.TryGetValue(it.Id, out var p);
            int count = p.state == it.State ? p.count + 1 : 1;
            string alerted = p.alerted ?? "ok";   // a fresh start alerts only on trouble
            if (count >= 2 && it.State != alerted && it.State != "unknown")
            {
                var a = AlertFor(it, alerted);
                if (a is not null) alerts.Add(a);
                alerted = it.State;
            }
            _prev[it.Id] = (it.State, count, alerted);
        }
        return alerts;
    }

    static Alert? AlertFor(HealthItem it, string before)
    {
        bool worse = Rank(it.State) > Rank(before);
        string kind = it.Id.StartsWith("disk.") ? "disk" : "health";
        if (it.Id is "host" or "sessions") return null;
        if (!worse)
            return it.State == "ok"
                ? new Alert(kind, $"{it.Label} is OK again", it.Value, Collapse: "health." + it.Id)
                : null;
        return it.Id switch
        {
            var d when d.StartsWith("disk.") => new Alert("disk", $"Disk low: {it.Label}", $"{it.Value} ({it.Detail})",
                Urgent: it.State == "bad", Collapse: "health." + it.Id),
            "wsl" => new Alert("health", "WSL is down", "Sessions can't run. Restart WSL from the Power page.", Urgent: true, Collapse: "health.wsl"),
            "tailscale" => new Alert("health", "Tailscale is " + it.Value, "The PC may be unreachable from the phone.", Urgent: true, Collapse: "health.tailscale"),
            "ram" => new Alert("health", "RAM almost full", it.Value + " (" + it.Detail + ")", Urgent: it.State == "bad", Collapse: "health.ram"),
            "watchdog" => new Alert("health", "Mac watchdog not synced", it.Value, Collapse: "health.watchdog"),
            _ => new Alert("health", $"{it.Label}: {it.Value}", it.Detail ?? "", Collapse: "health." + it.Id),
        };
    }
}
