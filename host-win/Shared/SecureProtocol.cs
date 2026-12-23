// Local protocol between the user-level host (WinRemoteHost, the signed-in
// user) and the secure-desktop helper (WinRemoteHost --secure-helper, SYSTEM,
// started by the WinRemoteSecure service in the console session on
// winsta0\winlogon). Never on the network: a named pipe whose ACL allows only
// SYSTEM and the console session's user, owned by SYSTEM, remote clients
// rejected. Same framing as the network protocol ([u32 len][u8 type][payload]).
//
// The helper acts only for a phone that proved the pairing key to it: the
// host asks the helper for the authChallenge nonce, sends the phone's hello
// HMAC back, and gets a session token only if the HMAC matches the helper's
// own copy of the key and certificate pin (installed by install.ps1). Video
// and input then flow over the pipe only while the input desktop is not the
// user's normal desktop ("Default"): lock screen, UAC prompt, Ctrl+Alt+Del
// screen, sign-in screen.

using System.Buffers.Binary;
using System.Security.Cryptography;

namespace WinRemote;

public enum SecureMsg : byte
{
    // host -> helper
    /// Empty. Answered with Nonce.
    NonceRequest = 0x01,
    /// [32 nonce][32 phone's hello HMAC]. Answered with Verified or Denied.
    Verify = 0x02,
    /// [32 token][u16 maxWidth][u8 fps][u32 bps][u8 nameLen][display device name UTF-8].
    /// Answered with Started or Refused.
    Start = 0x03,
    /// Empty. Stop streaming and release every held key and button.
    Stop = 0x04,
    /// [u8 MessageType][payload]: one client input message, as on the network.
    Input = 0x05,
    /// [32 token]. Ctrl+Alt+Del (SendSAS through the service).
    SecureAttention = 0x06,
    /// [u32 bps].
    SetBitrate = 0x07,
    /// Empty.
    Keyframe = 0x08,
    /// Empty. The phone left: the token is revoked.
    EndSession = 0x09,

    // helper -> host
    /// [32 nonce], valid for one Verify within NonceLifetime.
    Nonce = 0x41,
    /// [32 token].
    Verified = 0x42,
    /// UTF-8 reason.
    Denied = 0x43,
    /// [u16 width][u16 height] of the encoded picture.
    Started = 0x44,
    /// UTF-8 reason.
    Refused = 0x45,
    /// UTF-8 name of the input desktop ("Default", "Winlogon", "Screen-saver"),
    /// sent on connect and on every change.
    Desktop = 0x46,
    /// Same payload as MessageType.VideoConfig.
    VideoConfig = 0x47,
    /// Same payload as MessageType.VideoFrame.
    VideoFrame = 0x48,
    /// [f32 nx][f32 ny][u8 visible], as MessageType.CursorPos.
    CursorPos = 0x49,
}

public static class SecureConstants
{
    /// The service's name (sc.exe, Get-Service).
    public const string ServiceName = "WinRemoteSecure";
    /// The helper's pipe, one per console session: \\.\pipe\WinRemoteSecure-<session id>.
    public static string HelperPipe(uint sessionId) => $"WinRemoteSecure-{sessionId}";
    /// The service's control pipe (SYSTEM only): the helper asks it for SendSAS.
    public const string ServicePipe = "WinRemoteSecure-svc";
    public const int MaxPipeFrame = 8 * 1024 * 1024;
    public static readonly TimeSpan NonceLifetime = TimeSpan.FromSeconds(30);
    public const string DefaultDesktop = "Default";

    /// The helper may stream and inject only while the input desktop is not
    /// the user's own: that one belongs to the user-level host.
    public static bool IsSecureDesktop(string? name) =>
        !string.IsNullOrEmpty(name) && !string.Equals(name, DefaultDesktop, StringComparison.OrdinalIgnoreCase);

    /// Pipe ACL: owner SYSTEM, full access for SYSTEM, read/write for the one
    /// user SID given (the console session's user), network logons denied,
    /// no inheritance. With no user (sign-in screen), SYSTEM only.
    public static string HelperPipeSddl(string? userSid) =>
        "O:SYG:SYD:P(D;;GA;;;NU)(A;;GA;;;SY)" + (userSid is null ? "" : $"(A;;GRGW;;;{userSid})");

    /// The service's control pipe: SYSTEM only.
    public const string ServicePipeSddl = "O:SYG:SYD:P(D;;GA;;;NU)(A;;GA;;;SY)";

    public const string SystemSid = "S-1-5-18";
}

/// Nonces the helper handed out, each usable once within NonceLifetime.
public sealed class NonceBook
{
    readonly Dictionary<string, DateTime> _open = new();
    readonly Func<DateTime> _now;
    public NonceBook(Func<DateTime>? now = null) => _now = now ?? (() => DateTime.UtcNow);

    public byte[] Issue()
    {
        var n = RandomNumberGenerator.GetBytes(32);
        lock (_open)
        {
            Prune();
            if (_open.Count > 64) _open.Clear();   // a client spinning on NonceRequest
            _open[Convert.ToHexString(n)] = _now() + SecureConstants.NonceLifetime;
        }
        return n;
    }

    /// True once for a nonce issued here and not yet expired.
    public bool Consume(ReadOnlySpan<byte> nonce)
    {
        lock (_open)
        {
            Prune();
            return _open.Remove(Convert.ToHexString(nonce));
        }
    }

    void Prune()
    {
        var now = _now();
        foreach (var k in _open.Where(kv => kv.Value <= now).Select(kv => kv.Key).ToList()) _open.Remove(k);
    }
}

public static class SecureCodec
{
    public static byte[] Start(ReadOnlySpan<byte> token, int maxWidth, int fps, int bps, string? display)
    {
        var name = System.Text.Encoding.UTF8.GetBytes(display ?? "");
        if (name.Length > 255) name = name[..255];
        var b = new byte[32 + 2 + 1 + 4 + 1 + name.Length];
        token.CopyTo(b);
        BinaryPrimitives.WriteUInt16BigEndian(b.AsSpan(32), (ushort)Math.Clamp(maxWidth, 0, ushort.MaxValue));
        b[34] = (byte)Math.Clamp(fps, 1, 255);
        BinaryPrimitives.WriteUInt32BigEndian(b.AsSpan(35), (uint)Math.Max(0, bps));
        b[39] = (byte)name.Length;
        name.CopyTo(b, 40);
        return b;
    }

    public static bool TryParseStart(byte[] p, out byte[] token, out int maxWidth, out int fps, out int bps, out string? display)
    {
        token = []; maxWidth = fps = bps = 0; display = null;
        if (p.Length < 40 || p.Length < 40 + p[39]) return false;
        token = p[..32];
        maxWidth = BinaryPrimitives.ReadUInt16BigEndian(p.AsSpan(32));
        fps = p[34];
        bps = (int)Math.Min(int.MaxValue, BinaryPrimitives.ReadUInt32BigEndian(p.AsSpan(35)));
        display = p[39] == 0 ? null : System.Text.Encoding.UTF8.GetString(p, 40, p[39]);
        return true;
    }

    public static byte[] Input(MessageType type, ReadOnlySpan<byte> payload)
    {
        var b = new byte[1 + payload.Length];
        b[0] = (byte)type;
        payload.CopyTo(b.AsSpan(1));
        return b;
    }

    /// Only input message types are accepted over the pipe; anything else is dropped.
    public static bool TryParseInput(byte[] p, out MessageType type, out byte[] payload)
    {
        type = 0; payload = [];
        if (p.Length < 1) return false;
        type = (MessageType)p[0];
        if (!IsInput(type)) return false;
        payload = p[1..];
        return true;
    }

    public static bool IsInput(MessageType t) => t is MessageType.MouseMove or MessageType.MouseDown or MessageType.MouseUp
        or MessageType.MouseMoveRel or MessageType.Scroll or MessageType.ScrollPhased or MessageType.Key or MessageType.Text;

    public static byte[] Size(int w, int h)
    {
        var b = new byte[4];
        BinaryPrimitives.WriteUInt16BigEndian(b, (ushort)w);
        BinaryPrimitives.WriteUInt16BigEndian(b.AsSpan(2), (ushort)h);
        return b;
    }
}
