using System.IO;
using System.Security.Cryptography;
using System.Text.Json;

namespace WinRemote.Files;

/// An upload is staged as a hidden part file next to where it is going
/// (".cwbpart-<token>", on the same drive, so finishing is a rename), and a
/// small <token>.json in %LOCALAPPDATA%\WinRemoteHost\uploads says where
/// that is and where the file goes. Both survive a dropped connection or a
/// host restart, so the phone resumes from `have` instead of starting over.
/// The part file grows strictly in order; nothing is held whole in memory.
sealed class UploadStore
{
    public sealed record Meta(string Token, string Root, string Dir, string Name, long Size, string Dest, string PartFile, DateTime Created);

    public const string PartPrefix = ".cwbpart-";

    readonly string _dir;
    readonly object _lock = new();

    public UploadStore(string dir) { _dir = dir; }

    public static string DefaultDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "uploads");

    public string? PartPath(string token) => Load(token)?.PartFile;
    string MetaPath(string token) => Path.Combine(_dir, token + ".json");

    public Meta? Load(string token)
    {
        if (!FilesWire.ValidToken(token)) return null;
        try { return JsonSerializer.Deserialize<Meta>(File.ReadAllText(MetaPath(token))); }
        catch (Exception) { return null; }
    }

    /// Starts an upload, or finds the one already staged under this token for
    /// the same destination and size. Returns the bytes already stored.
    public (long have, string? error) Begin(string token, string root, string dir, string name, long size, string dest, string partDir)
    {
        if (!FilesWire.ValidToken(token)) return (0, "bad upload token");
        if (size < 0) return (0, "bad size");
        lock (_lock)
        {
            Directory.CreateDirectory(_dir);
            var old = Load(token);
            var part = Path.Combine(partDir, PartPrefix + token);
            if (old is not null && old.Root == root && old.Dir == dir && old.Name == name && old.Size == size && old.Dest == dest
                && old.PartFile == part && File.Exists(part))
            {
                long len = new FileInfo(part).Length;
                if (len > size) { using var fs = new FileStream(part, FileMode.Open, FileAccess.Write, FileShare.None); fs.SetLength(0); len = 0; }
                return (len, null);
            }
            if (old is not null) { try { File.Delete(old.PartFile); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }
            // A hidden file can't be opened with Create: start from no file.
            if (File.Exists(part)) File.Delete(part);
            using (new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { }
            try { File.SetAttributes(part, File.GetAttributes(part) | FileAttributes.Hidden); } catch (Exception) { }
            File.WriteAllText(MetaPath(token), JsonSerializer.Serialize(new Meta(token, root, dir, name, size, dest, part, DateTime.UtcNow)));
            return (0, null);
        }
    }

    /// Appends one chunk at `offset`, which must be exactly the bytes stored
    /// so far. Anything else is not written; the answer tells the phone where
    /// to continue from.
    public (long have, string? error) Append(string token, long offset, ReadOnlySpan<byte> data)
    {
        lock (_lock)
        {
            var meta = Load(token);
            var part = meta?.PartFile;
            if (meta is null || part is null || !File.Exists(part)) return (0, "no such upload (start it again)");
            using var fs = new FileStream(part, FileMode.Open, FileAccess.Write, FileShare.Read);
            long have = fs.Length;
            if (offset != have) return (have, "out of order");
            if (have + data.Length > meta.Size) return (have, "more bytes than the file's size");
            fs.Seek(have, SeekOrigin.Begin);
            fs.Write(data);
            return (have + data.Length, null);
        }
    }

    /// SHA-256 of the staged bytes, streamed in 1 MiB reads.
    public string Sha256(string token)
    {
        using var fs = new FileStream(PartPath(token) ?? throw new IOException("no such upload"), FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20);
        return Convert.ToHexStringLower(SHA256.HashData(fs));
    }

    public void Delete(string token)
    {
        if (!FilesWire.ValidToken(token)) return;
        lock (_lock)
        {
            if (PartPath(token) is { } part) { try { File.Delete(part); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }
            try { File.Delete(MetaPath(token)); } catch (IOException) { }
        }
    }

    /// Staged uploads nobody finished in a week are removed.
    public int Sweep(TimeSpan olderThan)
    {
        int n = 0;
        if (!Directory.Exists(_dir)) return 0;
        foreach (var f in Directory.EnumerateFiles(_dir, "*.json"))
        {
            var token = Path.GetFileNameWithoutExtension(f);
            var part = PartPath(token);
            DateTime touched;
            try { touched = part is not null && File.Exists(part) ? File.GetLastWriteTimeUtc(part) : File.GetLastWriteTimeUtc(f); }
            catch (Exception) { touched = File.GetLastWriteTimeUtc(f); }
            if (DateTime.UtcNow - touched > olderThan) { Delete(token); n++; }
        }
        return n;
    }
}
