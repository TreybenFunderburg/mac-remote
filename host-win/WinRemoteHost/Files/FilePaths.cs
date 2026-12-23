using System.IO;

namespace WinRemote.Files;

/// One folder the phone may browse. `Path` is the Windows path the host
/// opens (a drive path, or \\wsl.localhost\<distro>\... for WSL folders);
/// `WslPath` is the same folder as WSL sees it (what Claude is told).
sealed record FileRoot(string Id, string Label, string Path, string Kind, string? WslPath)
{
    /// WSL folders are case-sensitive and take Linux names; Windows folders are not.
    public bool IsWsl => Kind == "wsl";
}

/// Path checks for everything the phone names. Pure where it can be, and the
/// one filesystem walk (Resolve) refuses any link on the way down.
static class FilePaths
{
    static readonly HashSet<string> Reserved = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    /// Why a single file or folder name is not allowed, or null. Windows rules
    /// apply to every root (WSL folders are written through the Windows share,
    /// which refuses the same characters).
    public static string? CheckName(string? name)
    {
        if (string.IsNullOrEmpty(name)) return "empty name";
        if (name.Length > 255) return "name longer than 255 characters";
        if (name is "." or "..") return "'.' and '..' are not names";
        foreach (var c in name)
        {
            if (c < 0x20 || c == 0x7F) return "control characters are not allowed";
            if (c is '/' or '\\' or ':' or '*' or '?' or '"' or '<' or '>' or '|') return $"'{c}' is not allowed in a name";
        }
        if (name[^1] is '.' or ' ') return "a name can't end with a dot or a space";
        if (name[0] == ' ') return "a name can't start with a space";
        var stem = name.Split('.')[0];
        if (Reserved.Contains(stem)) return $"'{stem}' is reserved by Windows";
        return null;
    }

    /// The components of a relative path from the phone ("" = the root itself).
    public static (string[] parts, string? error) Split(string? rel)
    {
        if (rel is null) return ([], "path is required");
        if (rel.Length == 0) return ([], null);
        if (rel.Length > 4096) return ([], "path longer than 4096 characters");
        if (rel.StartsWith('/') || rel.EndsWith('/')) return ([], "path must be relative, without a leading or trailing '/'");
        var parts = rel.Split('/');
        foreach (var p in parts)
            if (CheckName(p) is { } bad) return ([], $"bad path component: {bad}");
        return (parts, null);
    }

    /// Is `full` the root itself or inside it (no "..", no prefix tricks like root2)?
    public static bool IsInside(string rootFull, string full, bool caseSensitive)
    {
        var cmp = caseSensitive ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;
        var r = rootFull.TrimEnd('\\', '/');
        if (string.Equals(full.TrimEnd('\\', '/'), r, cmp)) return true;
        return full.StartsWith(r + System.IO.Path.DirectorySeparatorChar, cmp);
    }

    /// The Windows path for root + rel, or an error. Every existing component
    /// from the root down is checked: a symlink, junction or WSL link
    /// (any reparse point) is refused, so nothing leads out of the root.
    /// `mustExist`: the last component must exist.
    public static (string full, string? error) Resolve(FileRoot root, string? rel, bool mustExist = true)
    {
        var (parts, err) = Split(rel);
        if (err is not null) return ("", err);
        if (Secrets.Blocked(parts) is { } why) return ("", why);
        var cur = root.Path;
        for (int i = 0; i < parts.Length; i++)
        {
            cur = System.IO.Path.Join(cur, parts[i]);
            FileAttributes attrs;
            try { attrs = File.GetAttributes(cur); }
            catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
            {
                if (mustExist || i < parts.Length - 1) return ("", "not found");
                break;
            }
            catch (UnauthorizedAccessException) { return ("", "access denied"); }
            catch (IOException e) { return ("", e.Message); }
            if ((attrs & FileAttributes.ReparsePoint) != 0) return ("", "links are not followed");
            if (i < parts.Length - 1 && (attrs & FileAttributes.Directory) == 0) return ("", "not a folder");
        }
        string full;
        try { full = System.IO.Path.GetFullPath(cur); }
        catch (Exception e) when (e is ArgumentException or PathTooLongException or NotSupportedException) { return ("", "bad path"); }
        if (!IsInside(root.Path, full, root.IsWsl)) return ("", "outside the allowed folders");
        return (full, null);
    }

    /// The final, link-free location of a root folder (Documents may be a
    /// junction to another drive): the root's own link is followed once, at
    /// start-up, and everything below it is checked against that.
    public static string? Canonical(string path)
    {
        try
        {
            var di = new DirectoryInfo(path);
            if (!di.Exists) return null;
            var target = di.LinkTarget is null ? di.FullName : (di.ResolveLinkTarget(true)?.FullName ?? di.FullName);
            return System.IO.Path.GetFullPath(target).TrimEnd('\\');
        }
        catch (Exception) { return null; }
    }

    /// WSL path -> the Windows path of the same folder through \\wsl.localhost.
    public static string WslToUnc(string distro, string wslPath) =>
        $@"\\wsl.localhost\{distro}" + wslPath.Replace('/', '\\').TrimEnd('\\');

    /// The WSL path of a file under a root: the root's WslPath plus rel, or
    /// /mnt/<drive>/... for a Windows drive path.
    public static string? WslPathFor(FileRoot root, string full)
    {
        var rest = full.Length > root.Path.Length ? full[root.Path.Length..].TrimStart('\\', '/') : "";
        if (root.WslPath is { } wp) return rest.Length == 0 ? wp : wp.TrimEnd('/') + "/" + rest.Replace('\\', '/');
        if (full.Length >= 3 && char.IsAsciiLetter(full[0]) && full[1] == ':' && full[2] == '\\')
            return "/mnt/" + char.ToLowerInvariant(full[0]) + "/" + full[3..].Replace('\\', '/');
        return null;
    }
}

/// Folders and files that hold sign-in keys and tokens. The phone sees them
/// in a listing (with a lock) but can't open, download, preview, rename,
/// delete, search into or upload into them.
static class Secrets
{
    static readonly HashSet<string> Dirs = new(StringComparer.OrdinalIgnoreCase)
    {
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".codex", ".password-store",
        ".claude", "claude-pool", "gcloud", ".config/gh",
    };

    static readonly HashSet<string> Files = new(StringComparer.OrdinalIgnoreCase)
    {
        ".credentials.json", "credentials.json", "auth.json", ".netrc", "_netrc", ".pgpass", ".git-credentials",
        ".npmrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "token", "tokens.json", "hosts.yml",
    };

    static readonly string[] Suffixes = [".key", ".pem", ".p12", ".pfx", ".token", ".keychain", ".kdbx"];

    public static bool IsSecretDir(string name) =>
        Dirs.Contains(name) || name.StartsWith(".claude-", StringComparison.OrdinalIgnoreCase)
        // Folders named as private key stores ("x-private", ".secrets").
        || name.EndsWith("-private", StringComparison.OrdinalIgnoreCase) || name.Equals(".secrets", StringComparison.OrdinalIgnoreCase)
        || name.Equals("secrets", StringComparison.OrdinalIgnoreCase);

    public static bool IsSecretFile(string name) =>
        Files.Contains(name) || Suffixes.Any(s => name.EndsWith(s, StringComparison.OrdinalIgnoreCase))
        || name.Equals(".env", StringComparison.OrdinalIgnoreCase) || name.StartsWith(".env.", StringComparison.OrdinalIgnoreCase)
        || (name.StartsWith("id_", StringComparison.OrdinalIgnoreCase) && !name.EndsWith(".pub", StringComparison.OrdinalIgnoreCase)
            && (name.Contains("rsa", StringComparison.OrdinalIgnoreCase) || name.Contains("ed25519", StringComparison.OrdinalIgnoreCase)));

    /// A listing entry is shown locked.
    public static bool IsSecret(string name, bool isDir) => isDir ? IsSecretDir(name) : IsSecretFile(name) || IsSecretDir(name);

    /// Why this path is off limits, or null.
    public static string? Blocked(string[] parts)
    {
        for (int i = 0; i < parts.Length; i++)
        {
            bool last = i == parts.Length - 1;
            if (IsSecretDir(parts[i]) || (i > 0 && IsSecretDir(parts[i - 1] + "/" + parts[i])) || (last && IsSecretFile(parts[i])))
                return "this holds sign-in keys or tokens, so the phone can't open it";
        }
        return null;
    }
}
