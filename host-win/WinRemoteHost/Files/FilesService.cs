using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using WinRemote.Power;

namespace WinRemote.Files;

/// A connection that can use the Files tab (in practice the phone's transfer
/// channel, a control connection, so big files never slow the video).
interface IFilesClient
{
    string Who { get; }
    void Send(MessageType type, byte[] payload);
    /// Bytes waiting in this connection's send queue.
    long QueuedBytes { get; }
}

/// The Files tab on the PC side (0x78-0x7F, Shared/FilesProtocol.cs): roots,
/// listings, search, thumbnails, folders, renames, Recycle Bin deletes (Face
/// ID), streamed downloads and resumable uploads, the Send to Claude inbox,
/// screenshots and clipboard pictures. Every path is checked against the
/// allowed roots by FilePaths.Resolve; sign-in key files are never opened.
sealed class FilesService : IDisposable
{
    public sealed record Options(string MetaDir, string TempDir, bool Dry = false);

    static readonly JsonSerializerOptions Wire = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull };
    /// Downloads nobody read for this long are closed (temp files deleted).
    static readonly TimeSpan IdleDownload = TimeSpan.FromMinutes(15);
    internal static TimeSpan NonceLifetime = TimeSpan.FromSeconds(90);
    /// A read asks for at most this much (the phone asks for 512 KiB).
    const int MaxRead = FilesWire.MaxChunk;
    /// Pause reads while this much is still queued for the connection.
    const long MaxQueued = 8L * 1024 * 1024;

    readonly Func<Task<IReadOnlyList<FileRoot>>> _roots;
    readonly byte[] _confirmKey;
    readonly Options _opt;
    readonly Action<string> _log;
    readonly AuditLog? _audit;
    readonly UploadStore _uploads;
    readonly object _lock = new();
    readonly Dictionary<string, Download> _downloads = new();
    readonly Dictionary<string, (byte[] nonce, string action, string paramsKey, DateTime until)> _confirms = new();
    readonly Dictionary<string, (IFilesClient owner, CancellationTokenSource cts)> _searches = new();
    readonly CancellationTokenSource _cts = new();
    IReadOnlyList<FileRoot>? _cachedRoots;
    long _cachedAt;

    sealed class Download(string id, IFilesClient owner, string path, long size, SafeFileHandle handle, bool temp)
    {
        public string Id => id;
        public IFilesClient Owner => owner;
        public string Path => path;
        public long Size => size;
        public SafeFileHandle Handle => handle;
        public bool Temp => temp;
        public long LastUsed = Environment.TickCount64;
    }

    /// The screenshot source (tests replace it). Returns the PNG's pixel size.
    internal Func<string, (int w, int h)> CaptureScreen { get; set; } = path =>
    {
        if (SecureWin32.IsSessionLocked(SecureWin32.CurrentSessionId()) == true) throw new IOException("the PC is locked; unlock it first");
        return FilesWin32.Screenshot(StreamedMonitor.Rect, path);
    };
    internal Func<DateTime> Now { get; set; } = () => DateTime.Now;
    /// Recycle Bin and WSL trash (tests replace them; nothing is ever deleted for good).
    internal Action<string> Recycle { get; set; } = FilesWin32.Recycle;
    internal Action<string, string, string> TrashWsl { get; set; } = (home, full, wsl) => FilesWin32.TrashWsl(home, full, wsl, DateTime.Now);

    public FilesService(Func<Task<IReadOnlyList<FileRoot>>> roots, byte[] pairingKey, Options opt, Action<string> log, AuditLog? audit = null)
    {
        _roots = roots; _opt = opt; _log = log; _audit = audit;
        _confirmKey = ConfirmProof.DeriveKey(pairingKey);
        _uploads = new UploadStore(opt.MetaDir);
        Directory.CreateDirectory(opt.TempDir);
        try { int n = _uploads.Sweep(TimeSpan.FromDays(7)); if (n > 0) log($"files: removed {n} unfinished upload(s) older than a week"); }
        catch (Exception e) { log($"files: upload sweep failed: {e.Message}"); }
        foreach (var f in Directory.EnumerateFiles(opt.TempDir)) { try { File.Delete(f); } catch (IOException) { } }
        _ = Task.Run(() => SweepLoop(_cts.Token));
    }

    /// The standard roots: Downloads, Desktop, Documents (Windows), the WSL
    /// home, and each power-tools favorite folder (WSL). Missing ones are left out.
    public static IReadOnlyList<FileRoot> StandardRoots(PowerConfig cfg, string? wslHome)
    {
        var list = new List<FileRoot>();
        void Add(string id, string label, string? path, string kind, string? wsl)
        {
            if (path is null) return;
            var canon = FilePaths.Canonical(path);
            if (canon is null) return;
            if (list.Any(r => string.Equals(r.Path, canon, StringComparison.OrdinalIgnoreCase))) return;
            list.Add(new FileRoot(id, label, canon, kind, wsl));
        }
        Add("downloads", "Downloads", FilesWin32.Downloads(), "windows", null);
        Add("desktop", "Desktop", Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "windows", null);
        Add("documents", "Documents", Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "windows", null);
        if (wslHome is { Length: > 1 } home && home.StartsWith('/'))
        {
            Add("wsl-home", "WSL home", FilePaths.WslToUnc(cfg.Distro, home), "wsl", home.TrimEnd('/'));
            foreach (var d in cfg.Dirs)
            {
                var p = d.Path.StartsWith("~") ? home.TrimEnd('/') + d.Path[1..] : d.Path;
                if (!p.StartsWith('/') || p.Contains("/../") || p.EndsWith("/..")) continue;
                Add("dir-" + d.Id, d.Label, FilePaths.WslToUnc(cfg.Distro, p), "wsl", p.TrimEnd('/'));
            }
        }
        return list;
    }

    async Task<IReadOnlyList<FileRoot>> Roots()
    {
        lock (_lock)
            if (_cachedRoots is not null && Environment.TickCount64 - _cachedAt < 30_000) return _cachedRoots;
        var r = await _roots();
        lock (_lock) { _cachedRoots = r; _cachedAt = Environment.TickCount64; }
        return r;
    }

    async Task<FileRoot> Root(string? id)
    {
        var roots = await Roots();
        return roots.FirstOrDefault(r => r.Id == id) ?? throw new FilesError("unknown folder (refresh the list)");
    }

    sealed class FilesError(string message) : Exception(message);

    // ------------------------------------------------------------ dispatch

    public void Handle(IFilesClient c, MessageType type, byte[] payload)
    {
        try
        {
            switch (type)
            {
                case MessageType.FilesRequest: OnRequest(c, payload); break;
                case MessageType.FilesUpload: OnChunk(c, payload); break;
                case MessageType.FilesRead: OnRead(c, payload); break;
            }
        }
        catch (Exception e) { _log($"{c.Who}: {type} refused: {e.GetType().Name}: {e.Message}"); }
    }

    public void Detach(IFilesClient c)
    {
        List<Download> mine;
        List<CancellationTokenSource> searches;
        lock (_lock)
        {
            mine = _downloads.Values.Where(d => d.Owner == c).ToList();
            foreach (var d in mine) _downloads.Remove(d.Id);
            searches = _searches.Where(kv => kv.Value.owner == c).Select(kv => kv.Value.cts).ToList();
            foreach (var k in _searches.Where(kv => kv.Value.owner == c).Select(kv => kv.Key).ToList()) _searches.Remove(k);
        }
        foreach (var d in mine) CloseDownload(d);
        foreach (var s in searches) s.Cancel();
    }

    void Reply(IFilesClient c, string? id, string op, object? result = null, string? error = null) =>
        c.Send(MessageType.FilesReply, JsonSerializer.SerializeToUtf8Bytes(
            error is null ? new { id, op, ok = true, result } : (object)new { id, op, ok = false, error }, Wire));

    sealed class Req
    {
        public string Id = "", Op = "";
        public JsonElement Root;
        public string? Str(string k) => Root.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        public long? Long(string k) => Root.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out var n) ? n : null;
        public bool Bool(string k) => Root.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.True;
        public string Need(string k) => Str(k) ?? throw new FilesError($"'{k}' is required");
    }

    void OnRequest(IFilesClient c, byte[] payload)
    {
        Req r;
        try
        {
            using var doc = JsonDocument.Parse(payload);
            var root = doc.RootElement.Clone();
            if (root.ValueKind != JsonValueKind.Object) throw new JsonException();
            r = new Req { Root = root };
            r.Id = r.Str("id") ?? "";
            r.Op = r.Str("op") ?? "";
        }
        catch (JsonException) { Reply(c, null, "", error: "bad request"); return; }
        if (!FilesWire.ValidId(r.Id)) { Reply(c, null, r.Op, error: "bad request id"); return; }
        _ = Task.Run(async () =>
        {
            var sw = Stopwatch.StartNew();
            try
            {
                var result = await Execute(c, r);
                if (result is not NoReply) Reply(c, r.Id, r.Op, result);
            }
            catch (FilesError e) { Reply(c, r.Id, r.Op, error: e.Message); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Reply(c, r.Id, r.Op, error: e is UnauthorizedAccessException ? "access denied" : e.Message);
            }
            catch (Exception e)
            {
                _log($"{c.Who}: files {r.Op} failed: {e}");
                Reply(c, r.Id, r.Op, error: $"{e.GetType().Name}: {e.Message}");
            }
        });
    }

    /// Marks an op that answered on its own (needsConfirm, search).
    sealed class NoReply { public static readonly NoReply Value = new(); }

    async Task<object?> Execute(IFilesClient c, Req r)
    {
        switch (r.Op)
        {
            case "roots":
                lock (_lock) _cachedRoots = null;
                return new { roots = (await Roots()).Select(x => new { id = x.Id, label = x.Label, kind = x.Kind, wslPath = x.WslPath }) };
            case "list": return await List(r);
            case "search": return await Search(c, r);
            case "cancel":
                {
                    CancellationTokenSource? cts = null;
                    lock (_lock) if (_searches.Remove(r.Need("target"), out var s)) cts = s.cts;
                    cts?.Cancel();
                    return new { cancelled = cts is not null };
                }
            case "thumb": return await Thumb(r);
            case "mkdir": return await Mkdir(c, r);
            case "rename": return await Rename(c, r);
            case "delete": return await Delete(c, r);
            case "download": return await Open(c, r);
            case "close":
                {
                    Download? d;
                    lock (_lock) { if (_downloads.Remove(r.Need("dl"), out d) && d.Owner != c) { _downloads[d.Id] = d; d = null; } }
                    if (d is not null) CloseDownload(d);
                    return new { closed = d is not null };
                }
            case "uploadBegin": return await UploadBegin(r);
            case "uploadFinish": return await UploadFinish(c, r);
            case "uploadCancel":
                {
                    var tok = r.Need("up");
                    if (!FilesWire.ValidToken(tok)) throw new FilesError("bad upload token");
                    _uploads.Delete(tok);
                    return new { cancelled = true };
                }
            case "screenshot": return Screenshot(c);
            case "clipboardGet": return ClipboardGet(c);
            case "locate":
                {
                    // The path a Claude session should read: for "tell Claude about this file".
                    var root = await Root(r.Str("root"));
                    var (full, err) = FilePaths.Resolve(root, r.Need("path"));
                    if (err is not null) throw new FilesError(err);
                    return new { root = root.Id, path = r.Need("path"), wslPath = FilePaths.WslPathFor(root, full), message = Inbox.Message(FilePaths.WslPathFor(root, full) ?? full) };
                }
        }
        throw new FilesError("unknown op");
    }

    // ------------------------------------------------------------ browse

    static long Ms(DateTime utc) => new DateTimeOffset(utc).ToUnixTimeMilliseconds();

    static object Entry(FileSystemInfo fi, string? relPath = null)
    {
        bool dir = (fi.Attributes & FileAttributes.Directory) != 0;
        bool link = (fi.Attributes & FileAttributes.ReparsePoint) != 0;
        long size = 0;
        if (!dir && fi is FileInfo f) { try { size = f.Length; } catch (IOException) { } }
        return new
        {
            name = fi.Name, path = relPath, dir, size, mtime = Ms(fi.LastWriteTimeUtc), link = link ? true : (bool?)null,
            locked = Secrets.IsSecret(fi.Name, dir) ? true : (bool?)null,
            hidden = (fi.Attributes & FileAttributes.Hidden) != 0 || fi.Name.StartsWith('.') ? true : (bool?)null,
        };
    }

    static bool Listed(FileSystemInfo fi) => !fi.Name.StartsWith(UploadStore.PartPrefix, StringComparison.Ordinal);

    async Task<object> List(Req r)
    {
        var root = await Root(r.Str("root"));
        var rel = r.Str("path") ?? "";
        var (full, err) = FilePaths.Resolve(root, rel);
        if (err is not null) throw new FilesError(err);
        var di = new DirectoryInfo(full);
        if (!di.Exists) throw new FilesError("not a folder");
        var opts = new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = 0, RecurseSubdirectories = false, ReturnSpecialDirectories = false };
        var entries = di.EnumerateFileSystemInfos("*", opts).Where(Listed).Select(fi => Entry(fi)).ToList();
        return new { root = root.Id, path = rel, wslPath = FilePaths.WslPathFor(root, full), entries };
    }

    /// Streams matches as FilesProgress {id, op:"search", items} batches, then
    /// the final reply. Links are never followed; node_modules and .git are
    /// skipped unless "all" is set; sign-in key folders are never entered.
    async Task<object> Search(IFilesClient c, Req r)
    {
        var root = await Root(r.Str("root"));
        var rel = r.Str("path") ?? "";
        var query = r.Need("query").Trim();
        if (query.Length == 0) throw new FilesError("type something to search for");
        bool all = r.Bool("all");
        var (full, err) = FilePaths.Resolve(root, rel);
        if (err is not null) throw new FilesError(err);
        var cts = CancellationTokenSource.CreateLinkedTokenSource(_cts.Token);
        lock (_lock) _searches[r.Id] = (c, cts);
        int count = 0;
        bool cancelled = false;
        var batch = new List<object>();
        long lastFlush = Environment.TickCount64;
        void Flush()
        {
            if (batch.Count == 0) return;
            c.Send(MessageType.FilesProgress, JsonSerializer.SerializeToUtf8Bytes(new { id = r.Id, op = "search", items = batch }, Wire));
            batch = [];
            lastFlush = Environment.TickCount64;
        }
        try
        {
            var opts = new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = 0, RecurseSubdirectories = false };
            var stack = new Stack<(string full, string rel)>();
            stack.Push((full, rel));
            while (stack.Count > 0)
            {
                if (cts.IsCancellationRequested) { cancelled = true; break; }
                var (dirFull, dirRel) = stack.Pop();
                IEnumerable<FileSystemInfo> items;
                try { items = new DirectoryInfo(dirFull).EnumerateFileSystemInfos("*", opts).ToList(); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { continue; }
                foreach (var fi in items)
                {
                    if (!Listed(fi)) continue;
                    bool dir = (fi.Attributes & FileAttributes.Directory) != 0;
                    bool link = (fi.Attributes & FileAttributes.ReparsePoint) != 0;
                    var childRel = dirRel.Length == 0 ? fi.Name : dirRel + "/" + fi.Name;
                    if (fi.Name.Contains(query, StringComparison.OrdinalIgnoreCase))
                    {
                        batch.Add(Entry(fi, childRel));
                        count++;
                    }
                    if (dir && !link && !Secrets.IsSecretDir(fi.Name) && (all || fi.Name is not ("node_modules" or ".git")))
                        stack.Push((fi.FullName, childRel));
                }
                if (batch.Count >= 200 || (batch.Count > 0 && Environment.TickCount64 - lastFlush > 300)) Flush();
                // Let the connection drain if the phone is slow to read.
                while (c.QueuedBytes > MaxQueued && !cts.IsCancellationRequested) await Task.Delay(50);
            }
            Flush();
        }
        finally
        {
            lock (_lock) if (_searches.TryGetValue(r.Id, out var s) && s.cts == cts) _searches.Remove(r.Id);
            cts.Dispose();
        }
        return new { done = true, count, cancelled };
    }

    async Task<object> Thumb(Req r)
    {
        var root = await Root(r.Str("root"));
        var (full, err) = FilePaths.Resolve(root, r.Need("path"));
        if (err is not null) throw new FilesError(err);
        if (!File.Exists(full)) throw new FilesError("not a file");
        if (!FilesWin32.IsImage(full)) throw new FilesError("no thumbnail for this kind of file");
        int px = (int)Math.Clamp(r.Long("px") ?? 160, 32, 1024);
        var (jpeg, w, h) = FilesWin32.Thumbnail(full, px);
        return new { jpeg = Convert.ToBase64String(jpeg), w, h };
    }

    // ------------------------------------------------------------ change

    async Task<object> Mkdir(IFilesClient c, Req r)
    {
        var root = await Root(r.Str("root"));
        var parentRel = r.Str("path") ?? "";
        var name = r.Need("name");
        if (FilePaths.CheckName(name) is { } bad) throw new FilesError(bad);
        var rel = parentRel.Length == 0 ? name : parentRel + "/" + name;
        var (parent, perr) = FilePaths.Resolve(root, parentRel);
        if (perr is not null) throw new FilesError(perr);
        if (!Directory.Exists(parent)) throw new FilesError("not a folder");
        var (full, err) = FilePaths.Resolve(root, rel, mustExist: false);
        if (err is not null) throw new FilesError(err);
        if (File.Exists(full) || Directory.Exists(full)) throw new FilesError("something with that name is already there");
        if (!_opt.Dry) Directory.CreateDirectory(full);
        Audit(c, r.Id, "files.mkdir", root.Id, rel, "done", null);
        return new { root = root.Id, path = rel };
    }

    async Task<object> Rename(IFilesClient c, Req r)
    {
        var root = await Root(r.Str("root"));
        var rel = r.Need("path");
        var name = r.Need("name");
        if (FilePaths.CheckName(name) is { } bad) throw new FilesError(bad);
        if (Secrets.IsSecretFile(name) || Secrets.IsSecretDir(name)) throw new FilesError("that name is kept for sign-in keys");
        var (full, err) = FilePaths.Resolve(root, rel);
        if (err is not null) throw new FilesError(err);
        if (rel.Length == 0) throw new FilesError("a top folder can't be renamed");
        var parentRel = rel.Contains('/') ? rel[..rel.LastIndexOf('/')] : "";
        var newRel = parentRel.Length == 0 ? name : parentRel + "/" + name;
        var (dest, derr) = FilePaths.Resolve(root, newRel, mustExist: false);
        if (derr is not null) throw new FilesError(derr);
        bool caseOnly = string.Equals(full, dest, StringComparison.OrdinalIgnoreCase) && !string.Equals(full, dest, StringComparison.Ordinal);
        if (!caseOnly && (File.Exists(dest) || Directory.Exists(dest))) throw new FilesError("something with that name is already there");
        if (!_opt.Dry)
        {
            if (Directory.Exists(full)) Directory.Move(full, dest);
            else File.Move(full, dest);
        }
        Audit(c, r.Id, "files.rename", root.Id, rel + " -> " + name, "done", null);
        return new { root = root.Id, path = newRel };
    }

    /// Recycle Bin (Windows folders) or the WSL trash, after the Face ID proof.
    async Task<object?> Delete(IFilesClient c, Req r)
    {
        var root = await Root(r.Str("root"));
        var rel = r.Need("path");
        if (rel.Length == 0) throw new FilesError("a top folder can't be deleted");
        var (full, err) = FilePaths.Resolve(root, rel);
        if (err is not null) throw new FilesError(err);
        var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["path"] = rel, ["root"] = root.Id };
        var name = Path.GetFileName(full);
        if (!Proof(c, r, FilesWire.DeleteAction, canon, root.IsWsl ? $"Move {name} to the WSL trash" : $"Move {name} to the Recycle Bin"))
            return NoReply.Value;
        try
        {
            string where;
            if (_opt.Dry) where = "dry run";
            else if (root.IsWsl)
            {
                var roots = await Roots();
                var home = roots.FirstOrDefault(x => x.Id == "wsl-home") ?? throw new FilesError("no WSL home to hold the trash");
                TrashWsl(home.Path, full, FilePaths.WslPathFor(root, full) ?? "");
                where = "WSL trash";
            }
            else { Recycle(full); where = "Recycle Bin"; }
            Audit(c, r.Id, FilesWire.DeleteAction, root.Id, rel, "done", null);
            return new { root = root.Id, path = rel, movedTo = where };
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or FilesError)
        {
            Audit(c, r.Id, FilesWire.DeleteAction, root.Id, rel, "failed", e.Message);
            throw;
        }
    }

    /// First call: answer needsConfirm with a nonce and return false. Second
    /// call (with nonce and proof): true only for a valid, fresh proof over
    /// exactly this id, action and params.
    bool Proof(IFilesClient c, Req r, string action, SortedDictionary<string, string> canon, string summary)
    {
        string paramsKey = string.Join("\n", canon.Select(kv => kv.Key + "=" + kv.Value));
        var proofHex = r.Str("proof");
        if (proofHex is null)
        {
            var nonce = RandomNumberGenerator.GetBytes(32);
            lock (_lock)
            {
                var now = DateTime.UtcNow;
                foreach (var stale in _confirms.Where(kv => kv.Value.until <= now).Select(kv => kv.Key).ToList()) _confirms.Remove(stale);
                _confirms[r.Id] = (nonce, action, paramsKey, now + NonceLifetime);
            }
            c.Send(MessageType.FilesReply, JsonSerializer.SerializeToUtf8Bytes(new
            {
                id = r.Id, op = r.Op, ok = false, needsConfirm = true, nonce = Convert.ToHexStringLower(nonce), summary, action,
            }, Wire));
            return false;
        }
        (byte[] nonce, string action, string paramsKey, DateTime until) pending;
        lock (_lock)
            if (!_confirms.Remove(r.Id, out pending)) throw new FilesError("no confirmation pending for this request");
        byte[] proof, nonceGiven;
        try { proof = Convert.FromHexString(proofHex); nonceGiven = Convert.FromHexString(r.Str("nonce") ?? ""); }
        catch (FormatException) { proof = []; nonceGiven = []; }
        bool ok = pending.until > DateTime.UtcNow && pending.action == action && pending.paramsKey == paramsKey
                  && CryptographicOperations.FixedTimeEquals(nonceGiven, pending.nonce)
                  && ConfirmProof.Verify(_confirmKey, pending.nonce, r.Id, action, canon, proof);
        if (!ok)
        {
            _log($"{c.Who}: {action}: Face ID proof refused");
            Audit(c, r.Id, action, canon.GetValueOrDefault("root") ?? "", canon.GetValueOrDefault("path") ?? "", "refused", "bad or expired proof");
            throw new FilesError("confirmation refused (bad or expired proof)");
        }
        return true;
    }

    void Audit(IFilesClient c, string id, string action, string root, string path, string state, string? error) =>
        _audit?.Write(c.Who, id, action, new Dictionary<string, object?> { ["root"] = root, ["path"] = path }, null, state, error, 0);

    // ------------------------------------------------------------ downloads

    async Task<object> Open(IFilesClient c, Req r)
    {
        var root = await Root(r.Str("root"));
        var rel = r.Need("path");
        var (full, err) = FilePaths.Resolve(root, rel);
        if (err is not null) throw new FilesError(err);
        if (!File.Exists(full)) throw new FilesError("not a file");
        var fi = new FileInfo(full);
        var d = Register(c, full, temp: false);
        return new { dl = d.Id, size = d.Size, mtime = Ms(fi.LastWriteTimeUtc), name = fi.Name, wslPath = FilePaths.WslPathFor(root, full) };
    }

    Download Register(IFilesClient c, string full, bool temp)
    {
        var handle = File.OpenHandle(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, FileOptions.SequentialScan);
        var d = new Download(Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(12)), c, full, RandomAccess.GetLength(handle), handle, temp);
        lock (_lock) _downloads[d.Id] = d;
        return d;
    }

    void CloseDownload(Download d)
    {
        try { d.Handle.Dispose(); } catch (Exception) { }
        if (d.Temp) { try { File.Delete(d.Path); } catch (IOException) { } }
    }

    /// One piece of a download, read straight into the outgoing frame. Runs
    /// on the connection's reader, so pieces go out in the order asked.
    void OnRead(IFilesClient c, byte[] payload)
    {
        string? dl = null;
        long offset = -1, length = 0;
        try
        {
            using var doc = JsonDocument.Parse(payload);
            var e = doc.RootElement;
            if (e.TryGetProperty("dl", out var a) && a.ValueKind == JsonValueKind.String) dl = a.GetString();
            if (e.TryGetProperty("offset", out var o) && o.ValueKind == JsonValueKind.Number) offset = o.GetInt64();
            if (e.TryGetProperty("length", out var l) && l.ValueKind == JsonValueKind.Number) length = l.GetInt64();
        }
        catch (JsonException) { }
        Download? d = null;
        if (dl is not null) lock (_lock) if (_downloads.TryGetValue(dl, out var x) && x.Owner == c) d = x;
        if (d is null || offset < 0 || length <= 0)
        {
            c.Send(MessageType.FilesData, FilesWire.EncodeChunk(new { dl, offset, error = d is null ? "no such download (open it again)" : "bad read" }, []));
            return;
        }
        d.LastUsed = Environment.TickCount64;
        // Don't let the send queue grow without bound if the phone reads faster than the link drains.
        for (int i = 0; i < 200 && c.QueuedBytes > MaxQueued; i++) Thread.Sleep(10);
        int n = (int)Math.Min(Math.Min(length, MaxRead), Math.Max(0, d.Size - offset));
        var (buf, at) = FilesWire.ChunkBuffer(new { dl = d.Id, offset, eof = offset + n >= d.Size }, n);
        int got = 0;
        try
        {
            while (got < n)
            {
                int k = RandomAccess.Read(d.Handle, buf.AsSpan(at + got, n - got), offset + got);
                if (k == 0) break;
                got += k;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            c.Send(MessageType.FilesData, FilesWire.EncodeChunk(new { dl = d.Id, offset, error = e.Message }, []));
            return;
        }
        if (got < n) buf = FilesWire.EncodeChunk(new { dl = d.Id, offset, eof = true }, buf.AsSpan(at, got));
        c.Send(MessageType.FilesData, buf);
    }

    object Screenshot(IFilesClient c)
    {
        var name = $"PC screenshot {Now():yyyy-MM-dd HH.mm.ss}.png";
        var path = Path.Combine(_opt.TempDir, Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(8)) + ".png");
        var (w, h) = CaptureScreen(path);
        var d = Register(c, path, temp: true);
        _log($"{c.Who}: screenshot {w}x{h} ({d.Size / 1024} KB)");
        return new { dl = d.Id, size = d.Size, name, width = w, height = h };
    }

    object ClipboardGet(IFilesClient c)
    {
        var path = Path.Combine(_opt.TempDir, Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(8)) + ".png");
        if (FilesWin32.ClipboardImageToPng(path))
        {
            var d = Register(c, path, temp: true);
            return new { image = true, dl = d.Id, size = d.Size, name = $"PC clipboard {Now():yyyy-MM-dd HH.mm.ss}.png" };
        }
        var text = ClipboardAccess.GetText(_log);
        return text is { Length: > 0 } ? new { text } : (object)new { empty = true };
    }

    // ------------------------------------------------------------ uploads

    /// dest: "folder" (root + path), "inbox" (Send to Claude: the session's
    /// folder under <WSL home>/cwb-inbox) or "clipboard" (a picture for the
    /// PC clipboard, staged in the temp folder).
    async Task<object> UploadBegin(Req r)
    {
        var token = r.Need("up");
        if (!FilesWire.ValidToken(token)) throw new FilesError("bad upload token");
        var size = r.Long("size") ?? throw new FilesError("'size' is required");
        if (size < 0) throw new FilesError("bad size");
        var name = r.Need("name");
        if (FilePaths.CheckName(name) is { } bad) throw new FilesError(bad);
        var dest = r.Str("dest") ?? "folder";
        string rootId, dirRel, partDir;
        switch (dest)
        {
            case "folder":
                {
                    var root = await Root(r.Str("root"));
                    dirRel = r.Str("path") ?? "";
                    if (Secrets.IsSecretFile(name)) throw new FilesError("that name is kept for sign-in keys");
                    var (dir, err) = FilePaths.Resolve(root, dirRel);
                    if (err is not null) throw new FilesError(err);
                    if (!Directory.Exists(dir)) throw new FilesError("not a folder");
                    rootId = root.Id; partDir = dir;
                    break;
                }
            case "inbox":
                {
                    var root = await InboxRoot();
                    // One level at a time, so the first send makes cwb-inbox
                    // too; each level is checked for links before it is used.
                    var (top, terr) = FilePaths.Resolve(root, Inbox.Folder, mustExist: false);
                    if (terr is not null) throw new FilesError(terr);
                    if (!_opt.Dry) Directory.CreateDirectory(top);
                    dirRel = Inbox.Folder + "/" + Inbox.FolderFor(r.Str("session"));
                    var (dir, err) = FilePaths.Resolve(root, dirRel, mustExist: false);
                    if (err is not null) throw new FilesError(err);
                    if (!_opt.Dry) Directory.CreateDirectory(dir);
                    rootId = root.Id; partDir = dir;
                    break;
                }
            case "clipboard":
                rootId = ""; dirRel = ""; partDir = _opt.TempDir;
                break;
            default: throw new FilesError("unknown destination");
        }
        var (have, berr) = _uploads.Begin(token, rootId, dirRel, name, size, dest, partDir);
        if (berr is not null) throw new FilesError(berr);
        string? warning = null;
        try
        {
            if (Path.GetPathRoot(partDir) is { Length: > 0 } drive && !drive.StartsWith(@"\\"))
            {
                long free = new DriveInfo(drive).AvailableFreeSpace;
                if (free < size - have) { _uploads.Delete(token); throw new FilesError($"not enough free space on the PC's {drive.TrimEnd('\\')} drive for this file"); }
                if (free - (size - have) < 25L * 1024 * 1024 * 1024) warning = $"the PC's {drive.TrimEnd('\\')} drive will have under 25 GB free";
            }
        }
        catch (ArgumentException) { }
        return new { up = token, have, root = rootId, path = dirRel, warning };
    }

    /// The root that holds the Send to Claude inbox: the WSL home, else Documents.
    async Task<FileRoot> InboxRoot()
    {
        var roots = await Roots();
        return roots.FirstOrDefault(x => x.Id == "wsl-home") ?? roots.FirstOrDefault(x => x.Id == "documents")
               ?? throw new FilesError("no folder to hold the inbox");
    }

    /// One chunk. Runs on the connection's reader, so chunks are stored in the
    /// order they came; every stored chunk is acknowledged with {up, have}.
    void OnChunk(IFilesClient c, byte[] payload)
    {
        if (!FilesWire.TryDecodeChunk(payload, out var h, out var data))
        {
            c.Send(MessageType.FilesProgress, JsonSerializer.SerializeToUtf8Bytes(new { error = "bad chunk" }, Wire));
            return;
        }
        var token = h.TryGetProperty("up", out var u) && u.ValueKind == JsonValueKind.String ? u.GetString() : null;
        long offset = h.TryGetProperty("offset", out var o) && o.ValueKind == JsonValueKind.Number ? o.GetInt64() : -1;
        if (!FilesWire.ValidToken(token) || offset < 0)
        {
            c.Send(MessageType.FilesProgress, JsonSerializer.SerializeToUtf8Bytes(new { up = token, error = "bad chunk" }, Wire));
            return;
        }
        long have; string? err;
        try { (have, err) = _uploads.Append(token!, offset, data.Span); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { have = -1; err = e.Message; }
        c.Send(MessageType.FilesProgress, JsonSerializer.SerializeToUtf8Bytes(new { up = token, have = have < 0 ? (long?)null : have, error = err }, Wire));
    }

    async Task<object?> UploadFinish(IFilesClient c, Req r)
    {
        var token = r.Need("up");
        var meta = _uploads.Load(token) ?? throw new FilesError("no such upload (start it again)");
        var part = meta.PartFile;
        if (!File.Exists(part)) throw new FilesError("the staged file is gone (start it again)");
        long have = new FileInfo(part).Length;
        if (have != meta.Size) throw new FilesError($"only {have} of {meta.Size} bytes arrived");
        var want = r.Str("sha256");
        if (want is not null)
        {
            var got = _uploads.Sha256(token);
            if (!string.Equals(got, want, StringComparison.OrdinalIgnoreCase))
            {
                _uploads.Delete(token);
                throw new FilesError("the file arrived damaged (checksum mismatch); send it again");
            }
        }
        if (meta.Dest == "clipboard")
        {
            bool ok = !_opt.Dry && FilesWin32.ImageToClipboard(part);
            _uploads.Delete(token);
            if (!ok && !_opt.Dry) throw new FilesError("the PC could not read that picture");
            return new { clipboard = true };
        }
        var root = await Root(meta.Root);
        var (dir, derr) = FilePaths.Resolve(root, meta.Dir, mustExist: meta.Dest != "inbox");
        if (derr is not null) throw new FilesError(derr);
        string name;
        bool overwrite = false;
        if (meta.Dest == "inbox")
            name = Inbox.FileName(meta.Name, Now(), n => File.Exists(Path.Combine(dir, n)) || Directory.Exists(Path.Combine(dir, n)));
        else if (r.Bool("overwrite") && File.Exists(Path.Combine(dir, meta.Name)))
        {
            name = meta.Name;
            var rel0 = meta.Dir.Length == 0 ? name : meta.Dir + "/" + name;
            var (existing, eerr) = FilePaths.Resolve(root, rel0);
            if (eerr is not null) throw new FilesError(eerr);
            var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["path"] = rel0, ["root"] = root.Id, ["up"] = token };
            if (!Proof(c, r, FilesWire.OverwriteAction, canon, $"Replace {name} on the PC")) return NoReply.Value;
            overwrite = true;
        }
        else
            name = Inbox.Unique(meta.Name, n => File.Exists(Path.Combine(dir, n)) || Directory.Exists(Path.Combine(dir, n)));
        var rel = meta.Dir.Length == 0 ? name : meta.Dir + "/" + name;
        var (dest, err) = FilePaths.Resolve(root, rel, mustExist: false);
        if (err is not null) throw new FilesError(err);
        if (!_opt.Dry)
        {
            try { File.SetAttributes(part, File.GetAttributes(part) & ~FileAttributes.Hidden); } catch (Exception) { }
            for (int attempt = 0; ; attempt++)
            {
                try { File.Move(part, dest, overwrite); break; }
                catch (IOException) when (!overwrite && File.Exists(dest) && attempt < 20)
                {
                    // Someone made a file with that name meanwhile: keep both.
                    name = Inbox.Unique(meta.Name, n => File.Exists(Path.Combine(dir, n)) || Directory.Exists(Path.Combine(dir, n)));
                    rel = meta.Dir.Length == 0 ? name : meta.Dir + "/" + name;
                    (dest, err) = FilePaths.Resolve(root, rel, mustExist: false);
                    if (err is not null) throw new FilesError(err);
                }
            }
        }
        _uploads.Delete(token);
        Audit(c, r.Id, overwrite ? FilesWire.OverwriteAction : "files.upload", root.Id, rel, "done", null);
        var wsl = FilePaths.WslPathFor(root, dest);
        return new
        {
            root = root.Id, path = rel, name, size = meta.Size, wslPath = wsl, replaced = overwrite ? true : (bool?)null,
            message = meta.Dest == "inbox" && wsl is not null ? Inbox.Message(wsl) : null,
        };
    }

    // ------------------------------------------------------------ housekeeping

    async Task SweepLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try { await Task.Delay(60_000, ct); } catch (OperationCanceledException) { return; }
            List<Download> stale;
            lock (_lock)
            {
                long now = Environment.TickCount64;
                stale = _downloads.Values.Where(d => now - d.LastUsed > IdleDownload.TotalMilliseconds).ToList();
                foreach (var d in stale) _downloads.Remove(d.Id);
            }
            foreach (var d in stale) CloseDownload(d);
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        List<Download> all;
        lock (_lock) { all = _downloads.Values.ToList(); _downloads.Clear(); }
        foreach (var d in all) CloseDownload(d);
    }
}
