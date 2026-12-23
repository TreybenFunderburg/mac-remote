using System.IO;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using WinRemote;

namespace WinRemoteSvc;

/// Self-update without UAC (README-away.md). The service checks the
/// user-writable staging folder, copies it into its own SYSTEM-only work
/// folder, checks the signature (public key given at the elevated install)
/// and every file's hash, backs up, installs, and puts the old build back if
/// the new host does not accept a connection within 60 s. Every effect on
/// the machine is a hook, so tests run it on temp folders.
sealed class Updater
{
    public sealed record Paths(string Staging, string Work, string Backup, string AppDir, string SecureDir,
        string PublicKeyPath, string StatusPath);

    public sealed record Hooks(
        Action StopHost,
        Action StartHost,
        Func<bool> HostAccepts,
        Action RestartHelper,
        /// Runs file changes in the user's app folder as the signed-in user
        /// (impersonated), so SYSTEM never writes through links the user made.
        Action<Action> AsUser,
        Func<DateTime> Now,
        Func<TimeSpan, Task> Delay);

    public sealed record Result(string State, string Detail, string? Version = null, bool ServiceChanged = false);

    public static readonly TimeSpan HealthTimeout = TimeSpan.FromSeconds(60);
    const long MaxManifest = 512 * 1024;

    readonly Paths _p;
    readonly Hooks _h;
    readonly Action<string> _log;
    readonly SemaphoreSlim _one = new(1, 1);

    public Updater(Paths p, Hooks h, Action<string> log) { _p = p; _h = h; _log = log; }

    public JsonObject Status()
    {
        var o = ReadStatus();
        var staged = StagedVersion();
        if (staged is not null) o["staged"] = staged;
        return o;
    }

    JsonObject ReadStatus()
    {
        try { if (File.Exists(_p.StatusPath)) return JsonNode.Parse(File.ReadAllBytes(_p.StatusPath)) as JsonObject ?? new(); }
        catch (Exception e) when (e is IOException or JsonException) { }
        return new JsonObject();
    }

    string? StagedVersion()
    {
        var m = Path.Combine(_p.Staging, "manifest.json");
        try
        {
            var fi = new FileInfo(m);
            if (!fi.Exists || fi.Length > MaxManifest || (fi.Attributes & FileAttributes.ReparsePoint) != 0) return null;
            return UpdateManifest.Parse(File.ReadAllBytes(m), out _)?.Version;
        }
        catch (IOException) { return null; }
    }

    void WriteStatus(Result r, string? installed, string? manifestHash)
    {
        var o = ReadStatus();
        if (installed is not null) o["installed"] = installed;
        if (manifestHash is not null) o["appliedManifest"] = manifestHash;
        o["last"] = new JsonObject { ["at"] = new DateTimeOffset(_h.Now()).ToUnixTimeMilliseconds(), ["result"] = r.State, ["detail"] = r.Detail, ["version"] = r.Version };
        Directory.CreateDirectory(Path.GetDirectoryName(_p.StatusPath)!);
        var tmp = _p.StatusPath + ".tmp";
        File.WriteAllBytes(tmp, JsonSerializer.SerializeToUtf8Bytes(o, new JsonSerializerOptions { WriteIndented = true }));
        File.Move(tmp, _p.StatusPath, overwrite: true);
    }

    /// Null when nothing is staged or it is already installed; else the result.
    public async Task<Result?> CheckAndApply(bool explicitRequest)
    {
        if (!await _one.WaitAsync(0)) return explicitRequest ? new Result("busy", "an update is already running") : null;
        try { return await CheckAndApplyCore(explicitRequest); }
        finally { _one.Release(); }
    }

    async Task<Result?> CheckAndApplyCore(bool explicitRequest)
    {
        var mPath = Path.Combine(_p.Staging, "manifest.json");
        var sPath = Path.Combine(_p.Staging, "manifest.sig");
        if (!File.Exists(mPath)) return explicitRequest ? new Result("none", "nothing is staged") : null;
        byte[] manifest; string sig;
        try
        {
            foreach (var f in new[] { mPath, sPath })
            {
                var fi = new FileInfo(f);
                if (!fi.Exists) return Refuse("manifest.sig is missing", null, explicitRequest);
                if ((fi.Attributes & FileAttributes.ReparsePoint) != 0 || fi.Length > MaxManifest) return Refuse($"{fi.Name} is a link or too big", null, explicitRequest);
            }
            manifest = File.ReadAllBytes(mPath);
            sig = File.ReadAllText(sPath);
        }
        catch (IOException e) { return explicitRequest ? new Result("failed", "staging unreadable: " + e.Message) : null; }

        var hash = Convert.ToHexStringLower(SHA256.HashData(manifest));
        if (ReadStatus()["appliedManifest"]?.GetValue<string>() == hash)
            return explicitRequest ? new Result("none", "that build is already installed") : null;
        if (!File.Exists(_p.PublicKeyPath)) return Refuse("no update key installed (run the elevated install once)", hash, explicitRequest);
        if (!UpdateManifest.VerifySignature(manifest, sig, File.ReadAllText(_p.PublicKeyPath)))
            return Refuse("bad signature", hash, explicitRequest);
        var m = UpdateManifest.Parse(manifest, out var perr);
        if (m is null) return Refuse("bad manifest: " + perr, hash, explicitRequest);

        // Our own copy first: the staging folder stays writable by the user.
        var srcFiles = Path.Combine(_p.Staging, "files");
        try
        {
            ResetDir(_p.Work);
            CopyTree(srcFiles, _p.Work);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException)
        { return Refuse("copy failed: " + e.Message, hash, explicitRequest); }
        if (m.CheckFiles(_p.Work) is { } bad) return Refuse(bad, hash, explicitRequest);
        _log($"update {m.Version}: signature and {m.Files.Count} file hashes OK; installing");

        // Back up what is installed.
        var bApp = Path.Combine(_p.Backup, "app");
        var bSec = Path.Combine(_p.Backup, "secure");
        ResetDir(_p.Backup);
        _h.AsUser(() => { Directory.CreateDirectory(_p.AppDir); });
        CopyTree(_p.AppDir, bApp);
        if (Directory.Exists(_p.SecureDir)) CopyTree(_p.SecureDir, bSec);

        bool svcChanged = ServiceChanged(m);
        string? installError = null;
        _h.StopHost();
        try
        {
            _h.AsUser(() => CopyTree(_p.Work, _p.AppDir));
            if (Directory.Exists(_p.SecureDir)) CopyTree(_p.Work, _p.SecureDir, skipTray: true, renameLocked: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException) { installError = e.Message; }
        _h.RestartHelper();
        _h.StartHost();

        bool healthy = installError is null && await WaitHealthy();
        if (healthy)
        {
            var r = new Result("applied", $"version {m.Version} is running", m.Version, svcChanged);
            WriteStatus(r, m.Version, hash);
            _log($"update {m.Version}: host is back; done{(svcChanged ? " (the service restarts itself to use its new build)" : "")}");
            return r;
        }

        _log($"update {m.Version}: {(installError is null ? "the host did not come back in 60 s" : "install failed: " + installError)}; rolling back");
        _h.StopHost();
        try
        {
            _h.AsUser(() => CopyTree(bApp, _p.AppDir, mirror: true));
            if (Directory.Exists(bSec)) CopyTree(bSec, _p.SecureDir, renameLocked: true, mirror: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { _log($"rollback copy failed: {e.Message}"); }
        _h.RestartHelper();
        _h.StartHost();
        bool back = await WaitHealthy();
        var rb = new Result("rolledBack", (installError is null ? $"version {m.Version} did not start in 60 s" : $"version {m.Version} could not be installed ({installError})")
            + (back ? "; the old host is running again" : "; the old host did not answer either"), m.Version);
        // Remember the manifest so it is not retried every 30 s.
        WriteStatus(rb, null, hash);
        return rb;
    }

    bool ServiceChanged(UpdateManifest m)
    {
        var e = m.Files.FirstOrDefault(f => f.Path.Equals("WinRemoteSvc.exe", StringComparison.OrdinalIgnoreCase));
        var cur = Path.Combine(_p.SecureDir, "WinRemoteSvc.exe");
        if (e is null || !File.Exists(cur)) return false;
        using var s = File.OpenRead(cur);
        return Convert.ToHexStringLower(SHA256.HashData(s)) != e.Sha256;
    }

    Result? Refuse(string why, string? hash, bool explicitRequest)
    {
        _log($"update refused: {why}");
        var r = new Result("refused", why);
        var last = ReadStatus()["last"];
        // Log a refusal once per staged manifest, not every 30 s.
        if (explicitRequest || last?["detail"]?.GetValue<string>() != why) WriteStatus(r, null, null);
        return explicitRequest ? r : null;
    }

    async Task<bool> WaitHealthy()
    {
        var end = _h.Now() + HealthTimeout;
        while (_h.Now() < end)
        {
            await _h.Delay(TimeSpan.FromSeconds(2));
            if (_h.HostAccepts()) return true;
        }
        return false;
    }

    static void ResetDir(string dir)
    {
        if (Directory.Exists(dir))
        {
            if ((new DirectoryInfo(dir).Attributes & FileAttributes.ReparsePoint) != 0) Directory.Delete(dir);   // a link itself, never its target
            else Directory.Delete(dir, recursive: true);
        }
        Directory.CreateDirectory(dir);
    }

    /// Copies every file under `from` into `to`, never following links (a
    /// link anywhere stops the copy). `skipTray`: leave WinRemoteTray.* out
    /// (the secure folder). `renameLocked`: a file in use (the running
    /// service) is renamed to .old first, which Windows allows. `mirror`:
    /// also delete files in `to` that `from` lacks (a rollback).
    static void CopyTree(string from, string to, bool skipTray = false, bool renameLocked = false, bool mirror = false)
    {
        var src = new DirectoryInfo(from);
        if (!src.Exists) throw new InvalidOperationException($"{from} is missing");
        if ((src.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException($"{from} is a link");
        var dst = new DirectoryInfo(to);
        if (dst.Exists && (dst.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException($"{to} is a link");
        Directory.CreateDirectory(to);
        var copied = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var fi in src.EnumerateFileSystemInfos())
        {
            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException($"{fi.Name} is a link");
            copied.Add(fi.Name);
            var target = Path.Combine(to, fi.Name);
            if (fi is DirectoryInfo d) { CopyTree(d.FullName, target, skipTray, renameLocked, mirror); continue; }
            if (skipTray && fi.Name.StartsWith("WinRemoteTray.", StringComparison.OrdinalIgnoreCase)) continue;
            var t = new FileInfo(target);
            if (t.Exists && (t.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException($"{target} is a link");
            try { File.Copy(fi.FullName, target, overwrite: true); }
            catch (IOException) when (renameLocked && t.Exists)
            {
                var old = target + ".old";
                if (File.Exists(old)) File.Delete(old);
                File.Move(target, old);
                File.Copy(fi.FullName, target);
            }
        }
        if (!mirror) return;
        foreach (var fi in dst.EnumerateFileSystemInfos())
        {
            if (copied.Contains(fi.Name) || fi.Name.EndsWith(".old", StringComparison.OrdinalIgnoreCase)) continue;
            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
            if (fi is FileInfo) try { fi.Delete(); } catch (IOException) { }
        }
    }
}
