// Away-ready pieces shared by the user's host and the WinRemoteSecure service
// (README-away.md): the service's "ops" pipe, the signed update manifest, and
// the fixed values for the Windows Update pause and the power settings.
// Everything here is pure (no I/O beyond what the caller passes), so it is
// unit-tested.

using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace WinRemote;

public static class AwayOps
{
    /// \\.\pipe\WinRemoteSecure-ops: fixed operations for a signed-in user's
    /// host. Network logons denied; SYSTEM and interactive users only.
    public const string OpsPipe = "WinRemoteSecure-ops";
    public const string OpsPipeSddl = "O:SYG:SYD:P(D;;GA;;;NU)(A;;GA;;;SY)(A;;GRGW;;;IU)";
    public const byte Request = 0x01, Reply = 0x02;
    public const int MaxRequest = 4096;
    public const int MaxReply = 64 * 1024;

    /// The operations the service accepts. Each one is safe for any local
    /// user to ask for: an update must carry a valid signature, the pause is
    /// at most 35 days, and the settings are fixed.
    public static readonly string[] Ops = ["status", "update.apply", "wu.pause", "power.apply", "rdp.enable"];
    public const int MaxPauseDays = 35;

    /// Null, or why the request is refused. `days` only for wu.pause.
    public static string? Validate(JsonObject req, out string op, out int days)
    {
        op = req["op"] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        days = 0;
        if (!Ops.Contains(op)) return "unknown op";
        foreach (var kv in req)
            if (kv.Key is not ("op" or "days")) return $"unknown field '{kv.Key}'";
        if (op == "wu.pause")
        {
            if (req["days"] is not JsonValue d || !d.TryGetValue<int>(out days) || days < 1 || days > MaxPauseDays)
                return $"days must be 1..{MaxPauseDays}";
        }
        else if (req.ContainsKey("days")) return "days is only for wu.pause";
        return null;
    }

    public static byte[] Encode(object o) => JsonSerializer.SerializeToUtf8Bytes(o);

    // ------------------------------------------------------------ Windows Update

    /// The values Settings > Windows Update > Pause writes, under
    /// HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings (UTC, ISO 8601 "Z").
    public static Dictionary<string, string> PauseValues(DateTime nowUtc, int days)
    {
        if (days < 1 || days > MaxPauseDays) throw new ArgumentOutOfRangeException(nameof(days));
        string start = nowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
        string end = nowUtc.AddDays(days).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
        return new()
        {
            ["PauseUpdatesStartTime"] = start,
            ["PauseUpdatesExpiryTime"] = end,
            ["PauseFeatureUpdatesStartTime"] = start,
            ["PauseFeatureUpdatesEndTime"] = end,
            ["PauseQualityUpdatesStartTime"] = start,
            ["PauseQualityUpdatesEndTime"] = end,
        };
    }

    public const string WuKey = @"SOFTWARE\Microsoft\WindowsUpdate\UX\Settings";

    // ------------------------------------------------------------ power

    /// powercfg calls for "never sleep on AC, hibernate off, wake timers on".
    /// The adapter's Wake-on-LAN is set separately (it needs the adapter name).
    public static readonly string[][] PowerCommands =
    [
        ["/change", "standby-timeout-ac", "0"],
        ["/change", "hibernate-timeout-ac", "0"],
        ["/hibernate", "off"],
        // SUB_SLEEP / RTCWAKE ("Allow wake timers"): 1 = enable.
        ["/setacvalueindex", "SCHEME_CURRENT", "SUB_SLEEP", "RTCWAKE", "1"],
        ["/setactive", "SCHEME_CURRENT"],
    ];

    /// What the checklist reads back (powercfg /q indexes and registry values).
    public sealed record PowerState(int? StandbyAcSeconds, int? HibernateAcSeconds, bool? HibernateEnabled,
        int? WakeTimersAc, bool? WolMagicPacket, bool? NicWakeArmed);

    /// Null when every setting is as wanted, else what is off, in plain words.
    public static List<string> PowerProblems(PowerState s)
    {
        var p = new List<string>();
        if (s.StandbyAcSeconds is not 0) p.Add(s.StandbyAcSeconds is null ? "sleep setting unknown" : "sleeps on AC");
        if (s.HibernateAcSeconds is not (0 or null)) p.Add("hibernates on AC");
        if (s.HibernateEnabled == true) p.Add("hibernation on");
        if (s.WakeTimersAc is not (1 or 2)) p.Add("wake timers off");
        return p;
    }

    public static List<string> WolProblems(PowerState s)
    {
        var p = new List<string>();
        if (s.WolMagicPacket != true) p.Add("\"Wake on Magic Packet\" is off on the wired adapter");
        if (s.NicWakeArmed != true) p.Add("the wired adapter may not wake the PC");
        return p;
    }

    /// Parses "Current AC Power Setting Index: 0x0000012c" from powercfg /q output.
    public static int? ParseAcIndex(string powercfgOutput)
    {
        foreach (var line in powercfgOutput.Split('\n'))
        {
            int i = line.IndexOf("Current AC Power Setting Index:", StringComparison.OrdinalIgnoreCase);
            if (i < 0) continue;
            var hex = line[(i + "Current AC Power Setting Index:".Length)..].Trim();
            if (hex.StartsWith("0x", StringComparison.OrdinalIgnoreCase)
                && int.TryParse(hex[2..], System.Globalization.NumberStyles.HexNumber, null, out var v)) return v;
        }
        return null;
    }
}

/// manifest.json + manifest.sig written by tools/stage-update.ps1 and checked
/// by the service before anything is installed (README-away.md).
public sealed class UpdateManifest
{
    public sealed record FileEntry(string Path, string Sha256, long Size);

    public string Version { get; private init; } = "";
    public string CreatedAt { get; private init; } = "";
    public IReadOnlyList<FileEntry> Files { get; private init; } = [];

    public const int MaxFiles = 2000;
    public const long MaxTotalBytes = 1L << 30;

    /// Parses and checks the manifest's own shape. Null + error when bad.
    public static UpdateManifest? Parse(byte[] json, out string? error)
    {
        try { return ParseCore(json, out error); }
        catch (Exception e) when (e is InvalidOperationException or FormatException or OverflowException)
        { error = "manifest has a field of the wrong type"; return null; }
    }

    static UpdateManifest? ParseCore(byte[] json, out string? error)
    {
        error = null;
        JsonNode? root;
        try { root = JsonNode.Parse(json); }
        catch (JsonException) { error = "manifest is not JSON"; return null; }
        if (root is not JsonObject o) { error = "manifest is not an object"; return null; }
        if (o["v"]?.GetValue<int>() != 1) { error = "manifest version must be 1"; return null; }
        var version = o["version"]?.GetValue<string>() ?? "";
        if (version.Length is < 1 or > 64 || !version.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '-' or '_' or '+'))
        { error = "bad version"; return null; }
        if (o["files"] is not JsonArray arr || arr.Count == 0 || arr.Count > MaxFiles) { error = "bad file list"; return null; }
        var files = new List<FileEntry>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long total = 0;
        foreach (var n in arr)
        {
            if (n is not JsonObject f) { error = "bad file entry"; return null; }
            string path = f["path"]?.GetValue<string>() ?? "";
            string sha = f["sha256"]?.GetValue<string>() ?? "";
            long size = f["size"]?.GetValue<long>() ?? -1;
            if (!SafeRelativePath(path)) { error = $"unsafe path '{path}'"; return null; }
            if (sha.Length != 64 || !sha.All(Uri.IsHexDigit)) { error = $"bad sha256 for {path}"; return null; }
            if (size < 0) { error = $"bad size for {path}"; return null; }
            if (!seen.Add(path.Replace('\\', '/'))) { error = $"duplicate path {path}"; return null; }
            total += size;
            files.Add(new FileEntry(path.Replace('\\', '/'), sha.ToLowerInvariant(), size));
        }
        if (total > MaxTotalBytes) { error = "update too large"; return null; }
        if (!files.Any(f => f.Path.Equals("WinRemoteHost.exe", StringComparison.OrdinalIgnoreCase)))
        { error = "manifest has no WinRemoteHost.exe"; return null; }
        return new UpdateManifest { Version = version, CreatedAt = o["createdAt"]?.GetValue<string>() ?? "", Files = files };
    }

    /// A relative path with at most 3 folders, plain names only: no drive,
    /// no root, no "..", no ":" (alternate streams), no control characters.
    public static bool SafeRelativePath(string p)
    {
        if (p.Length is < 1 or > 200) return false;
        var parts = p.Replace('\\', '/').Split('/');
        if (parts.Length > 4) return false;
        foreach (var part in parts)
        {
            if (part.Length == 0 || part == "." || part == "..") return false;
            if (part.EndsWith('.') || part.EndsWith(' ')) return false;
            if (!part.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '-' or '_' or '+')) return false;
            var stem = part.Split('.')[0].ToUpperInvariant();
            if (stem is "CON" or "PRN" or "AUX" or "NUL" || (stem.Length == 4 && (stem.StartsWith("COM") || stem.StartsWith("LPT")))) return false;
        }
        return true;
    }

    /// ECDSA P-256 over SHA-256 of the manifest bytes, IEEE P1363 (r||s),
    /// base64 in manifest.sig. `publicKeyPem` is the "PUBLIC KEY" PEM the
    /// service got at install.
    public static bool VerifySignature(byte[] manifestBytes, string sigBase64, string publicKeyPem)
    {
        try
        {
            using var ec = ECDsa.Create();
            ec.ImportFromPem(publicKeyPem);
            if (ec.KeySize != 256) return false;
            var sig = Convert.FromBase64String(sigBase64.Trim());
            return ec.VerifyData(manifestBytes, sig, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
        }
        catch (Exception e) when (e is CryptographicException or FormatException or ArgumentException) { return false; }
    }

    public static string Sign(byte[] manifestBytes, ECDsa key) =>
        Convert.ToBase64String(key.SignData(manifestBytes, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));

    /// Every listed file is present under `root` with the right size and
    /// hash, and nothing else is there. Null = all good.
    public string? CheckFiles(string root)
    {
        var listed = new HashSet<string>(Files.Select(f => f.Path), StringComparer.OrdinalIgnoreCase);
        foreach (var f in Files)
        {
            var full = Path.Combine(root, f.Path.Replace('/', Path.DirectorySeparatorChar));
            var fi = new FileInfo(full);
            if (!fi.Exists) return $"missing {f.Path}";
            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) return $"{f.Path} is a link";
            if (fi.Length != f.Size) return $"size of {f.Path} differs";
            using var s = fi.OpenRead();
            if (Convert.ToHexStringLower(SHA256.HashData(s)) != f.Sha256) return $"hash of {f.Path} differs";
        }
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
        {
            var rel = Path.GetRelativePath(root, file).Replace('\\', '/');
            if (!listed.Contains(rel)) return $"unlisted file {rel}";
        }
        return null;
    }

    /// Builds a manifest for a folder (tools/stage-update.ps1 and tests).
    public static byte[] Build(string root, string version, DateTime nowUtc)
    {
        var files = new JsonArray();
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories).OrderBy(f => f, StringComparer.Ordinal))
        {
            var rel = Path.GetRelativePath(root, file).Replace('\\', '/');
            using var s = File.OpenRead(file);
            files.Add(new JsonObject { ["path"] = rel, ["sha256"] = Convert.ToHexStringLower(SHA256.HashData(s)), ["size"] = new FileInfo(file).Length });
        }
        var o = new JsonObject { ["v"] = 1, ["version"] = version, ["createdAt"] = nowUtc.ToString("O"), ["files"] = files };
        return Encoding.UTF8.GetBytes(o.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
    }
}
