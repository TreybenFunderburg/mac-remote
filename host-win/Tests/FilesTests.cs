using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using WinRemote;
using WinRemote.Files;
using WinRemote.Power;

/// Files tab: path validation (no "..", no links out of a root, no key
/// files), inbox naming, the staged upload store (order, resume), and the
/// whole request flow against temp folders with a fake connection: listing,
/// chunked download and upload with resume, Face ID for delete/overwrite,
/// Send to Claude inbox and search.
static class FilesTests
{
    sealed class FakeClient(string who = "test phone") : IFilesClient
    {
        public string Who => who;
        public long QueuedBytes => 0;
        public readonly List<(MessageType type, byte[] payload)> Sent = [];
        public void Send(MessageType type, byte[] payload) { lock (Sent) Sent.Add((type, payload)); }

        public List<JsonElement> Json(MessageType t)
        {
            lock (Sent) return Sent.Where(m => m.type == t).Select(m => JsonDocument.Parse(m.payload).RootElement.Clone()).ToList();
        }

        public int Count(string id) => Json(MessageType.FilesReply).Count(j => j.TryGetProperty("id", out var i) && i.GetString() == id);

        /// The next reply for `id` after `seen` earlier ones.
        public JsonElement? Reply(string id, int seen = 0, int waitMs = 10_000)
        {
            var end = Environment.TickCount64 + waitMs;
            while (Environment.TickCount64 < end)
            {
                var hits = Json(MessageType.FilesReply).Where(j => j.TryGetProperty("id", out var i) && i.GetString() == id).ToList();
                if (hits.Count > seen) return hits[seen];
                Thread.Sleep(20);
            }
            return null;
        }

        public List<(JsonElement header, byte[] data)> Chunks()
        {
            var list = new List<(JsonElement, byte[])>();
            lock (Sent)
                foreach (var (t, p) in Sent.Where(m => m.type == MessageType.FilesData))
                    if (FilesWire.TryDecodeChunk(p, out var h, out var d)) list.Add((h, d.ToArray()));
            return list;
        }
    }

    static byte[] J(object o) => JsonSerializer.SerializeToUtf8Bytes(o);

    public static void Run(Action<string, bool, string?> check)
    {
        void Check(string n, bool ok, string? d = null) => check(n, ok, d);
        var tmp = Path.Combine(Path.GetTempPath(), "cwbr-files-" + Environment.ProcessId);
        Directory.CreateDirectory(tmp);
        try { RunIn(tmp, Check); }
        finally { try { Directory.Delete(tmp, true); } catch { } }
    }

    static void RunIn(string tmp, Action<string, bool, string?> chk)
    {
        void Check(string n, bool ok, string? d = null) => chk(n, ok, d);
        Console.WriteLine("Files: protocol ids 0x78-0x7F match shared/Protocol.swift");
        {
            string? swift = null;
            for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null && swift is null; d = d.Parent)
                if (File.Exists(Path.Combine(d.FullName, "shared", "Protocol.swift"))) swift = Path.Combine(d.FullName, "shared", "Protocol.swift");
            Check("found shared/Protocol.swift", swift is not null);
            if (swift is not null)
            {
                var cases = System.Text.RegularExpressions.Regex.Matches(File.ReadAllText(swift), @"case\s+(\w+)\s*=\s*0x([0-9A-Fa-f]{2})")
                    .ToDictionary(m => m.Groups[1].Value.ToLowerInvariant(), m => Convert.ToByte(m.Groups[2].Value, 16));
                var cs = Enum.GetValues<MessageType>().ToDictionary(v => v.ToString().ToLowerInvariant(), v => (byte)v);
                var files = cs.Where(kv => kv.Value is >= 0x78 and <= 0x7F).ToList();
                Check("C# defines 6 files ids", files.Count == 6);
                foreach (var (name, val) in files)
                    Check($"Swift {name} = 0x{val:X2}", cases.TryGetValue(name, out var sv) && sv == val);
                foreach (var (name, val) in cases.Where(kv => kv.Value is >= 0x78 and <= 0x7F))
                    Check($"C# has Swift's {name}", cs.TryGetValue(name, out var v) && v == val);
            }
        }

        Console.WriteLine("Files: names and relative paths");
        {
            Check("root itself is \"\"", FilePaths.Split("").error is null && FilePaths.Split("").parts.Length == 0);
            Check("a/b/c accepted", FilePaths.Split("a/b/c.txt") is { error: null, parts.Length: 3 });
            foreach (var bad in new[] { "..", "a/../b", "../x", "./a", "/etc/passwd", "a/", "a//b", @"a\b", "C:", "C:/x", "a:b", "CON", "nul.txt", "x.", "x ", "\u0001", "a|b", "a*b" })
                Check($"refused: {bad.Replace("\u0001", "\\u0001")}", FilePaths.Split(bad).error is not null);
            Check("names over 255 refused", FilePaths.CheckName(new string('a', 256)) is not null);
            Check("unicode names allowed", FilePaths.CheckName("Résumé 2026 – final.pdf") is null);
            Check("inside: same folder", FilePaths.IsInside(@"C:\r\Docs", @"C:\r\Docs", false));
            Check("inside: child", FilePaths.IsInside(@"C:\r\Docs", @"C:\r\Docs\a\b", false));
            Check("not inside: sibling with the same prefix", !FilePaths.IsInside(@"C:\r\Docs", @"C:\r\Docs2\a", false));
            Check("not inside: parent", !FilePaths.IsInside(@"C:\r\Docs", @"C:\r", false));
            Check("WSL roots compare case-sensitively", !FilePaths.IsInside(@"\\wsl.localhost\U\home\u", @"\\wsl.localhost\U\home\U\x", true));
            Check("WSL path to UNC", FilePaths.WslToUnc("Ubuntu", "/home/u/proj") == @"\\wsl.localhost\Ubuntu\home\u\proj");
        }

        Console.WriteLine("Files: sign-in keys are never opened");
        {
            foreach (var bad in new[] { ".claude/.credentials.json", ".credentials.json", ".ssh/id_ed25519", ".ssh", ".codex/auth.json", "proj/.env",
                                        "proj/.env.local", "certs/server.key", ".claude-acct2/x", ".config/claude-pool/profiles/a/.credentials.json", ".config/gh/hosts.yml", "proj/tls-private/server.crt", "proj/.secrets/a.txt" })
                Check($"blocked: {bad}", Secrets.Blocked(bad.Split('/')) is not null);
            foreach (var ok in new[] { "proj/README.md", "id_card.png", ".ssh-notes.txt", "keys.txt", "env.md", ".config/other/settings.json", "id_rsa.pub" })
                Check($"allowed: {ok}", Secrets.Blocked(ok.Split('/')) is null);
        }

        // A fake tree: two roots side by side, a junction from one into the other.
        var rootA = Path.Combine(tmp, "rootA");
        var rootB = Path.Combine(tmp, "rootB-outside");
        Directory.CreateDirectory(Path.Combine(rootA, "sub", "deep"));
        Directory.CreateDirectory(rootB);
        File.WriteAllText(Path.Combine(rootB, "secret-outside.txt"), "outside");
        File.WriteAllText(Path.Combine(rootA, "sub", "hello.txt"), "hello");
        File.WriteAllText(Path.Combine(rootA, ".credentials.json"), "{\"token\":\"x\"}");
        bool junction = Junction.Create(Path.Combine(rootA, "jump"), rootB);
        bool symlink = false;
        try { File.CreateSymbolicLink(Path.Combine(rootA, "link.txt"), Path.Combine(rootB, "secret-outside.txt")); symlink = true; }
        catch (Exception) { }
        var A = new FileRoot("a", "A", FilePaths.Canonical(rootA)!, "windows", null);

        Console.WriteLine("Files: resolve against a root (links are not followed)");
        {
            Check("existing file resolves inside", FilePaths.Resolve(A, "sub/hello.txt") is { error: null } r1 && r1.full.EndsWith(@"sub\hello.txt"));
            Check("missing file refused when it must exist", FilePaths.Resolve(A, "sub/nope.txt").error == "not found");
            Check("missing file allowed for a new name", FilePaths.Resolve(A, "sub/new.txt", mustExist: false).error is null);
            Check("missing parent refused even for a new name", FilePaths.Resolve(A, "nope/new.txt", mustExist: false).error is not null);
            Check("a file can't be a folder on the way", FilePaths.Resolve(A, "sub/hello.txt/x", mustExist: false).error is not null);
            Check("dot-dot refused", FilePaths.Resolve(A, "sub/../../rootB-outside/secret-outside.txt").error is not null);
            Check("key file refused", FilePaths.Resolve(A, ".credentials.json").error is { } e1 && e1.Contains("sign-in"));
            Check("made the test junction", junction);
            if (junction)
            {
                Check("junction out of the root refused", FilePaths.Resolve(A, "jump/secret-outside.txt").error == "links are not followed");
                Check("the junction itself refused", FilePaths.Resolve(A, "jump").error == "links are not followed");
            }
            if (symlink) Check("file symlink out of the root refused", FilePaths.Resolve(A, "link.txt").error == "links are not followed");
            else Console.WriteLine("  skip  file symlink (this account can't make symlinks; junctions cover the escape)");
            Check("WSL path of a Windows file is /mnt/<drive>", FilePaths.WslPathFor(A, Path.Combine(A.Path, "sub", "hello.txt")) is { } w && w.StartsWith("/mnt/") && w.EndsWith("/sub/hello.txt"));
        }

        Console.WriteLine("Files: inbox names");
        {
            var at = new DateTime(2026, 12, 23, 14, 15, 2);
            Check("session folder from its name", Inbox.FolderFor("claude mac-remote") == "claude-mac-remote");
            Check("no session: new-session", Inbox.FolderFor(null) == "new-session" && Inbox.FolderFor("!!!") == "new-session");
            Check("time-stamped, spaces and brackets cleaned", Inbox.FileName("My Photo (1).JPG", at, _ => false) == "20261223-141502-My-Photo-1.JPG",
                Inbox.FileName("My Photo (1).JPG", at, _ => false));
            Check("accents folded", Inbox.FileName("Résumé.pdf", at, _ => false) == "20261223-141502-Resume.pdf");
            Check("shell characters dropped", Inbox.FileName("$(rm -rf ~)`x`;.sh", at, _ => false) is { } n1 && n1.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '-' or '_'), Inbox.FileName("$(rm -rf ~)`x`;.sh", at, _ => false));
            Check("no name at all: file", Inbox.FileName("???", at, _ => false) == "20261223-141502-file");
            var taken = new HashSet<string> { "20261223-141502-a.png", "20261223-141502-a-2.png" };
            Check("taken: -3", Inbox.FileName("a.png", at, taken.Contains) == "20261223-141502-a-3.png");
            Check("keep both: name (2)", Inbox.Unique("a.png", n => n == "a.png") == "a (2).png");
            var msg = Inbox.Message("/home/u/cwb-inbox/claude-x/" + Inbox.FileName("Screen Shot!.png", at, _ => false));
            Check("message is one plain line", !msg.Any(char.IsControl) && !msg.TrimStart().StartsWith('!'));
            var send = Catalog.Find("claude.send")!;
            using var p = JsonDocument.Parse(JsonSerializer.Serialize(new { session = "1:2", text = msg, enter = true }));
            Check("message passes claude.send's checks (the safe-send path)", Catalog.Validate(send, p.RootElement).error is null);
        }

        Console.WriteLine("Files: staged uploads (order and resume)");
        {
            var meta = Path.Combine(tmp, "meta");
            var dest = Path.Combine(tmp, "dest");
            Directory.CreateDirectory(dest);
            var store = new UploadStore(meta);
            var tok = new string('a', 32);
            Check("bad token refused", store.Begin("NOPE", "a", "", "x.bin", 10, "folder", dest).error is not null);
            Check("begin: nothing yet", store.Begin(tok, "a", "", "x.bin", 10, "folder", dest) == (0, null));
            Check("chunk 1 stored", store.Append(tok, 0, "hello"u8) == (5, null));
            Check("a repeated chunk is not written twice", store.Append(tok, 0, "hello"u8) is (5, "out of order"));
            Check("a gap is refused", store.Append(tok, 7, "zz"u8) is (5, "out of order"));
            Check("more than the size refused", store.Append(tok, 5, "123456"u8) is (5, { }));
            var again = new UploadStore(meta);   // a new connection, or a restarted host
            Check("resume: begin again answers what is stored", again.Begin(tok, "a", "", "x.bin", 10, "folder", dest) == (5, null));
            Check("resume: continue from there", again.Append(tok, 5, "world"u8) == (10, null));
            Check("sha256 of the staged bytes", again.Sha256(tok) == Convert.ToHexStringLower(SHA256.HashData("helloworld"u8.ToArray())));
            Check("part file sits next to the destination, hidden", File.Exists(Path.Combine(dest, UploadStore.PartPrefix + tok))
                && (File.GetAttributes(Path.Combine(dest, UploadStore.PartPrefix + tok)) & FileAttributes.Hidden) != 0);
            Check("another size restarts from zero", again.Begin(tok, "a", "", "x.bin", 11, "folder", dest) == (0, null));
            again.Delete(tok);
            Check("delete removes part and meta", !File.Exists(Path.Combine(dest, UploadStore.PartPrefix + tok)) && again.Load(tok) is null);
        }

        Console.WriteLine("Files: requests end to end (fake connection, temp roots)");
        {
            var wslDir = Path.Combine(tmp, "wslhome");
            Directory.CreateDirectory(wslDir);
            var W = new FileRoot("wsl-home", "WSL home", FilePaths.Canonical(wslDir)!, "wsl", "/home/u");
            var pairKey = Enumerable.Range(1, 32).Select(i => (byte)i).ToArray();
            var ck = ConfirmProof.DeriveKey(pairKey);
            var auditDir = Path.Combine(tmp, "audit");
            var recycled = new List<string>();
            using var fs = new FilesService(() => Task.FromResult<IReadOnlyList<FileRoot>>([A, W]), pairKey,
                new FilesService.Options(Path.Combine(tmp, "meta2"), Path.Combine(tmp, "ftemp")), _ => { }, new AuditLog(auditDir))
            {
                Recycle = p => recycled.Add(p),
                Now = () => new DateTime(2026, 12, 23, 14, 15, 2),
                CaptureScreen = p => { File.WriteAllBytes(p, Enumerable.Repeat((byte)7, 3000).ToArray()); return (1920, 1080); },
            };
            var c = new FakeClient();
            JsonElement Ask(string id, object body)
            {
                var d = JsonSerializer.SerializeToElement(body).EnumerateObject().ToDictionary(p => p.Name, p => (object?)p.Value);
                d["id"] = id;
                int seen = c.Count(id);
                fs.Handle(c, MessageType.FilesRequest, J(d));
                return c.Reply(id, seen) ?? default;
            }
            bool Ok(JsonElement r) => r.ValueKind == JsonValueKind.Object && r.GetProperty("ok").GetBoolean();
            string Err(JsonElement r) => r.ValueKind == JsonValueKind.Object && r.TryGetProperty("error", out var e) ? e.GetString() ?? "" : "(no reply)";

            var roots = Ask("r1", new { op = "roots" });
            Check("roots listed with kind and WSL path", Ok(roots) && roots.GetProperty("result").GetProperty("roots").GetArrayLength() == 2
                && roots.GetProperty("result").GetProperty("roots")[1].GetProperty("wslPath").GetString() == "/home/u");

            var list = Ask("l1", new { op = "list", root = "a", path = "" });
            var names = Ok(list) ? list.GetProperty("result").GetProperty("entries").EnumerateArray().ToDictionary(e => e.GetProperty("name").GetString()!, e => e) : [];
            Check("list: entries", names.ContainsKey("sub") && names["sub"].GetProperty("dir").GetBoolean(), Err(list));
            Check("list: key file shown locked", names.TryGetValue(".credentials.json", out var cred) && cred.GetProperty("locked").GetBoolean());
            if (junction) Check("list: junction marked as a link", names.TryGetValue("jump", out var j) && j.GetProperty("link").GetBoolean());
            foreach (var (bad, i) in new[] { "../rootB-outside", "/Windows", "sub/../..", @"C:\Windows" }.Select((b, i) => (b, i)))
                Check($"list refused: {bad}", !Ok(Ask($"lb{i}", new { op = "list", root = "a", path = bad })));
            if (junction) Check("list refused through a junction", Err(Ask("lj", new { op = "list", root = "a", path = "jump" })) == "links are not followed");
            Check("unknown root refused", !Ok(Ask("lr", new { op = "list", root = "C:", path = "" })));
            Check("unknown op refused", Err(Ask("u1", new { op = "exec", cmd = "calc" })) == "unknown op");
            fs.Handle(c, MessageType.FilesRequest, "not json"u8.ToArray());
            Thread.Sleep(100);
            Check("bad JSON answered, connection kept", c.Json(MessageType.FilesReply).Any(j => j.TryGetProperty("error", out var e) && e.GetString() == "bad request"));

            Check("mkdir", Ok(Ask("m1", new { op = "mkdir", root = "a", path = "sub", name = "made" })) && Directory.Exists(Path.Combine(rootA, "sub", "made")));
            Check("mkdir: bad name refused", !Ok(Ask("m2", new { op = "mkdir", root = "a", path = "sub", name = ".." })));
            Check("rename", Ok(Ask("n1", new { op = "rename", root = "a", path = "sub/made", name = "renamed" })) && Directory.Exists(Path.Combine(rootA, "sub", "renamed")));
            Check("rename onto an existing name refused", !Ok(Ask("n2", new { op = "rename", root = "a", path = "sub/renamed", name = "hello.txt" })));
            Check("rename to a key-file name refused", !Ok(Ask("n3", new { op = "rename", root = "a", path = "sub/renamed", name = ".env" })));

            // Download: 2.5 MiB in 512 KiB pieces, then a resume from the middle.
            var big = new byte[2 * 1024 * 1024 + 512 * 1024 + 123];
            new Random(5).NextBytes(big);
            File.WriteAllBytes(Path.Combine(rootA, "sub", "big.bin"), big);
            var dl = Ask("d1", new { op = "download", root = "a", path = "sub/big.bin" });
            var dlId = Ok(dl) ? dl.GetProperty("result").GetProperty("dl").GetString()! : "";
            Check("download opens with size", Ok(dl) && dl.GetProperty("result").GetProperty("size").GetInt64() == big.Length, Err(dl));
            var got = new MemoryStream();
            long off = 0;
            bool eof = false;
            int reads = 0;
            while (!eof && reads < 20)
            {
                int before = c.Chunks().Count;
                fs.Handle(c, MessageType.FilesRead, J(new { dl = dlId, offset = off, length = 512 * 1024 }));
                var (h, data) = c.Chunks()[before];
                Check($"piece {reads} at its offset", h.GetProperty("offset").GetInt64() == off);
                got.Write(data);
                off += data.Length;
                eof = h.GetProperty("eof").GetBoolean();
                reads++;
            }
            Check("download: every byte, in 6 pieces", got.ToArray().AsSpan().SequenceEqual(big) && reads == 6, $"{got.Length} bytes in {reads}");
            int n0 = c.Chunks().Count;
            fs.Handle(c, MessageType.FilesRead, J(new { dl = dlId, offset = 1024 * 1024, length = 4 * 1024 * 1024 }));
            var resumed = c.Chunks()[n0];
            Check("resume: a read from the middle gets those bytes, at most 1 MiB", resumed.data.Length == 1024 * 1024
                && resumed.data.AsSpan().SequenceEqual(big.AsSpan(1024 * 1024, 1024 * 1024)));
            var other = new FakeClient("another phone");
            fs.Handle(other, MessageType.FilesRead, J(new { dl = dlId, offset = 0, length = 10 }));
            Check("another connection can't read this download", other.Chunks().Single().header.TryGetProperty("error", out _));
            Check("key file can't be downloaded", !Ok(Ask("d2", new { op = "download", root = "a", path = ".credentials.json" })));
            Check("close", Ok(Ask("d3", new { op = "close", dl = dlId })));

            // Upload with a dropped connection in the middle.
            var payload = new byte[1536 * 1024 + 77];
            new Random(9).NextBytes(payload);
            var tok = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));
            var ub = Ask("u2", new { op = "uploadBegin", root = "a", path = "sub", name = "hello.txt", size = payload.Length, up = tok });
            Check("uploadBegin: nothing stored yet", Ok(ub) && ub.GetProperty("result").GetProperty("have").GetInt64() == 0, Err(ub));
            JsonElement Chunk(FakeClient who, long at, int len)
            {
                int before = who.Json(MessageType.FilesProgress).Count;
                fs.Handle(who, MessageType.FilesUpload, FilesWire.EncodeChunk(new { up = tok, offset = at }, payload.AsSpan((int)at, len)));
                return who.Json(MessageType.FilesProgress)[before];
            }
            Check("chunk 1 acknowledged", Chunk(c, 0, 512 * 1024).GetProperty("have").GetInt64() == 512 * 1024);
            fs.Detach(c);   // the phone went to the background
            var c2 = new FakeClient();
            fs.Handle(c2, MessageType.FilesRequest, J(new { id = "u3", op = "uploadBegin", root = "a", path = "sub", name = "hello.txt", size = payload.Length, up = tok }));
            var ub2 = c2.Reply("u3")!.Value;
            Check("resume: begin again on a new connection says 512 KiB are there", ub2.GetProperty("result").GetProperty("have").GetInt64() == 512 * 1024);
            Check("a chunk from the wrong place is not stored", Chunk(c2, 0, 1024) is var wrongAt && wrongAt.GetProperty("have").GetInt64() == 512 * 1024 && wrongAt.GetProperty("error").GetString() == "out of order");
            Chunk(c2, 512 * 1024, 512 * 1024);
            Check("last chunk completes it", Chunk(c2, 1024 * 1024, payload.Length - 1024 * 1024).GetProperty("have").GetInt64() == payload.Length);
            c = c2;
            var sha = Convert.ToHexStringLower(SHA256.HashData(payload));
            var bad1 = Ask("u4", new { op = "uploadFinish", up = tok, sha256 = new string('0', 64) });
            Check("a wrong checksum is refused and the upload dropped", !Ok(bad1) && Err(bad1).Contains("checksum"));
            // Again, all of it.
            Ask("u5", new { op = "uploadBegin", root = "a", path = "sub", name = "hello.txt", size = payload.Length, up = tok });
            for (long at = 0; at < payload.Length; at += 512 * 1024) Chunk(c, at, (int)Math.Min(512 * 1024, payload.Length - at));
            var fin = Ask("u6", new { op = "uploadFinish", up = tok, sha256 = sha });
            Check("finish: the name was taken, so keep both", Ok(fin) && fin.GetProperty("result").GetProperty("name").GetString() == "hello (2).txt", Err(fin));
            Check("finish: bytes in place, the original untouched", File.ReadAllBytes(Path.Combine(rootA, "sub", "hello (2).txt")).AsSpan().SequenceEqual(payload)
                && File.ReadAllText(Path.Combine(rootA, "sub", "hello.txt")) == "hello");
            Check("no part files left", !Directory.EnumerateFiles(Path.Combine(rootA, "sub"), UploadStore.PartPrefix + "*", new EnumerationOptions { AttributesToSkip = 0 }).Any());

            // Overwrite needs Face ID.
            var tok2 = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));
            Ask("o1", new { op = "uploadBegin", root = "a", path = "sub", name = "hello.txt", size = 3, up = tok2 });
            fs.Handle(c, MessageType.FilesUpload, FilesWire.EncodeChunk(new { up = tok2, offset = 0 }, "new"u8));
            var need = Ask("o2", new { op = "uploadFinish", up = tok2, overwrite = true });
            Check("overwrite: asks for Face ID first", need.TryGetProperty("needsConfirm", out var nc) && nc.GetBoolean()
                && need.GetProperty("action").GetString() == FilesWire.OverwriteAction && File.ReadAllText(Path.Combine(rootA, "sub", "hello.txt")) == "hello");
            var nonce = need.GetProperty("nonce").GetString()!;
            var canon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["path"] = "sub/hello.txt", ["root"] = "a", ["up"] = tok2 };
            var wrong = ConfirmProof.Compute(ck, Convert.FromHexString(nonce), "o2", FilesWire.DeleteAction, canon);
            var refused = Ask("o2", new { op = "uploadFinish", up = tok2, overwrite = true, nonce, proof = Convert.ToHexStringLower(wrong) });
            Check("overwrite: a proof for another action is refused", !Ok(refused) && Err(refused).Contains("refused") && File.ReadAllText(Path.Combine(rootA, "sub", "hello.txt")) == "hello");
            var need2 = Ask("o3", new { op = "uploadFinish", up = tok2, overwrite = true });
            var nonce2 = need2.GetProperty("nonce").GetString()!;
            var good = ConfirmProof.Compute(ck, Convert.FromHexString(nonce2), "o3", FilesWire.OverwriteAction, canon);
            var done = Ask("o3", new { op = "uploadFinish", up = tok2, overwrite = true, nonce = nonce2, proof = Convert.ToHexStringLower(good) });
            Check("overwrite: with the proof it replaces the file", Ok(done) && done.GetProperty("result").GetProperty("replaced").GetBoolean()
                && File.ReadAllText(Path.Combine(rootA, "sub", "hello.txt")) == "new", Err(done));

            // Delete needs Face ID, and goes to the Recycle Bin hook.
            var del = Ask("x1", new { op = "delete", root = "a", path = "sub/hello (2).txt" });
            Check("delete: asks for Face ID first, nothing moved", del.TryGetProperty("needsConfirm", out var dn) && dn.GetBoolean() && recycled.Count == 0);
            var dnonce = del.GetProperty("nonce").GetString()!;
            var dcanon = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["path"] = "sub/hello (2).txt", ["root"] = "a" };
            var stale = Ask("x1", new { op = "delete", root = "a", path = "sub/hello (2).txt", nonce = dnonce, proof = new string('0', 64) });
            Check("delete: a bad proof is refused", !Ok(stale) && recycled.Count == 0);
            var del2 = Ask("x2", new { op = "delete", root = "a", path = "sub/hello (2).txt" });
            var dn2 = del2.GetProperty("nonce").GetString()!;
            var otherPath = new SortedDictionary<string, string>(StringComparer.Ordinal) { ["path"] = "sub/hello.txt", ["root"] = "a" };
            var swapped = Ask("x2", new { op = "delete", root = "a", path = "sub/hello (2).txt", nonce = dn2,
                proof = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(dn2), "x2", FilesWire.DeleteAction, otherPath)) });
            Check("delete: a proof for another file is refused", !Ok(swapped) && recycled.Count == 0);
            var del3 = Ask("x3", new { op = "delete", root = "a", path = "sub/hello (2).txt" });
            var dn3 = del3.GetProperty("nonce").GetString()!;
            var okDel = Ask("x3", new { op = "delete", root = "a", path = "sub/hello (2).txt", nonce = dn3,
                proof = Convert.ToHexStringLower(ConfirmProof.Compute(ck, Convert.FromHexString(dn3), "x3", FilesWire.DeleteAction, dcanon)) });
            Check("delete: with the proof it goes to the Recycle Bin", Ok(okDel) && recycled.Count == 1 && recycled[0].EndsWith(@"sub\hello (2).txt"), Err(okDel));
            Check("delete: a top folder can't be deleted", !Ok(Ask("x4", new { op = "delete", root = "a", path = "" })));
            var audit = File.ReadAllText(Directory.GetFiles(auditDir).Single());
            Check("audit: delete, overwrite and refusals written", audit.Contains("files.delete") && audit.Contains("files.overwrite") && audit.Contains("refused"));

            // Send to Claude: the inbox.
            var tok3 = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));
            var ib = Ask("i1", new { op = "uploadBegin", dest = "inbox", session = "claude mac-remote", name = "Screen Shot 2026.png", size = 4, up = tok3 });
            Check("inbox: lands in the session's folder", Ok(ib) && ib.GetProperty("result").GetProperty("path").GetString() == "cwb-inbox/claude-mac-remote", Err(ib));
            fs.Handle(c, MessageType.FilesUpload, FilesWire.EncodeChunk(new { up = tok3, offset = 0 }, new byte[] { 0x89, 0x50, 0x4E, 0x47 }));
            var ifin = Ask("i2", new { op = "uploadFinish", up = tok3 });
            var wsl = Ok(ifin) ? ifin.GetProperty("result").GetProperty("wslPath").GetString() : null;
            Check("inbox: WSL path to type", wsl == "/home/u/cwb-inbox/claude-mac-remote/20261223-141502-Screen-Shot-2026.png", wsl ?? Err(ifin));
            Check("inbox: the message to type", Ok(ifin) && ifin.GetProperty("result").GetProperty("message").GetString() == "Look at this file: " + wsl);
            Check("inbox: file on disk", File.Exists(Path.Combine(wslDir, "cwb-inbox", "claude-mac-remote", "20261223-141502-Screen-Shot-2026.png")));

            var loc = Ask("w1", new { op = "locate", root = "wsl-home", path = "cwb-inbox/claude-mac-remote/20261223-141502-Screen-Shot-2026.png" });
            Check("locate: the message for a file already on the PC", Ok(loc) && loc.GetProperty("result").GetProperty("message").GetString() == "Look at this file: " + wsl, Err(loc));
            if (junction) Check("locate: refuses through a junction", !Ok(Ask("w2", new { op = "locate", root = "a", path = "jump/secret-outside.txt" })));

            // Search streams matches.
            File.WriteAllText(Path.Combine(rootA, "sub", "deep", "needle-one.txt"), "1");
            File.WriteAllText(Path.Combine(rootA, "sub", "Needle-two.md"), "2");
            Directory.CreateDirectory(Path.Combine(rootA, "node_modules"));
            File.WriteAllText(Path.Combine(rootA, "node_modules", "needle-skip.js"), "3");
            var sr = Ask("s1", new { op = "search", root = "a", path = "", query = "needle" });
            var found = c.Json(MessageType.FilesProgress).Where(p => p.TryGetProperty("id", out var i) && i.GetString() == "s1")
                .SelectMany(p => p.GetProperty("items").EnumerateArray()).Select(e => e.GetProperty("path").GetString()).ToHashSet();
            Check("search: case-insensitive, nested, node_modules skipped", Ok(sr) && sr.GetProperty("result").GetProperty("count").GetInt32() == 2
                && found.SetEquals(["sub/deep/needle-one.txt", "sub/Needle-two.md"]), string.Join(", ", found));
            if (junction)
            {
                File.WriteAllText(Path.Combine(rootB, "needle-outside.txt"), "x");
                var sj = Ask("s2", new { op = "search", root = "a", path = "", query = "outside" });
                Check("search: never walks through a junction", Ok(sj) && sj.GetProperty("result").GetProperty("count").GetInt32() == 0);
            }

            // Screenshot: a temp download, deleted when closed.
            var shot = Ask("p1", new { op = "screenshot" });
            Check("screenshot: a download of the PNG", Ok(shot) && shot.GetProperty("result").GetProperty("size").GetInt64() == 3000
                && shot.GetProperty("result").GetProperty("width").GetInt32() == 1920, Err(shot));
            Check("screenshot: temp file removed on close", Ok(Ask("p2", new { op = "close", dl = shot.GetProperty("result").GetProperty("dl").GetString() }))
                && !Directory.EnumerateFiles(Path.Combine(tmp, "ftemp")).Any());
        }
    }
}

/// Makes a directory junction with DeviceIoControl (no cmd.exe, no window).
static class Junction
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf, int inSize, IntPtr outBuf, int outSize, out int returned, IntPtr overlapped);

    public static bool Create(string link, string target)
    {
        try
        {
            Directory.CreateDirectory(link);
            var sub = Encoding.Unicode.GetBytes(@"\??\" + Path.GetFullPath(target));
            var print = Encoding.Unicode.GetBytes(Path.GetFullPath(target));
            // MOUNT_POINT_REPARSE_BUFFER: offsets, then both names each NUL-terminated.
            int pathLen = sub.Length + 2 + print.Length + 2;
            var buf = new byte[8 + 8 + pathLen];
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(0), 0xA0000003);          // IO_REPARSE_TAG_MOUNT_POINT
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(4), (ushort)(8 + pathLen)); // ReparseDataLength
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(8), 0);                      // SubstituteNameOffset
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(10), (ushort)sub.Length);
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(12), (ushort)(sub.Length + 2));
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(14), (ushort)print.Length);
            sub.CopyTo(buf, 16);
            print.CopyTo(buf, 16 + sub.Length + 2);
            const uint GENERIC_WRITE = 0x40000000, OPEN_EXISTING = 3, BACKUP = 0x02000000, OPEN_REPARSE = 0x00200000;
            using var h = CreateFileW(link, GENERIC_WRITE, 0, IntPtr.Zero, OPEN_EXISTING, BACKUP | OPEN_REPARSE, IntPtr.Zero);
            if (h.IsInvalid) return false;
            const uint FSCTL_SET_REPARSE_POINT = 0x000900A4;
            return DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, buf, buf.Length, IntPtr.Zero, 0, out _, IntPtr.Zero)
                   && Directory.Exists(Path.Combine(link));
        }
        catch (Exception) { return false; }
    }
}
