#if AWAY_LINUX
using SvcUpdater = WinRemoteSvc.Updater;
#else
extern alias svc;
using SvcUpdater = svc::WinRemoteSvc.Updater;
#endif
using System.IO;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using WinRemote;
using WinRemote.Away;
using WinRemote.Power;

/// Away-ready (README-away.md): service ops, Windows Update pause values,
/// power parsing, the signed update manifest, the updater (fake clock and
/// health probe, temp folders), the APNs client (fake endpoint and clock),
/// the alert center (quiet hours, kinds, repeats, dead tokens), the inbox,
/// the health monitor, Claude prompt classification and the checklist.
static class AwayTests
{
    sealed class FakeApns : HttpMessageHandler
    {
        public readonly List<(HttpRequestMessage req, string body)> Seen = [];
        public Func<HttpRequestMessage, (HttpStatusCode, string)> Answer = _ => (HttpStatusCode.OK, "");
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(ct);
            lock (Seen) Seen.Add((request, body));
            var (code, text) = Answer(request);
            return new HttpResponseMessage(code) { Content = new StringContent(text) };
        }
    }

    sealed class FakeSender : AlertCenter.ISender
    {
        public readonly List<(PushDevice d, PushMessage m)> Sent = [];
        public Func<PushDevice, ApnsClient.Result> Answer = _ => new ApnsClient.Result(200, null, false);
        public Task<ApnsClient.Result> SendAsync(ApnsKey key, PushDevice d, PushMessage m, CancellationToken ct)
        {
            lock (Sent) Sent.Add((d, m));
            return Task.FromResult(Answer(d));
        }
    }

    static string TempDir()
    {
        var d = Path.Combine(Path.GetTempPath(), "cwbr-away-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(d);
        return d;
    }

    static string Tok(char c) => new string(c, 64);

    static PushDevice Dev(char c, string env = "production") => new(Tok(c), env, "com.example.remote", "ABCDE12345", "iPhone", 1);

    static JsonElement J(string json) => JsonDocument.Parse(json).RootElement.Clone();

    public static void Run(Action<string, bool, string?> check)
    {
        void Check(string n, bool ok, string? d = null) => check(n, ok, d);

        Console.WriteLine("Away: service ops validation");
        {
            string? V(string json, out string op, out int days) => AwayOps.Validate((JsonObject)JsonNode.Parse(json)!, out op, out days);
            Check("status accepted", V("""{"op":"status"}""", out var op, out _) is null && op == "status");
            Check("wu.pause 35 accepted", V("""{"op":"wu.pause","days":35}""", out _, out var d) is null && d == 35);
            Check("wu.pause 36 refused", V("""{"op":"wu.pause","days":36}""", out _, out _) is not null);
            Check("wu.pause 0 refused", V("""{"op":"wu.pause","days":0}""", out _, out _) is not null);
            Check("wu.pause needs days", V("""{"op":"wu.pause"}""", out _, out _) is not null);
            Check("days only for wu.pause", V("""{"op":"power.apply","days":3}""", out _, out _) is not null);
            Check("unknown op refused", V("""{"op":"shell"}""", out _, out _) is not null);
            Check("extra field refused", V("""{"op":"status","path":"C:\\x"}""", out _, out _) is not null);
            Check("ops pipe denies network logons and is SYSTEM-owned", AwayOps.OpsPipeSddl.StartsWith("O:SY") && AwayOps.OpsPipeSddl.Contains("(D;;GA;;;NU)"));
        }

        Console.WriteLine("Away: Windows Update pause values");
        {
            var now = new DateTime(2026, 12, 23, 18, 0, 0, DateTimeKind.Utc);
            var v = AwayOps.PauseValues(now, 35);
            Check("expiry is 35 days later, ISO Z", v["PauseUpdatesExpiryTime"] == "2027-01-27T18:00:00Z", v["PauseUpdatesExpiryTime"]);
            Check("feature and quality pauses match", v["PauseFeatureUpdatesEndTime"] == v["PauseUpdatesExpiryTime"] && v["PauseQualityUpdatesEndTime"] == v["PauseUpdatesExpiryTime"]);
            Check("start is now", v["PauseUpdatesStartTime"] == "2026-12-23T18:00:00Z");
            bool threw = false;
            try { AwayOps.PauseValues(now, 36); } catch (ArgumentOutOfRangeException) { threw = true; }
            Check("more than 35 days refused", threw);
        }

        Console.WriteLine("Away: power settings");
        {
            Check("powercfg AC index parsed", AwayOps.ParseAcIndex("  Current AC Power Setting Index: 0x0000012c\r\n  Current DC Power Setting Index: 0x00000000") == 300);
            Check("no index = null", AwayOps.ParseAcIndex("nothing here") is null);
            var good = new AwayOps.PowerState(0, 0, false, 1, true, true);
            Check("good settings: no problems", AwayOps.PowerProblems(good).Count == 0 && AwayOps.WolProblems(good).Count == 0);
            var bad = new AwayOps.PowerState(1800, 3600, true, 0, false, false);
            Check("sleep, hibernate, wake timers all named", AwayOps.PowerProblems(bad).Count == 4, string.Join("|", AwayOps.PowerProblems(bad)));
            Check("Wake-on-LAN problems named", AwayOps.WolProblems(bad).Count == 2);
            Check("hibernate off and fast startup off are in the fix", AwayOps.PowerCommands.Any(c => c.SequenceEqual(new[] { "/hibernate", "off" })));
        }

        Console.WriteLine("Away: update manifest");
        using var signKey = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        string pubPem = signKey.ExportSubjectPublicKeyInfoPem();
        {
            var root = TempDir();
            File.WriteAllText(Path.Combine(root, "WinRemoteHost.exe"), "host v2");
            Directory.CreateDirectory(Path.Combine(root, "runtimes"));
            File.WriteAllText(Path.Combine(root, "runtimes", "x.dll"), "dll");
            var bytes = UpdateManifest.Build(root, "2.0.1", DateTime.UtcNow);
            var sig = UpdateManifest.Sign(bytes, signKey);
            Check("signature verifies", UpdateManifest.VerifySignature(bytes, sig, pubPem));
            var tampered = (byte[])bytes.Clone(); tampered[^5] ^= 1;
            Check("changed manifest refused", !UpdateManifest.VerifySignature(tampered, sig, pubPem));
            using var other = ECDsa.Create(ECCurve.NamedCurves.nistP256);
            Check("other key refused", !UpdateManifest.VerifySignature(bytes, sig, other.ExportSubjectPublicKeyInfoPem()));
            Check("garbage signature refused", !UpdateManifest.VerifySignature(bytes, "not base64!", pubPem));
            var m = UpdateManifest.Parse(bytes, out var err);
            Check("manifest parses", m is not null && m.Version == "2.0.1" && m.Files.Count == 2, err);
            Check("files match", m!.CheckFiles(root) is null);
            File.WriteAllText(Path.Combine(root, "runtimes", "x.dll"), "DLL");
            Check("changed file found", m.CheckFiles(root) is { } e1 && e1.Contains("hash"), m.CheckFiles(root));
            File.WriteAllText(Path.Combine(root, "runtimes", "x.dll"), "dll");
            File.WriteAllText(Path.Combine(root, "extra.dll"), "x");
            Check("unlisted file found", m.CheckFiles(root) is { } e2 && e2.Contains("unlisted"));
            foreach (var p in new[] { "../x.dll", "C:/x.dll", "a/../../b", "x.dll:stream", "/abs.dll", "CON.dll", "a/b/c/d/e.dll", "x.dll.", "sp ace.dll" })
                Check($"unsafe path refused: {p}", !UpdateManifest.SafeRelativePath(p));
            Check("plain nested path ok", UpdateManifest.SafeRelativePath("runtimes/win-x64/native/x.dll"));
            Check("manifest without the host exe refused",
                UpdateManifest.Parse("""{"v":1,"version":"1","files":[{"path":"a.dll","sha256":"00000000000000000000000000000000000000000000000000000000000000aa","size":1}]}"""u8.ToArray(), out _) is null);
            Check("wrong field types refused, no exception", UpdateManifest.Parse("""{"v":"one","version":1,"files":"x"}"""u8.ToArray(), out _) is null);
            try { Directory.Delete(root, true); } catch { }
        }

        Console.WriteLine("Away: updater (fake clock, fake health probe)");
        {
            var root = TempDir();
            var p = new SvcUpdater.Paths(Path.Combine(root, "staging"), Path.Combine(root, "work"), Path.Combine(root, "backup"),
                Path.Combine(root, "app"), Path.Combine(root, "secure"), Path.Combine(root, "pub.pem"), Path.Combine(root, "status.json"));
            Directory.CreateDirectory(p.AppDir);
            Directory.CreateDirectory(p.SecureDir);
            File.WriteAllText(Path.Combine(p.AppDir, "WinRemoteHost.exe"), "host v1");
            File.WriteAllText(Path.Combine(p.AppDir, "WinRemoteTray.exe"), "tray v1");
            File.WriteAllText(Path.Combine(p.SecureDir, "WinRemoteHost.exe"), "host v1");
            File.WriteAllText(p.PublicKeyPath, pubPem);
            var now = new DateTime(2026, 12, 23, 12, 0, 0, DateTimeKind.Utc);
            bool healthy = true;
            var events = new List<string>();
            var hooks = new SvcUpdater.Hooks(
                StopHost: () => events.Add("stop"),
                StartHost: () => events.Add("start"),
                HostAccepts: () => healthy,
                RestartHelper: () => events.Add("helper"),
                AsUser: a => { events.Add("asUser"); a(); },
                Now: () => now,
                Delay: t => { now += t; return Task.CompletedTask; });
            var up = new SvcUpdater(p, hooks, _ => { });

            void Stage(string version, string hostText, bool goodSig = true)
            {
                var files = Path.Combine(p.Staging, "files");
                if (Directory.Exists(p.Staging)) Directory.Delete(p.Staging, true);
                Directory.CreateDirectory(files);
                File.WriteAllText(Path.Combine(files, "WinRemoteHost.exe"), hostText);
                File.WriteAllText(Path.Combine(files, "WinRemoteTray.exe"), "tray " + version);
                var mb = UpdateManifest.Build(files, version, now);
                File.WriteAllBytes(Path.Combine(p.Staging, "manifest.json"), mb);
                using var k2 = ECDsa.Create(ECCurve.NamedCurves.nistP256);
                File.WriteAllText(Path.Combine(p.Staging, "manifest.sig"), UpdateManifest.Sign(mb, goodSig ? signKey : k2));
            }
            string Read(string path) => File.ReadAllText(path);

            Check("nothing staged: quiet poll", up.CheckAndApply(false).Result is null);
            Stage("2", "host v2", goodSig: false);
            var r0 = up.CheckAndApply(true).Result;
            Check("bad signature refused", r0?.State == "refused" && r0.Detail.Contains("signature"), r0?.Detail);
            Check("nothing touched after a refusal", Read(Path.Combine(p.AppDir, "WinRemoteHost.exe")) == "host v1" && !events.Contains("stop"));

            Stage("2", "host v2");
            File.AppendAllText(Path.Combine(p.Staging, "files", "WinRemoteHost.exe"), " tampered");
            var r1 = up.CheckAndApply(true).Result;
            Check("tampered file refused", r1?.State == "refused" && r1.Detail.Contains("WinRemoteHost.exe"), r1?.Detail);

            Stage("2", "host v2");
            events.Clear();
            var start = now;
            var r2 = up.CheckAndApply(false).Result;
            Check("good update applied", r2?.State == "applied" && r2.Version == "2", r2?.Detail);
            Check("app folder has the new host (as the user)", Read(Path.Combine(p.AppDir, "WinRemoteHost.exe")) == "host v2" && events.Contains("asUser"));
            Check("secure folder has it too, without the tray", Read(Path.Combine(p.SecureDir, "WinRemoteHost.exe")) == "host v2" && !File.Exists(Path.Combine(p.SecureDir, "WinRemoteTray.exe")));
            Check("stop, helper, start in that order", string.Join(",", events.Where(e => e != "asUser")) == "stop,helper,start", string.Join(",", events));
            Check("healthy on the first probe (2 s)", now - start == TimeSpan.FromSeconds(2), (now - start).ToString());
            var st = JsonNode.Parse(Read(p.StatusPath))!;
            Check("status: installed 2, last applied", st["installed"]?.GetValue<string>() == "2" && st["last"]?["result"]?.GetValue<string>() == "applied");
            Check("same build again: quiet", up.CheckAndApply(false).Result is null);
            Check("same build on request: already installed", up.CheckAndApply(true).Result is { State: "none" } rn && rn.Detail.Contains("already"));

            Stage("3", "host v3 broken");
            healthy = false;
            events.Clear();
            start = now;
            var r3 = up.CheckAndApply(false).Result;
            Check("host never answers: rolled back", r3?.State == "rolledBack", r3?.Detail);
            Check("waited the full 60 s before rolling back", now - start >= TimeSpan.FromSeconds(60) && now - start < TimeSpan.FromSeconds(140), (now - start).ToString());
            Check("old host back in the app folder", Read(Path.Combine(p.AppDir, "WinRemoteHost.exe")) == "host v2");
            Check("old host back in the secure folder", Read(Path.Combine(p.SecureDir, "WinRemoteHost.exe")) == "host v2");
            Check("stopped and started twice", events.Count(e => e == "stop") == 2 && events.Count(e => e == "start") == 2, string.Join(",", events));
            st = JsonNode.Parse(Read(p.StatusPath))!;
            Check("status keeps installed 2 and says rolledBack", st["installed"]?.GetValue<string>() == "2" && st["last"]?["result"]?.GetValue<string>() == "rolledBack");
            Check("a rolled-back build is not retried every 30 s", up.CheckAndApply(false).Result is null);
            Check("status shows the staged version", up.Status()["staged"]?.GetValue<string>() == "3");
            try { Directory.Delete(root, true); } catch { }
        }

        Console.WriteLine("Away: staging tool (key, sign, stage)");
        {
            var root = TempDir();
            string keys = Path.Combine(root, "keys"), staging = Path.Combine(root, "staging"), pub = Path.Combine(root, "publish");
            Directory.CreateDirectory(staging);
            Directory.CreateDirectory(Path.Combine(pub, "runtimes"));
            File.WriteAllText(Path.Combine(pub, "WinRemoteHost.exe"), "host v5");
            File.WriteAllText(Path.Combine(pub, "WinRemoteHost.pdb"), "symbols");
            File.WriteAllText(Path.Combine(pub, "runtimes", "a.dll"), "a");
            var log = new List<string>();
            Check("stage without a key refused", UpdateStaging.Stage(pub, "5", keys, staging, log.Add) == 66);
            Check("key made", UpdateStaging.KeyGen(keys, log.Add) == 0 && File.Exists(Path.Combine(keys, "update-key.pem")));
            var pubPem1 = File.ReadAllText(Path.Combine(keys, "update-pub.pem"));
            UpdateStaging.KeyGen(keys, log.Add);
            Check("second keygen keeps the key", File.ReadAllText(Path.Combine(keys, "update-pub.pem")) == pubPem1);
            File.WriteAllText(Path.Combine(staging, "manifest.sig"), "old");
            Directory.CreateDirectory(Path.Combine(staging, "files"));
            File.WriteAllText(Path.Combine(staging, "files", "stale.dll"), "old");
            Check("staged", UpdateStaging.Stage(pub, "5", keys, staging, log.Add) == 0, string.Join(" | ", log));
            var mb = File.ReadAllBytes(Path.Combine(staging, "manifest.json"));
            Check("staged signature verifies with the public key", UpdateManifest.VerifySignature(mb, File.ReadAllText(Path.Combine(staging, "manifest.sig")), pubPem1));
            var sm = UpdateManifest.Parse(mb, out _);
            Check("staged files match, old files gone, no .pdb", sm is not null && sm.Version == "5" && sm.CheckFiles(Path.Combine(staging, "files")) is null
                && !File.Exists(Path.Combine(staging, "files", "stale.dll")) && !sm.Files.Any(f => f.Path.EndsWith(".pdb")));
            try { Directory.Delete(root, true); } catch { }
        }

        Console.WriteLine("Away: APNs client (fake endpoint, fake clock)");
        using var apnsEc = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        using var apnsKey = ApnsKey.FromPem("KEY1234567", apnsEc.ExportPkcs8PrivateKeyPem());
        {
            var fake = new FakeApns();
            var now = new DateTimeOffset(2026, 12, 23, 12, 0, 0, TimeSpan.Zero);
            using var c = new ApnsClient(fake, () => now);
            var msg = new PushMessage("Claude needs you", "web", "Bash: ls", "cwbr.claude", "claude", "time-sensitive", true, "claude.1:2",
                new JsonObject { ["session"] = "1:2", ["statusAt"] = 42 });
            var r = c.SendAsync(apnsKey, Dev('a'), msg).Result;
            var (req, body) = fake.Seen[0];
            Check("200 ok", r.Status == 200 && !r.DropToken);
            Check("production host and device path", req.RequestUri!.ToString() == "https://api.push.apple.com/3/device/" + Tok('a'), req.RequestUri.ToString());
            Check("HTTP/2", req.Version == HttpVersion.Version20);
            string H(string n) => req.Headers.TryGetValues(n, out var v) ? string.Join(",", v) : "";
            Check("topic, push type, priority, collapse", H("apns-topic") == "com.example.remote" && H("apns-push-type") == "alert"
                && H("apns-priority") == "10" && H("apns-collapse-id") == "claude.1:2");
            var payload = JsonNode.Parse(body)!;
            Check("payload: alert, category, thread, level", payload["aps"]?["alert"]?["title"]?.GetValue<string>() == "Claude needs you"
                && payload["aps"]?["alert"]?["subtitle"]?.GetValue<string>() == "web"
                && payload["aps"]?["category"]?.GetValue<string>() == "cwbr.claude"
                && payload["aps"]?["interruption-level"]?.GetValue<string>() == "time-sensitive"
                && payload["aps"]?["sound"]?.GetValue<string>() == "default", body);
            Check("payload: cwbr kind, session, statusAt", payload["cwbr"]?["kind"]?.GetValue<string>() == "claude"
                && payload["cwbr"]?["session"]?.GetValue<string>() == "1:2" && payload["cwbr"]?["statusAt"]?.GetValue<long>() == 42);

            var jwt = req.Headers.Authorization!.Parameter!;
            var parts = jwt.Split('.');
            byte[] B(string s) { s = s.Replace('-', '+').Replace('_', '/'); return Convert.FromBase64String(s.PadRight(s.Length + (4 - s.Length % 4) % 4, '=')); }
            var header = JsonNode.Parse(B(parts[0]))!;
            var claims = JsonNode.Parse(B(parts[1]))!;
            Check("JWT header ES256 + key id", header["alg"]?.GetValue<string>() == "ES256" && header["kid"]?.GetValue<string>() == "KEY1234567");
            Check("JWT claims team + iat", claims["iss"]?.GetValue<string>() == "ABCDE12345" && claims["iat"]?.GetValue<long>() == now.ToUnixTimeSeconds());
            Check("JWT signature verifies with the key's public half",
                apnsEc.VerifyData(Encoding.ASCII.GetBytes(parts[0] + "." + parts[1]), B(parts[2]), HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));
            now += TimeSpan.FromMinutes(49);
            c.SendAsync(apnsKey, Dev('b', "sandbox"), msg with { Level = "passive", Sound = false }).Wait();
            var (req2, body2) = fake.Seen[1];
            Check("sandbox host for a debug build", req2.RequestUri!.Host == "api.sandbox.push.apple.com");
            Check("passive goes at priority 5, no sound", (req2.Headers.TryGetValues("apns-priority", out var pr) ? pr.First() : "") == "5" && JsonNode.Parse(body2)!["aps"]?["sound"] is null);
            Check("token reused within 50 minutes", req2.Headers.Authorization!.Parameter == jwt);
            now += TimeSpan.FromMinutes(2);
            c.SendAsync(apnsKey, Dev('a'), msg).Wait();
            Check("new token after 50 minutes", fake.Seen[2].req.Headers.Authorization!.Parameter != jwt);
            fake.Answer = _ => (HttpStatusCode.Gone, """{"reason":"Unregistered"}""");
            var gone = c.SendAsync(apnsKey, Dev('a'), msg).Result;
            Check("410 Unregistered: drop the token", gone.Status == 410 && gone.DropToken && gone.Reason == "Unregistered");
            fake.Answer = _ => (HttpStatusCode.BadRequest, """{"reason":"BadDeviceToken"}""");
            Check("400 BadDeviceToken: drop the token", c.SendAsync(apnsKey, Dev('a'), msg).Result.DropToken);
            fake.Answer = _ => (HttpStatusCode.Forbidden, """{"reason":"InvalidProviderToken"}""");
            var bad = c.SendAsync(apnsKey, Dev('a'), msg).Result;
            Check("403 InvalidProviderToken: keep the device", bad.Status == 403 && !bad.DropToken);
            var long1 = new PushMessage("t", null, new string('x', 6000), "cwbr.info", "work", "active", true, null);
            Check("long body trimmed under 4 KB", long1.Payload().Length < 4000);
        }

        Console.WriteLine("Away: settings and quiet hours");
        {
            var s = AwaySettings.FromPhone("""{"quietHours":{"on":true,"start":"22:00","end":"07:00"},"urgentInQuiet":false,"kinds":{"work":false,"bogus":true},"tz":"America/Chicago"}"""u8.ToArray(), out var err)!;
            Check("settings parse", err is null, err);
            Check("unknown kinds dropped, others default on", !s.Kinds.ContainsKey("bogus") && s.Kinds["claude"] && !s.Kinds["work"]);
            var night = new DateTimeOffset(2026, 12, 24, 5, 0, 0, TimeSpan.Zero);   // 23:00 in Chicago
            var day = new DateTimeOffset(2026, 12, 24, 18, 0, 0, TimeSpan.Zero);    // 12:00 in Chicago
            Check("23:00 local is quiet (over midnight)", s.InQuiet(night));
            Check("noon local is not", !s.InQuiet(day));
            Check("quiet: claude goes passive without sound", s.Delivery(new Alert("claude", "t", "b"), night) == (true, "passive", false));
            Check("quiet + urgentInQuiet off: urgent passive too", s.Delivery(new Alert("disk", "t", "b", Urgent: true), night).level == "passive");
            s.UrgentInQuiet = true;
            Check("quiet + urgentInQuiet on: urgent loud", s.Delivery(new Alert("disk", "t", "b", Urgent: true), night) == (true, "time-sensitive", true));
            Check("day: claude time-sensitive", s.Delivery(new Alert("claude", "t", "b"), day) == (true, "time-sensitive", true));
            Check("kind off: not sent", !s.Delivery(new Alert("work", "t", "b"), day).send);
            Check("test always sent", s.Delivery(new Alert("test", "t", "b"), day).send);
            Check("APNs key stays off the Mac by default", !new AwaySettings().SyncApnsToMac);
            Check("the phone can't send the key to the Mac", AwaySettings.FromPhone("""{"syncApnsToMac":true}"""u8.ToArray(), out _) is { SyncApnsToMac: false });
            Check("bad time refused", AwaySettings.FromPhone("""{"quietHours":{"on":true,"start":"25:00","end":"07:00"}}"""u8.ToArray(), out _) is null);
            Check("bad zone refused", AwaySettings.FromPhone("""{"tz":"../../etc"}"""u8.ToArray(), out _) is null);
            Check("kind groups", AwaySettings.Group("pcOffline") == "pc" && AwaySettings.Group("update") == "pc" && AwaySettings.Group("blast") == "work");
        }

        Console.WriteLine("Away: push registry");
        {
            var dir = TempDir();
            var path = Path.Combine(dir, "devices.json");
            var reg = new PushRegistry(path);
            var d = PushRegistry.FromPhone(Encoding.UTF8.GetBytes($$"""{"token":"{{Tok('A')}}","env":"production","topic":"com.example.remote","teamId":"abcde12345","device":"iPad"}"""), 5, out var err);
            Check("registration parses (token lowercased, team uppercased)", d is not null && d.Token == Tok('a') && d.TeamId == "ABCDE12345", err);
            Check("first register changes the list", reg.Register(d!));
            Check("same again does not", !reg.Register(d! with { RegisteredAt = 9 }));
            Check("saved and reloaded", new PushRegistry(path).All.Count == 1);
            foreach (var bad in new[]
            {
                """{"token":"zz","env":"production","topic":"a.b","teamId":"ABCDE12345","device":"iPad"}""",
                $$"""{"token":"{{Tok('a')}}","env":"dev","topic":"a.b","teamId":"ABCDE12345","device":"iPad"}""",
                $$"""{"token":"{{Tok('a')}}","env":"production","topic":"a b","teamId":"ABCDE12345","device":"iPad"}""",
                $$"""{"token":"{{Tok('a')}}","env":"production","topic":"a.b","teamId":"SHORT","device":"iPad"}""",
                $$"""{"token":"{{Tok('a')}}","env":"production","topic":"a.b","teamId":"ABCDE12345","device":"Mac"}""",
            })
                Check($"bad registration refused: {bad[..Math.Min(40, bad.Length)]}", PushRegistry.FromPhone(Encoding.UTF8.GetBytes(bad), 1, out _) is null);
            reg.Remove(Tok('a'));
            Check("removed", reg.All.Count == 0 && new PushRegistry(path).All.Count == 0);
            try { Directory.Delete(dir, true); } catch { }
        }

        Console.WriteLine("Away: alert center (fake sender, fake clock)");
        {
            var dir = TempDir();
            var reg = new PushRegistry(Path.Combine(dir, "d.json"));
            reg.Register(Dev('a'));
            reg.Register(Dev('b'));
            var sender = new FakeSender();
            var now = new DateTimeOffset(2026, 12, 24, 18, 0, 0, TimeSpan.Zero);
            var settings = new AwaySettings();
            ApnsKey? key = null;
            var local = new List<Alert>();
            var ac = new AlertCenter(reg, () => key, () => settings, _ => { }, sender, () => now);
            ac.Local += local.Add;
            Check("no key: nothing sent, error says so", ac.Post(new Alert("work", "a", "b")).Result == 0 && ac.LastError == "no APNs key");
            Check("connected phones still get it", local.Count == 1);
            key = apnsKey;
            now += TimeSpan.FromSeconds(1);
            Check("sent to both phones", ac.Post(new Alert("disk", "Disk low", "M: 12 GiB")).Result == 2 && sender.Sent.Count == 2);
            Check("repeat within 10 minutes skipped", ac.Post(new Alert("disk", "Disk low", "M: 12 GiB")).Result == 0 && sender.Sent.Count == 2);
            Check("changed text goes", ac.Post(new Alert("disk", "Disk low", "M: 11 GiB")).Result == 2);
            now += TimeSpan.FromMinutes(11);
            Check("same text after 10 minutes goes", ac.Post(new Alert("disk", "Disk low", "M: 11 GiB")).Result == 2);
            settings.Kinds["work"] = false;
            int before = sender.Sent.Count;
            Check("kind off: not pushed", ac.Post(new Alert("work", "Blast sent", "x")).Result == 0 && sender.Sent.Count == before);
            sender.Answer = d => d.Token == Tok('b') ? new ApnsClient.Result(410, "Unregistered", true) : new ApnsClient.Result(200, null, false);
            Check("one phone gone", ac.Post(new Alert("pc", "Update applied", "v2")).Result == 1);
            Check("its token removed", reg.All.Count == 1 && reg.All[0].Token == Tok('a'));
            Check("a sent alert clears the error", ac.LastError is null && ac.LastSentAt == now.ToUnixTimeMilliseconds());
            sender.Answer = _ => new ApnsClient.Result(200, null, false);
            for (int i = 0; i < AlertCenter.PerHour + 5; i++) ac.Post(new Alert("health", "flap " + i, "x")).Wait();
            int inHour = ac.History.Count(h => h.level == "throttled");
            Check("at most 40 pushes an hour", inHour > 0, inHour.ToString());
            Check("a test push is never throttled", ac.Post(new Alert("test", "Test", "x")).Result == 1);
            try { Directory.Delete(dir, true); } catch { }
        }

        Console.WriteLine("Away: alert inbox (other tools)");
        {
            var a = AlertInbox.Parse("""{"kind":"work","title":"Blast sent","body":"500 texts","urgent":true,"collapse":"blast"}"""u8.ToArray(), out var err);
            Check("inbox alert parses", a is { Kind: "work", Urgent: true, Collapse: "tool.blast" }, err);
            Check("unknown kind refused", AlertInbox.Parse("""{"kind":"claude","title":"x"}"""u8.ToArray(), out _) is null);
            Check("long title refused", AlertInbox.Parse(Encoding.UTF8.GetBytes($$"""{"title":"{{new string('x', 81)}}"}"""), out _) is null);
            Check("escape codes refused", AlertInbox.Parse("""{"title":"x\u001b[2J"}"""u8.ToArray(), out _) is null);
            var dir = TempDir();
            File.WriteAllText(Path.Combine(dir, "1.json"), """{"kind":"disk","title":"Disk low","body":"C: 20 GiB"}""");
            File.WriteAllText(Path.Combine(dir, "2.json"), "not json");
            File.WriteAllText(Path.Combine(dir, "note.txt"), "ignored");
            var got = AlertInbox.Drain(dir, _ => { });
            Check("one good alert drained", got.Count == 1 && got[0].Title == "Disk low");
            Check("json files deleted, others left", !File.Exists(Path.Combine(dir, "1.json")) && !File.Exists(Path.Combine(dir, "2.json")) && File.Exists(Path.Combine(dir, "note.txt")));
            try { Directory.Delete(dir, true); } catch { }
        }

        Console.WriteLine("Away: health monitor");
        {
            var hm = new HealthMonitor(25);
            var t = new DateTimeOffset(2026, 12, 23, 12, 0, 0, TimeSpan.Zero);
            HealthInputs In(long mFree, string wsl = "up", string ts = "Running", long ramUsed = 8L << 30) => new(3600,
                [("M:", mFree, 1000L << 30), ("C:", 200L << 30, 1000L << 30)], 300L << 30, wsl, ts, true, ramUsed, 64L << 30, 3, 1, 60, true);
            var a1 = hm.Check(In(100L << 30), t);
            Check("all good at start: no alerts", a1.Count == 0 && hm.Worst == "ok", hm.Worst);
            Check("items: host, wsl, tailscale, 2 drives, linux, ram, sessions, watchdog", hm.Items.Count == 9, string.Join(",", hm.Items.Select(i => i.Id)));
            Check("sessions row says waiting", hm.Items.First(i => i.Id == "sessions").Value == "3 running, 1 waiting");
            var a2 = hm.Check(In(20L << 30), t.AddMinutes(1));
            Check("one low reading: no alert yet", a2.Count == 0 && hm.Worst == "warn");
            var a3 = hm.Check(In(20L << 30), t.AddMinutes(2));
            Check("second low reading: disk alert", a3.Count == 1 && a3[0].Kind == "disk" && a3[0].Title.Contains("M:") && !a3[0].Urgent, a3.Count > 0 ? a3[0].Title : "none");
            Check("no repeat while it stays low", hm.Check(In(20L << 30), t.AddMinutes(3)).Count == 0);
            var a4 = hm.Check(In(5L << 30), t.AddMinutes(4));
            var a5 = hm.Check(In(5L << 30), t.AddMinutes(5));
            Check("under 10 GiB: urgent", a4.Count == 0 && a5.Count == 1 && a5[0].Urgent);
            hm.Check(In(100L << 30), t.AddMinutes(6));
            var a7 = hm.Check(In(100L << 30), t.AddMinutes(7));
            Check("recovered: OK-again alert", a7.Count == 1 && a7[0].Title.Contains("OK again"));
            hm.Check(In(100L << 30, wsl: "down"), t.AddMinutes(8));
            var a9 = hm.Check(In(100L << 30, wsl: "down"), t.AddMinutes(9));
            Check("WSL down: urgent health alert", a9.Count == 1 && a9[0].Kind == "health" && a9[0].Urgent);
            hm.Check(In(100L << 30, ramUsed: 63L << 30), t.AddMinutes(10));
            var a11 = hm.Check(In(100L << 30, ramUsed: 63L << 30), t.AddMinutes(11));
            Check("RAM 98%: alert", a11.Any(a => a.Title.Contains("RAM")));
            Check("blip (one check) never alerts", new HealthMonitor(25) is var h2 && h2.Check(In(100L << 30), t).Count == 0
                && h2.Check(In(100L << 30, ts: "Stopped"), t.AddMinutes(1)).Count == 0 && h2.Check(In(100L << 30), t.AddMinutes(2)).Count == 0);
        }

        Console.WriteLine("Away: Claude prompts (low-risk Yes from the lock screen)");
        {
            JsonElement S(string pending, string waitingFor = "permission prompt", string status = "waiting") =>
                J($$"""{"ref":"11:22","name":"web","status":"{{status}}","waitingFor":"{{waitingFor}}","statusUpdatedAt":1000,"pending":{{pending}}}""");
            Check("Read is safe", ClaudePrompts.Classify(S("""{"tool":"Read","preview":"/x"}""")) == PromptClass.Safe);
            Check("Edit is safe", ClaudePrompts.Classify(S("""{"tool":"Edit","preview":"/x"}""")) == PromptClass.Safe);
            Check("Bash ls is safe", ClaudePrompts.Classify(S("""{"tool":"Bash","preview":"ls -la src"}""")) == PromptClass.Safe);
            Check("Bash git status is safe", ClaudePrompts.Classify(S("""{"tool":"Bash","preview":"git status"}""")) == PromptClass.Safe);
            foreach (var cmd in new[] { "rm -rf build", "git push origin master", "ls; rm x", "cat a > b", "echo $(id)", "git branch -D x", "npm publish", "find . -delete", "sudo ls" })
                Check($"Bash '{cmd}' is risky", ClaudePrompts.Classify(S($$"""{"tool":"Bash","preview":"{{cmd}}"}""")) == PromptClass.Risky);
            Check("an MCP tool is risky", ClaudePrompts.Classify(S("""{"tool":"mcp__x__send","preview":"..."}""")) == PromptClass.Risky);
            Check("AskUserQuestion is a question", ClaudePrompts.Classify(S("""{"tool":"AskUserQuestion","question":"Which?","options":["A","B"]}""")) == PromptClass.Question);
            Check("input needed is a question", ClaudePrompts.Classify(S("""{"tool":"Read"}""", "input needed")) == PromptClass.Question);
            Check("odd screen choices make it risky", ClaudePrompts.Classify(S("""{"tool":"Read","choices":[{"n":1,"label":"Yes"},{"n":2,"label":"Yes, and edit settings.json"},{"n":3,"label":"Something else"},{"n":4,"label":"No"}]}""")) == PromptClass.Risky);
            Check("plain yes/always/no choices stay safe", ClaudePrompts.Classify(S("""{"tool":"Read","choices":[{"n":1,"label":"Yes"},{"n":2,"label":"Yes, and don't ask again"},{"n":3,"label":"No"}]}""")) == PromptClass.Safe);
            Check("not waiting", ClaudePrompts.Classify(S("""{"tool":"Read"}""", status: "busy")) == PromptClass.NotWaiting);
            Check("categories", ClaudePrompts.Category(PromptClass.Safe) == "cwbr.claude" && ClaudePrompts.Category(PromptClass.Risky) == "cwbr.claudeRisky" && ClaudePrompts.Category(PromptClass.Question) == "cwbr.claudeOpen");
            Check("push Yes on safe: allowed", ClaudePrompts.PushAnswerAllowed(S("""{"tool":"Read"}"""), "yes") is null);
            Check("push Yes on risky: refused", ClaudePrompts.PushAnswerAllowed(S("""{"tool":"Bash","preview":"rm -rf x"}"""), "yes") is not null);
            Check("push No on risky: allowed", ClaudePrompts.PushAnswerAllowed(S("""{"tool":"Bash","preview":"rm -rf x"}"""), "no") is null);
            Check("push No on a question: refused", ClaudePrompts.PushAnswerAllowed(S("""{"tool":"AskUserQuestion","question":"?"}"""), "no") is not null);
            Check("push always/option/text: refused", ClaudePrompts.PushAnswerAllowed(S("""{"tool":"Read"}"""), "always") is not null
                && ClaudePrompts.PushAnswerAllowed(S("""{"tool":"Read"}"""), "text") is not null);
            var alert = ClaudePrompts.AlertFor(S("""{"tool":"Bash","preview":"npm test"}"""));
            Check("alert: title, subtitle, body, category", alert.Title == "Claude needs you" && alert.Subtitle == "web" && alert.Body == "Bash: npm test" && alert.Category == "cwbr.claudeRisky");
            Check("alert carries session ref and statusAt", alert.Extra?["session"]?.GetValue<string>() == "11:22" && alert.Extra?["statusAt"]?.GetValue<long>() == 1000 && alert.Collapse == "claude.11:22");

            var w = new ClaudeWatcher();
            JsonElement List(params string[] items) => J("[" + string.Join(",", items) + "]");
            string Sess(string rf, long at, string status = "waiting") => $$$"""{"ref":"{{{rf}}}","name":"n{{{rf}}}","status":"{{{status}}}","waitingFor":"permission prompt","statusUpdatedAt":{{{at}}},"pending":{"tool":"Read"}}""";
            Check("first list primes (no repeat after a host restart)", w.Update(List(Sess("1", 10))).Count == 0);
            Check("same wait: nothing", w.Update(List(Sess("1", 10))).Count == 0);
            Check("new wait in another session: alert", w.Update(List(Sess("1", 10), Sess("2", 20))).Count == 1);
            Check("next prompt in the same session: alert", w.Update(List(Sess("1", 11), Sess("2", 20))).Count == 1);
            Check("answered then waiting again with the same stamp: counts as new", w.Update(List(Sess("1", 11, "busy"), Sess("2", 20))).Count == 0
                && w.Update(List(Sess("1", 11), Sess("2", 20))).Count == 1);
        }

        Console.WriteLine("Away: before-trip checklist");
        {
            var now = new DateTimeOffset(2026, 12, 23, 12, 0, 0, TimeSpan.Zero);
            var snap = JsonNode.Parse("""{"claude":{"accounts":[{"id":"c1","label":"Claude 1","signedIn":true,"chip":"active"},{"id":"c2","label":"Claude 2","signedIn":false,"chip":"needsSignIn"}]},"codex":{"accounts":[{"id":"x1","label":"Codex 1","signedIn":true,"chip":"free"}]}}""");
            var x = new ChecklistInputs(now, null, true, true, "Running", now.AddDays(20).ToString("O"), true, null,
                true, true, true, new AwayOps.PowerState(0, 0, false, 1, false, false), snap, true,
                [("M:", 18L << 30), ("C:", 300L << 30), ("Linux", null)], 25, false, "no apns folder", 0,
                true, true, 120, true, "Micro-Star International Co., Ltd.", "PRO Z790-A WIFI (MS-7E07)");
            var items = Checklist.Build(x).ToDictionary(i => i.Id);
            Check("every item present", new[] { "wu", "tailscale.pc", "tailscale.mac", "rdp", "power", "wol", "accounts", "disk", "push", "watchdog", "update", "bios" }.All(items.ContainsKey),
                string.Join(",", items.Keys));
            Check("WU not paused: bad, fix pauses 35 days (medium)", items["wu"] is { State: "bad", Fix: { Action: "wu.pause", Risk: "medium" } } wu && wu.Fix.Params?["days"]?.GetValue<int>() == 35);
            Check("PC key expires in 20 days: bad with the admin-console step", items["tailscale.pc"] is { State: "bad", Manual: { } m } && m.Contains("Disable key expiry"));
            Check("Mac key never expires: ok", items["tailscale.mac"].State == "ok");
            Check("RDP on, Tailscale only: ok", items["rdp"].State == "ok");
            Check("power ok, Wake-on-LAN off with the fix", items["power"].State == "ok" && items["wol"] is { State: "bad", Fix.Action: "power.fix" });
            Check("one account needs sign-in", items["accounts"] is { State: "bad" } acc && acc.Detail!.Contains("Claude 2") && acc.Value.StartsWith("1 of 3"), items["accounts"].Value);
            Check("M: low", items["disk"] is { State: "bad" } dk && dk.Value.Contains("M:"));
            Check("push key missing: the developer.apple.com step", items["push"] is { State: "bad", Manual: { } pm } && pm.Contains("developer.apple.com") && pm.Contains("APNs"));
            Check("watchdog synced 2 min ago: ok", items["watchdog"].State == "ok");
            Check("update service ready", items["update"].State == "ok");
            Check("MSI board: the exact BIOS menu", items["bios"] is { State: "manual", Manual: { } bm } && bm.Contains("Restore after AC Power Loss") && bm.Contains("Power Management Setup") && bm.Contains("ErP"));
            var ok = Checklist.Build(x with { WuPausedUntil = now.AddDays(34), PcKeyExpiry = null, Power = new AwayOps.PowerState(0, 0, false, 1, true, true),
                AccountsSnapshot = JsonNode.Parse("""{"claude":{"accounts":[{"id":"c1","label":"Claude 1","signedIn":true}]}}"""),
                Disks = [("M:", 30L << 30)], PushKey = true, PushDevices = 2, UpdateService = null }).ToDictionary(i => i.Id);
            Check("paused 34 days: ok, no fix needed", ok["wu"] is { State: "ok", Fix: null });
            Check("push ready: ok with a test button", ok["push"] is { State: "ok", Fix.Action: "push.test", Fix.Risk: "low" });
            Check("service unreachable: one elevated install", ok["update"] is { State: "bad", Manual: { } um } && um.Contains("elevated install"));
            Check("item JSON has fix params", ok["push"].ToJson()["fix"]?["action"]?.GetValue<string>() == "push.test");
        }

#if !AWAY_LINUX
        Console.WriteLine("Away: wake key (same vector as the client and the watchdog)");
        {
            var pk = Enumerable.Range(1, 32).Select(i => (byte)i).ToArray();
            var wk = AwayHub.WakeKey(pk);
            Check("wake key vector", Convert.ToHexStringLower(wk) == "cdfedaa65aed62075e114564600d4f0ad5b200dbb62eab1aaa6970d6f4408099", Convert.ToHexStringLower(wk));
            var mac = HMACSHA256.HashData(wk, Encoding.ASCII.GetBytes("cwb-wake-v1\0wake\01766500000\000112233445566778899aabbccddeeff"));
            Check("wake request mac vector", Convert.ToHexStringLower(mac) == "fceeccfc74d81610f717548dc609674e519d56a33f3da7afa55933830cfd52c6");
        }
#endif

        Console.WriteLine("Away: catalog");
        {
            Risk R(string id) => Catalog.Find(id)!.Risk;
            Check("host.restart is high (Face ID)", R("host.restart") == Risk.High);
            Check("pc.restart and wsl.restart stay high", R("pc.restart") == Risk.High && R("wsl.restart") == Risk.High);
            Check("rdp.fix and update.apply are high", R("rdp.fix") == Risk.High && R("update.apply") == Risk.High);
            Check("wu.pause and power.fix are medium", R("wu.pause") == Risk.Medium && R("power.fix") == Risk.Medium);
            Check("push.test and health.check are low", R("push.test") == Risk.Low && R("health.check") == Risk.Low);
            var (v1, e1) = Catalog.Validate(Catalog.Find("wu.pause")!, J("""{"days":36}"""));
            Check("wu.pause over 35 days refused", e1 is not null);
            var (v2, e2) = Catalog.Validate(Catalog.Find("claude.answer")!, J("""{"session":"1:2","statusAt":5,"choice":"yes","via":"push"}"""));
            Check("claude.answer accepts via push", e2 is null && (string?)v2["via"] == "push", e2);
            var (_, e3) = Catalog.Validate(Catalog.Find("claude.answer")!, J("""{"session":"1:2","statusAt":5,"choice":"yes","via":"sms"}"""));
            Check("claude.answer refuses other via", e3 is not null);
        }
    }
}
