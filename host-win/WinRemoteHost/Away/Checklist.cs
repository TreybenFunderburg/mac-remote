using System.Text.Json;
using System.Text.Json.Nodes;

namespace WinRemote.Away;

sealed record ChecklistFix(string Action, string Label, JsonObject? Params, string Risk);

sealed record ChecklistItem(string Id, string Label, string State, string Value, string? Detail = null,
    ChecklistFix? Fix = null, string? Manual = null)
{
    public JsonObject ToJson()
    {
        var o = new JsonObject { ["id"] = Id, ["label"] = Label, ["state"] = State, ["value"] = Value };
        if (Detail is not null) o["detail"] = Detail;
        if (Fix is not null)
            o["fix"] = new JsonObject { ["action"] = Fix.Action, ["label"] = Fix.Label, ["params"] = Fix.Params?.DeepClone() ?? new JsonObject(), ["risk"] = Fix.Risk };
        if (Manual is not null) o["manual"] = Manual;
        return o;
    }
}

/// What the before-trip checks read. Null = unknown.
sealed record ChecklistInputs(
    DateTimeOffset Now,
    DateTimeOffset? WuPausedUntil,
    bool? WuRebootPending,
    bool TailscaleFound,
    string? TailscaleBackend,
    string? PcKeyExpiry,
    bool MacSynced,
    string? MacKeyExpiry,
    bool? RdpOn,
    bool? RdpNla,
    bool? RdpTailscaleOnly,
    AwayOps.PowerState? Power,
    JsonNode? AccountsSnapshot,
    bool AccountsHelper,
    IReadOnlyList<(string label, long? free)> Disks,
    int FloorGiB,
    bool PushKey,
    string? PushKeyProblem,
    int PushDevices,
    bool MacConfigured,
    bool WatchdogInstalled,
    long? WatchdogSyncAgeSeconds,
    bool? UpdateService,
    string? BoardMaker,
    string? BoardModel);

/// The before-trip page (README-away.md): live status plus one-tap fixes
/// where a fix exists, and a plain one-time step where a person must act.
static class Checklist
{
    static ChecklistFix Fix(string action, string label, string risk, JsonObject? p = null) => new(action, label, p, risk);

    public static List<ChecklistItem> Build(ChecklistInputs x)
    {
        var list = new List<ChecklistItem>();
        string Day(DateTimeOffset t) => t.ToString("MMM d");

        // Windows Update
        var pause = Fix("wu.pause", "Pause 5 weeks", "medium", new JsonObject { ["days"] = AwayOps.MaxPauseDays });
        if (x.WuPausedUntil is { } until && until > x.Now)
        {
            var left = (until - x.Now).TotalDays;
            list.Add(new ChecklistItem("wu", "Windows Update paused", left >= 14 ? "ok" : "warn", $"until {Day(until)}",
                left >= 14 ? null : $"Only {Math.Floor(left)} days left", left >= 30 ? null : pause));
        }
        else
            list.Add(new ChecklistItem("wu", "Windows Update paused", "bad", "not paused",
                x.WuRebootPending == true ? "An update is waiting to restart the PC" : "Windows may restart the PC for updates", pause));

        // Tailscale keys
        list.Add(KeyItem("tailscale.pc", "Tailscale key (PC)", x.TailscaleFound ? x.PcKeyExpiry : null, x.TailscaleFound, x.TailscaleBackend));
        list.Add(KeyItem("tailscale.mac", "Tailscale key (Mac)", x.MacKeyExpiry, x.MacSynced, x.MacSynced ? "Running" : null));

        // Remote Desktop
        if (x.RdpOn is null) list.Add(new ChecklistItem("rdp", "Remote Desktop backup", "unknown", "not read"));
        else if (x.RdpOn == true && x.RdpNla != false)
            list.Add(new ChecklistItem("rdp", "Remote Desktop backup", x.RdpTailscaleOnly == false ? "warn" : "ok",
                x.RdpTailscaleOnly == false ? "on, open beyond Tailscale" : "on",
                x.RdpTailscaleOnly == false ? "Limit it to Tailscale addresses" : "Windows' own Remote Desktop, if this app fails",
                x.RdpTailscaleOnly == false ? Fix("rdp.fix", "Limit to Tailscale", "high") : null));
        else
            list.Add(new ChecklistItem("rdp", "Remote Desktop backup", "bad", "off", "A second way in if this app fails",
                Fix("rdp.fix", "Turn on (Tailscale only)", "high")));

        // Power and Wake-on-LAN
        var powerFix = Fix("power.fix", "Fix power settings", "medium");
        if (x.Power is not { } ps) list.Add(new ChecklistItem("power", "Never sleeps", "unknown", "not read"));
        else
        {
            var probs = AwayOps.PowerProblems(ps);
            list.Add(probs.Count == 0
                ? new ChecklistItem("power", "Never sleeps", "ok", "on AC: no sleep, no hibernate; wake timers on")
                : new ChecklistItem("power", "Never sleeps", "bad", string.Join(", ", probs), null, powerFix));
            var wol = AwayOps.WolProblems(ps);
            list.Add(wol.Count == 0
                ? new ChecklistItem("wol", "Wake-on-LAN", "ok", "on (wired adapter)")
                : new ChecklistItem("wol", "Wake-on-LAN", "bad", "off", string.Join("; ", wol) + ". The fix drops the network for a few seconds.", powerFix));
        }

        // Accounts
        if (!x.AccountsHelper) list.Add(new ChecklistItem("accounts", "Accounts signed in", "unknown", "no accounts helper"));
        else
        {
            var (signedOut, total) = SignedOut(x.AccountsSnapshot);
            list.Add(total == 0
                ? new ChecklistItem("accounts", "Accounts signed in", "unknown", "not read yet")
                : signedOut.Count == 0
                    ? new ChecklistItem("accounts", "Accounts signed in", "ok", $"all {total}")
                    : new ChecklistItem("accounts", "Accounts signed in", "bad", $"{signedOut.Count} of {total} need sign-in",
                        string.Join(", ", signedOut) + ". Sign in from the Accounts tab."));
        }

        // Disk
        long floor = (long)x.FloorGiB << 30;
        var low = x.Disks.Where(d => d.free is { } f && f < floor).Select(d => d.label).ToList();
        var unknown = x.Disks.Where(d => d.free is null).Select(d => d.label).ToList();
        list.Add(low.Count > 0
            ? new ChecklistItem("disk", "Disk free", "bad", "low: " + string.Join(", ", low), $"Each needs {x.FloorGiB} GiB free")
            : unknown.Count == x.Disks.Count
                ? new ChecklistItem("disk", "Disk free", "unknown", "not read")
                : new ChecklistItem("disk", "Disk free", "ok", $"all above {x.FloorGiB} GiB" + (unknown.Count > 0 ? $" ({string.Join(", ", unknown)} not read)" : "")));

        // Push
        if (!x.PushKey)
            list.Add(new ChecklistItem("push", "Push alerts", "bad", "push key missing", x.PushKeyProblem,
                Manual: "On developer.apple.com > Certificates, IDs & Profiles > Keys, create a key with Apple Push Notifications service (APNs) ticked, download AuthKey_XXXXXXXXXX.p8 and put it in %LOCALAPPDATA%\\WinRemoteHost\\apns on the PC."));
        else if (x.PushDevices == 0)
            list.Add(new ChecklistItem("push", "Push alerts", "warn", "no phone registered", "Open the app once on each iPhone and iPad and allow notifications"));
        else
            list.Add(new ChecklistItem("push", "Push alerts", "ok", x.PushDevices == 1 ? "1 phone" : $"{x.PushDevices} phones", null,
                Fix("push.test", "Send a test", "low")));

        // Watchdog
        if (!x.MacConfigured) list.Add(new ChecklistItem("watchdog", "Mac watchdog", "unknown", "no Mac configured"));
        else if (!x.WatchdogInstalled) list.Add(new ChecklistItem("watchdog", "Mac watchdog", "bad", "not installed", "The host installs it on the next Mac sync"));
        else list.Add(x.WatchdogSyncAgeSeconds is { } age && age <= 15 * 60
            ? new ChecklistItem("watchdog", "Mac watchdog", "ok", "installed, synced", "Wakes the PC and says when it goes offline")
            : new ChecklistItem("watchdog", "Mac watchdog", "warn", "installed, not synced lately"));

        // Self-update
        list.Add(x.UpdateService switch
        {
            true => new ChecklistItem("update", "Updates without a UAC click", "ok", "ready"),
            false => new ChecklistItem("update", "Updates without a UAC click", "bad", "service too old",
                Manual: "Run the elevated install once (one UAC click at the PC); later updates need none."),
            _ => new ChecklistItem("update", "Updates without a UAC click", "bad", "secure service not reachable",
                Manual: "Run the elevated install once (one UAC click at the PC); later updates need none."),
        });

        // BIOS
        list.Add(new ChecklistItem("bios", "Turns on after a power cut", "manual", "BIOS setting (can't be read from Windows)",
            x.BoardModel is null ? null : $"{x.BoardMaker} {x.BoardModel}".Trim(), Manual: BiosStep(x.BoardMaker, x.BoardModel)));
        return list;
    }

    static ChecklistItem KeyItem(string id, string label, string? expiry, bool known, string? backend)
    {
        const string step = "In the Tailscale admin console (login.tailscale.com > Machines), open this machine's ... menu and choose Disable key expiry.";
        if (!known) return new ChecklistItem(id, label, "unknown", "not read", null, null, step);
        if (backend is not null && backend != "Running") return new ChecklistItem(id, label, "bad", "Tailscale " + backend, null, null, step);
        if (expiry is null || expiry.StartsWith("0001-")) return new ChecklistItem(id, label, "ok", "never expires");
        if (!DateTimeOffset.TryParse(expiry, out var t)) return new ChecklistItem(id, label, "unknown", "expiry unreadable", null, null, step);
        var days = (int)Math.Floor((t - DateTimeOffset.UtcNow).TotalDays);
        return new ChecklistItem(id, label, days < 30 ? "bad" : "warn",
            days < 0 ? "expired" : $"expires {t:MMM d} ({days} days)", "When it expires the machine drops off Tailscale until someone signs in again", null, step);
    }

    /// Labels of signed-out accounts and the total, from the accounts snapshot (0x68).
    public static (List<string> signedOut, int total) SignedOut(JsonNode? snap)
    {
        var outList = new List<string>();
        int total = 0;
        if (snap is not JsonObject o) return (outList, 0);
        foreach (var provider in new[] { "claude", "codex" })
        {
            if (o[provider]?["accounts"] is not JsonArray arr) continue;
            foreach (var a in arr)
            {
                if (a is not JsonObject card) continue;
                if (card["chip"]?.GetValue<string>() == "excluded") continue;
                total++;
                bool signedIn = card["signedIn"] is JsonValue v && v.TryGetValue<bool>(out var b) ? b : true;
                if (!signedIn || card["chip"]?.GetValue<string>() == "needsSignIn")
                    outList.Add(card["label"]?.GetValue<string>() ?? card["id"]?.GetValue<string>() ?? "an account");
            }
        }
        return (outList, total);
    }

    /// The one-time BIOS step, naming the menu for the board when known.
    public static string BiosStep(string? maker, string? model)
    {
        if (maker is not null && (maker.Contains("Micro-Star", StringComparison.OrdinalIgnoreCase) || maker.Contains("MSI", StringComparison.Ordinal)))
            return $"Restart the PC and press Delete during startup to open the MSI BIOS{(model is null ? "" : $" ({model})")}. " +
                   "Press F7 for Advanced mode. Settings > Advanced > Power Management Setup: set \"Restore after AC Power Loss\" to [Power On] " +
                   "and \"ErP Ready\" to [Disabled] (Wake-on-LAN needs it off). Settings > Advanced > Wake Up Event Setup: set " +
                   "\"Resume By PCI-E Device\" to [Enabled]. Press F10 and choose Yes to save.";
        if (maker is not null && maker.Contains("ASUS", StringComparison.OrdinalIgnoreCase))
            return "In the ASUS BIOS (Delete at startup, F7 Advanced mode): Advanced > APM Configuration: \"Restore AC Power Loss\" = Power On, \"ErP Ready\" = Disabled, \"Power On By PCI-E\" = Enabled. F10 to save.";
        if (maker is not null && maker.Contains("Gigabyte", StringComparison.OrdinalIgnoreCase))
            return "In the Gigabyte BIOS (Delete at startup): Settings > Platform Power: \"AC BACK\" = Always On, \"ErP\" = Disabled, \"Wake on LAN\" = Enabled. F10 to save.";
        return "In the PC's BIOS (usually Delete or F2 at startup), find the power-management page and set the \"restore after AC power loss\" option to Power On, turn ErP off and allow wake from PCI-E / LAN. Save and exit.";
    }
}
