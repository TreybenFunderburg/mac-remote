using System.IO;
using System.Text;

namespace WinRemote.Files;

/// Send to Claude: each session gets a folder under <WSL home>/cwb-inbox,
/// and each file a name that is safe to type into the session (no spaces,
/// quotes or shell characters) and sorts by when it arrived.
static class Inbox
{
    public const string Folder = "cwb-inbox";
    public const string NewSessionFolder = "new-session";

    /// The words typed into the session (one line, plain text, no leading "!").
    public static string Message(string wslPath) => $"Look at this file: {wslPath}";

    /// Letters, digits, '.', '_' and '-' only; anything else becomes '-'.
    /// Runs of '-' collapse, and the name never starts with '.' or '-'.
    public static string Clean(string raw, int max)
    {
        var sb = new StringBuilder(raw.Length);
        foreach (var ch in raw.Normalize(NormalizationForm.FormKD))
        {
            if (char.IsAsciiLetterOrDigit(ch) || ch is '.' or '_' or '-') sb.Append(ch);
            else if (char.GetUnicodeCategory(ch) == System.Globalization.UnicodeCategory.NonSpacingMark) continue;
            else sb.Append('-');
        }
        var s = sb.ToString();
        while (s.Contains("--")) s = s.Replace("--", "-");
        s = s.Trim('-', '.', '_');
        if (s.Length > max) s = s[..max].TrimEnd('-', '.', '_');
        return s;
    }

    /// The session's folder name (its tab name), or "new-session".
    public static string FolderFor(string? sessionName)
    {
        var s = sessionName is null ? "" : Clean(sessionName, 40);
        return s.Length == 0 ? NewSessionFolder : s;
    }

    /// "20261223-141502-photo.jpg"; "-2", "-3" ... before the extension if taken.
    public static string FileName(string original, DateTime localNow, Func<string, bool> exists)
    {
        var ext = Path.GetExtension(original);
        var stem = Path.GetFileNameWithoutExtension(original);
        var cleanExt = Clean(ext, 16);
        cleanExt = cleanExt.Length == 0 ? "" : "." + cleanExt.TrimStart('.');
        var cleanStem = Clean(stem, 80);
        if (cleanStem.Length == 0) cleanStem = "file";
        var stamp = localNow.ToString("yyyyMMdd-HHmmss", System.Globalization.CultureInfo.InvariantCulture);
        var name = $"{stamp}-{cleanStem}{cleanExt}";
        for (int n = 2; exists(name); n++) name = $"{stamp}-{cleanStem}-{n}{cleanExt}";
        return name;
    }

    /// "photo (2).jpg", "photo (3).jpg" ... for an upload whose name is taken
    /// (Keep both, the default).
    public static string Unique(string name, Func<string, bool> exists)
    {
        if (!exists(name)) return name;
        var ext = Path.GetExtension(name);
        var stem = Path.GetFileNameWithoutExtension(name);
        for (int n = 2; ; n++)
        {
            var c = $"{stem} ({n}){ext}";
            if (!exists(c)) return c;
        }
    }
}
