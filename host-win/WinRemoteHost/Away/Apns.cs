using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace WinRemote.Away;

/// The APNs auth key dropped into %LOCALAPPDATA%\WinRemoteHost\apns\
/// (AuthKey_<KEYID>.p8). The key id comes from the file name. The PEM is
/// kept in memory only; it is never logged.
sealed class ApnsKey : IDisposable
{
    public string KeyId { get; }
    public string Pem { get; }
    public ECDsa Ec { get; }

    ApnsKey(string keyId, string pem, ECDsa ec) { KeyId = keyId; Pem = pem; Ec = ec; }

    public static string DefaultDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "apns");

    /// The newest AuthKey_<10 chars>.p8 in `dir` that parses as a P-256
    /// private key, or null with the reason. `checkAcl`: refuse a folder or
    /// file that someone other than this user, SYSTEM or Administrators can change.
    public static ApnsKey? Load(string dir, out string? problem, bool checkAcl = true)
    {
        problem = null;
        if (!Directory.Exists(dir)) { problem = "no apns folder"; return null; }
        var files = new DirectoryInfo(dir).GetFiles("AuthKey_*.p8").OrderByDescending(f => f.LastWriteTimeUtc).ToList();
        if (files.Count == 0) { problem = "no AuthKey_*.p8 in the apns folder"; return null; }
        foreach (var f in files)
        {
            var id = Path.GetFileNameWithoutExtension(f.Name)["AuthKey_".Length..];
            if (id.Length != 10 || !id.All(char.IsAsciiLetterOrDigit)) { problem = $"{f.Name}: the name must be AuthKey_<10-character key id>.p8"; continue; }
            if ((f.Attributes & FileAttributes.ReparsePoint) != 0) { problem = $"{f.Name} is a link"; continue; }
            if (checkAcl && Power.PowerConfig.UnsafeWriter(f.FullName) is { } who)
            { problem = $"{f.Name}: {who} can change it (only this user, SYSTEM and Administrators may)"; continue; }
            if (f.Length > 4096) { problem = $"{f.Name} is too big for a key"; continue; }
            var pem = File.ReadAllText(f.FullName);
            var ec = ECDsa.Create();
            try { ec.ImportFromPem(pem); }
            catch (Exception e) when (e is ArgumentException or CryptographicException)
            { ec.Dispose(); problem = $"{f.Name} is not a private key"; continue; }
            if (ec.KeySize != 256) { ec.Dispose(); problem = $"{f.Name} is not a P-256 key"; continue; }
            return new ApnsKey(id, pem, ec);
        }
        return null;
    }

    public static ApnsKey FromPem(string keyId, string pem)
    {
        var ec = ECDsa.Create();
        ec.ImportFromPem(pem);
        return new ApnsKey(keyId, pem, ec);
    }

    public void Dispose() => Ec.Dispose();
}

/// One registered phone.
sealed record PushDevice(string Token, string Env, string Topic, string TeamId, string Device, long RegisteredAt);

/// A push, ready for APNs.
sealed record PushMessage(string Title, string? Subtitle, string Body, string Category, string Kind,
    string Level, bool Sound, string? CollapseId, JsonObject? Extra = null)
{
    public byte[] Payload()
    {
        var alert = new JsonObject { ["title"] = Title, ["body"] = Body };
        if (Subtitle is { Length: > 0 }) alert["subtitle"] = Subtitle;
        var aps = new JsonObject
        {
            ["alert"] = alert,
            ["category"] = Category,
            ["thread-id"] = "cwbr." + Kind,
            ["interruption-level"] = Level,
        };
        if (Sound) aps["sound"] = "default";
        var cwbr = new JsonObject { ["kind"] = Kind };
        if (Extra is not null) foreach (var kv in Extra) cwbr[kv.Key] = kv.Value?.DeepClone();
        var root = new JsonObject { ["aps"] = aps, ["cwbr"] = cwbr };
        var bytes = Encoding.UTF8.GetBytes(root.ToJsonString());
        // APNs takes 4 KB; the body is the only long part.
        if (bytes.Length > 3900 && Body.Length > 60)
            return (this with { Body = Body[..Math.Max(40, Body.Length - (bytes.Length - 3900) - 1)] + "…" }).Payload();
        return bytes;
    }
}

/// HTTP/2 to api.push.apple.com with a provider token (ES256 JWT). The
/// handler is injectable so tests use a fake APNs endpoint.
sealed class ApnsClient : IDisposable
{
    public sealed record Result(int Status, string? Reason, bool DropToken);

    readonly HttpClient _http;
    readonly Func<DateTimeOffset> _now;
    readonly string? _endpointOverride;
    readonly object _lock = new();
    (string key, string team, DateTimeOffset at, string jwt)? _jwt;

    public static readonly TimeSpan JwtLifetime = TimeSpan.FromMinutes(50);

    public ApnsClient(HttpMessageHandler? handler = null, Func<DateTimeOffset>? now = null, string? endpointOverride = null)
    {
        _http = handler is null
            ? new HttpClient(new SocketsHttpHandler { PooledConnectionIdleTimeout = TimeSpan.FromMinutes(5), EnableMultipleHttp2Connections = true })
            : new HttpClient(handler, disposeHandler: true);
        _http.Timeout = TimeSpan.FromSeconds(20);
        _now = now ?? (() => DateTimeOffset.UtcNow);
        _endpointOverride = endpointOverride;
    }

    public static string Host(string env) => env == "sandbox" ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";

    /// The provider token, reused for up to 50 minutes (Apple refuses more than one new token every 20 minutes).
    public string Jwt(ApnsKey key, string teamId)
    {
        lock (_lock)
        {
            var now = _now();
            if (_jwt is { } j && j.key == key.KeyId && j.team == teamId && now - j.at < JwtLifetime) return j.jwt;
            string B64(byte[] b) => Convert.ToBase64String(b).TrimEnd('=').Replace('+', '-').Replace('/', '_');
            var header = B64(JsonSerializer.SerializeToUtf8Bytes(new { alg = "ES256", kid = key.KeyId }));
            var claims = B64(JsonSerializer.SerializeToUtf8Bytes(new { iss = teamId, iat = now.ToUnixTimeSeconds() }));
            var signing = Encoding.ASCII.GetBytes(header + "." + claims);
            var sig = key.Ec.SignData(signing, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
            var jwt = header + "." + claims + "." + B64(sig);
            _jwt = (key.KeyId, teamId, now, jwt);
            return jwt;
        }
    }

    public async Task<Result> SendAsync(ApnsKey key, PushDevice d, PushMessage m, CancellationToken ct = default)
    {
        var url = (_endpointOverride ?? Host(d.Env)) + "/3/device/" + d.Token;
        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Version = HttpVersion.Version20,
            VersionPolicy = _endpointOverride is null ? HttpVersionPolicy.RequestVersionExact : HttpVersionPolicy.RequestVersionOrLower,
            Content = new ByteArrayContent(m.Payload()),
        };
        req.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        req.Headers.Authorization = new AuthenticationHeaderValue("bearer", Jwt(key, d.TeamId));
        req.Headers.TryAddWithoutValidation("apns-topic", d.Topic);
        req.Headers.TryAddWithoutValidation("apns-push-type", "alert");
        req.Headers.TryAddWithoutValidation("apns-priority", m.Level == "passive" ? "5" : "10");
        req.Headers.TryAddWithoutValidation("apns-expiration", _now().AddHours(12).ToUnixTimeSeconds().ToString());
        if (m.CollapseId is { Length: > 0 and <= 64 }) req.Headers.TryAddWithoutValidation("apns-collapse-id", m.CollapseId);
        using var resp = await _http.SendAsync(req, ct);
        int status = (int)resp.StatusCode;
        if (status == 200) return new Result(200, null, false);
        string? reason = null;
        try
        {
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (body.Length > 0) reason = JsonNode.Parse(body)?["reason"]?.GetValue<string>();
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { }
        if (status == 403 && reason is "ExpiredProviderToken" or "InvalidProviderToken")
            lock (_lock) _jwt = null;   // a new token next time
        bool drop = status == 410 || reason is "BadDeviceToken" or "Unregistered" or "DeviceTokenNotForTopic";
        return new Result(status, reason, drop);
    }

    public void Dispose() => _http.Dispose();
}
