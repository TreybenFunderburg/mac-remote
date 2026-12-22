// Protocol v2 pairing and authentication (plan section 1.6, option C).
//
// Pairing link: mrw2://<host>:<port>?k=<base32 32-byte key>&pin=<hex sha256 of the cert's SPKI>
// After TLS 1.3: host -> authChallenge [u8 2][32-byte nonce]
//                client -> hello [u8 2][HMAC-SHA256(key, "mrw2" || nonce || pin)][u32 clientCaps]
// The pin binds the response to this host's certificate, so a response
// captured by a fake host is useless against the real one.
//
// The link holds the key: treat it like a password. Never commit or log it.

using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace WinRemote;

public sealed record PairingLink(string Host, int Port, byte[] Key, byte[] Pin)
{
    public const string Scheme = "mrw2";

    public override string ToString() =>
        $"{Scheme}://{Host}:{Port}?k={Base32.Encode(Key)}&pin={Convert.ToHexStringLower(Pin)}";

    public static PairingLink Parse(string text)
    {
        var uri = new Uri(text.Trim());
        if (uri.Scheme != Scheme) throw new FormatException("not an mrw2:// link");
        string? k = null, pin = null;
        foreach (var part in uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var kv = part.Split('=', 2);
            if (kv.Length != 2) continue;
            if (kv[0] == "k") k = Uri.UnescapeDataString(kv[1]);
            else if (kv[0] == "pin") pin = Uri.UnescapeDataString(kv[1]);
        }
        if (k is null || pin is null) throw new FormatException("link needs k= and pin=");
        var key = Base32.Decode(k);
        var pinBytes = Convert.FromHexString(pin);
        if (key.Length != 32 || pinBytes.Length != 32) throw new FormatException("key and pin must be 32 bytes");
        return new PairingLink(uri.Host, uri.IsDefaultPort ? ProtocolConstants.DefaultPort : uri.Port, key, pinBytes);
    }
}

public static class Auth
{
    static readonly byte[] Label = Encoding.ASCII.GetBytes("mrw2");

    public static byte[] Response(byte[] key, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> pin)
    {
        var msg = new byte[Label.Length + nonce.Length + pin.Length];
        Label.CopyTo(msg, 0);
        nonce.CopyTo(msg.AsSpan(Label.Length));
        pin.CopyTo(msg.AsSpan(Label.Length + nonce.Length));
        return HMACSHA256.HashData(key, msg);
    }

    /// SHA-256 of the certificate's SubjectPublicKeyInfo (DER).
    public static byte[] SpkiPin(System.Security.Cryptography.X509Certificates.X509Certificate2 cert) =>
        SHA256.HashData(cert.PublicKey.ExportSubjectPublicKeyInfo());
}

/// RFC 4648 base32, upper case, no padding.
public static class Base32
{
    const string Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

    public static string Encode(ReadOnlySpan<byte> data)
    {
        var sb = new StringBuilder((data.Length * 8 + 4) / 5);
        int buffer = 0, bits = 0;
        foreach (var b in data)
        {
            buffer = (buffer << 8) | b;
            bits += 8;
            while (bits >= 5)
            {
                sb.Append(Alphabet[(buffer >> (bits - 5)) & 31]);
                bits -= 5;
            }
        }
        if (bits > 0) sb.Append(Alphabet[(buffer << (5 - bits)) & 31]);
        return sb.ToString();
    }

    public static byte[] Decode(string text)
    {
        var output = new List<byte>(text.Length * 5 / 8);
        int buffer = 0, bits = 0;
        foreach (var c in text.TrimEnd('=').ToUpperInvariant())
        {
            int v = Alphabet.IndexOf(c);
            if (v < 0) throw new FormatException("bad base32");
            buffer = (buffer << 5) | v;
            bits += 5;
            if (bits >= 8)
            {
                output.Add((byte)(buffer >> (bits - 8)));
                bits -= 8;
            }
        }
        return output.ToArray();
    }
}
