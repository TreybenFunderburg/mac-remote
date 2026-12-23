using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace WinRemote.Power;

/// Local power-tools settings: %LOCALAPPDATA%\WinRemoteHost\power-tools.json.
/// Untracked on purpose (paths, labels, the Mac's ssh alias); the repo has
/// host-win/power-tools.example.json with placeholders. The host refuses a
/// file that anyone but this user, SYSTEM or Administrators can change.
sealed class PowerConfig
{
    public sealed class Dir { [JsonPropertyName("id")] public string Id { get; set; } = ""; [JsonPropertyName("label")] public string Label { get; set; } = ""; [JsonPropertyName("path")] public string Path { get; set; } = ""; }
    public sealed class Root { [JsonPropertyName("id")] public string Id { get; set; } = ""; [JsonPropertyName("label")] public string Label { get; set; } = ""; [JsonPropertyName("dir")] public string Dir { get; set; } = ""; }
    public sealed class App { [JsonPropertyName("id")] public string Id { get; set; } = ""; [JsonPropertyName("label")] public string Label { get; set; } = ""; [JsonPropertyName("argv")] public string[] Argv { get; set; } = []; }

    /// WSL distro for new tabs and the helper.
    [JsonPropertyName("distro")] public string Distro { get; set; } = "Ubuntu";
    /// Absolute WSL path of host-win/wsl/cwb-remote (installed by hand). Empty = no WSL features.
    [JsonPropertyName("helperPath")] public string HelperPath { get; set; } = "";
    /// Windows Terminal window (wt -w <name>) that new tabs open in.
    [JsonPropertyName("wtWindow")] public string WtWindow { get; set; } = "cwb";
    /// Favorite folders (WSL paths) shown on the phone.
    [JsonPropertyName("dirs")] public List<Dir> Dirs { get; set; } = [];
    /// The WSL home for the Files tab (e.g. /home/you). Empty = ask the helper.
    [JsonPropertyName("wslHome")] public string WslHome { get; set; } = "";
    /// Any other folder must resolve under one of these (WSL paths).
    [JsonPropertyName("dirRoots")] public List<string> DirRoots { get; set; } = ["~"];
    /// Native Claude config roots, shown as accounts ("Claude 1", "Claude 2"...).
    [JsonPropertyName("claudeRoots")] public List<Root> ClaudeRoots { get; set; } = [new() { Id = "claude1", Label = "Claude 1", Dir = "~/.claude" }];
    /// Labels for ccpool profiles by folder name (folder names hold emails: config only).
    [JsonPropertyName("poolLabels")] public Dictionary<string, string> PoolLabels { get; set; } = [];
    [JsonPropertyName("codexHomes")] public List<Root> CodexHomes { get; set; } = [new() { Id = "codex1", Label = "Codex 1", Dir = "~/.codex" }];
    /// Start new Claude sessions inside tmux (socket "cwb") so answers need no focus.
    [JsonPropertyName("tmux")] public bool Tmux { get; set; } = true;
    /// Run new sessions in cwb.slice (systemd-run --user --scope), like cwb-claude.
    [JsonPropertyName("useSlice")] public bool UseSlice { get; set; } = true;
    /// Leave a shell open in the tab after Claude exits.
    [JsonPropertyName("shellAfterExit")] public bool ShellAfterExit { get; set; } = true;
    /// Extra claude arguments for every new session (from the helper's allow list).
    [JsonPropertyName("claudeArgs")] public List<string> ClaudeArgs { get; set; } = [];
    /// Apps for app.open: exact argv, never a shell string.
    [JsonPropertyName("apps")] public List<App> Apps { get; set; } = [];
    /// The scheduled task that restarts WSL and reopens sessions, and its log.
    [JsonPropertyName("wslRestartTask")] public string WslRestartTask { get; set; } = "CWB WSL restart";
    [JsonPropertyName("wslRestartLog")] public string WslRestartLog { get; set; } = "";
    /// ssh alias of the Mac for the status check; empty = no Mac check.
    [JsonPropertyName("macHost")] public string MacHost { get; set; } = "";
    /// Windows drives on the dashboard; the first one is checked against the disk floor.
    [JsonPropertyName("drives")] public List<string> Drives { get; set; } = ["C:"];
    [JsonPropertyName("diskFloorGiB")] public int DiskFloorGiB { get; set; } = 25;
    /// Width / height of the Upright window (a phone held upright).
    [JsonPropertyName("uprightAspect")] public double UprightAspect { get; set; } = 0.5;
    [JsonPropertyName("quickGrid")] public List<string> QuickGrid { get; set; } = ["claude.new", "text.send", "clip.pull", "upright.on", "pc.lock", "term.open"];

    public static string DefaultPath =>
        System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "power-tools.json");

    static readonly JsonSerializerOptions Json = new() { ReadCommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true };

    /// Defaults when the file is missing; null (and a log line) when it is unsafe or broken.
    public static PowerConfig? Load(string path, Action<string> log, bool checkAcl = true)
    {
        if (!File.Exists(path))
        {
            log($"power tools: no {System.IO.Path.GetFileName(path)}; using defaults (no WSL helper)");
            return new PowerConfig();
        }
        if (checkAcl && UnsafeWriter(path) is { } who)
        {
            log($"power tools: refusing {path}: {who} can change it (only this user, SYSTEM and Administrators may)");
            return null;
        }
        try
        {
            var cfg = JsonSerializer.Deserialize<PowerConfig>(File.ReadAllText(path), Json) ?? new PowerConfig();
            var problem = cfg.Validate();
            if (problem is not null) { log($"power tools: {path}: {problem}"); return null; }
            return cfg;
        }
        catch (JsonException e) { log($"power tools: {path} is not valid JSON: {e.Message}"); return null; }
    }

    /// Name of an account other than us / SYSTEM / Administrators with write access, else null.
    public static string? UnsafeWriter(string path)
    {
        var me = WindowsIdentity.GetCurrent().User!;
        var ok = new HashSet<string> { me.Value, "S-1-5-18", "S-1-5-32-544" };
        var acl = new FileInfo(path).GetAccessControl();
        const FileSystemRights write = FileSystemRights.WriteData | FileSystemRights.AppendData | FileSystemRights.ChangePermissions
                                     | FileSystemRights.TakeOwnership | FileSystemRights.Delete | FileSystemRights.WriteAttributes;
        foreach (FileSystemAccessRule r in acl.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (r.AccessControlType != AccessControlType.Allow || (r.FileSystemRights & write) == 0) continue;
            var sid = (SecurityIdentifier)r.IdentityReference;
            if (!ok.Contains(sid.Value))
            {
                try { return sid.Translate(typeof(NTAccount)).Value; } catch { return sid.Value; }
            }
        }
        return null;
    }

    static bool SafeToken(string s, int max) => s.Length is > 0 and <= 200 && s.Length <= max && s.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '_' or '-' or '/');

    public string? Validate()
    {
        if (!SafeToken(Distro, 64)) return "distro has characters that are not allowed";
        if (HelperPath.Length > 0 && (!HelperPath.StartsWith('/') || !SafeToken(HelperPath, 200))) return "helperPath must be an absolute WSL path";
        if (!SafeToken(WtWindow, 40) || WtWindow.Contains('/')) return "wtWindow has characters that are not allowed";
        if (WslHome.Length > 0 && (!WslHome.StartsWith('/') || !SafeToken(WslHome, 200) || WslHome.Contains(".."))) return "wslHome must be an absolute WSL path";
        if (UprightAspect is < 0.3 or > 1.0) return "uprightAspect must be between 0.3 and 1.0";
        foreach (var a in Apps) if (a.Argv.Length == 0) return $"app {a.Id} has no argv";
        if (ClaudeRoots.Count == 0) return "claudeRoots is empty";
        return null;
    }

    /// What the helper needs to know (sent once as `configure`).
    public object HelperConfig() => new
    {
        claudeRoots = ClaudeRoots.Select(r => new { label = r.Label, dir = r.Dir }),
        poolProfiles = true,
        poolLabels = PoolLabels,
        codexHomes = CodexHomes.Select(r => new { label = r.Label, dir = r.Dir }),
        dirRoots = DirRoots,
        macHost = MacHost,
    };
}
