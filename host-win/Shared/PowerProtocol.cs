// Power tools wire details shared by the host, Probe and the tests. The Swift
// side is in shared/Protocol.swift (ClientCaps, ConfirmProof): keep them equal.
//
// Control channel: the client sets ClientCaps.Control in hello's u32 clientCaps.
// The host then authenticates it as usual but starts no video and displaces
// nobody; up to two control connections live next to one video connection.
//
// Face ID proof for high-risk actions (plan 3.2):
//   confirmKey = HKDF-SHA256(ikm = pairing key, salt = none, info = "cwb-confirm", 32 bytes)
//   The client keeps confirmKey in its own Keychain item with
//   SecAccessControl(.biometryCurrentSet or .devicePasscode) and reads it
//   only with the LAContext the user just passed Face ID on (ConfirmKeyStore).
//   For a high action the host answers actionUpdate
//   {state:"needsConfirm", nonce}; the client sends the same actionRequest
//   again with "nonce" and "proof" = hex(HMAC-SHA256(confirmKey, message)):
//     message = "cwb-confirm-v1" 0x00 || nonce (32 raw bytes)
//               || lp(id) || lp(action) || for each param, keys sorted by byte value: lp(key) || lp(value)
//     lp(s)   = u32 big-endian byte length || UTF-8 bytes
//   Param values are strings, integers (decimal, no sign for >= 0) or booleans
//   ("true"/"false"); null params are left out. Keys are [A-Za-z0-9_] only.

using System.Buffers.Binary;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace WinRemote;

public static class ClientCaps
{
    /// This connection is the control channel: no video, no displacement.
    public const uint Control = 1;
}

public static class ConfirmProof
{
    static readonly byte[] Info = Encoding.ASCII.GetBytes("cwb-confirm");
    static readonly byte[] Label = Encoding.ASCII.GetBytes("cwb-confirm-v1");

    public static byte[] DeriveKey(byte[] pairingKey) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256, pairingKey, 32, salt: [], info: Info);

    /// Params as canonical strings, or null if a value has a type the proof can't cover.
    public static SortedDictionary<string, string>? Canonical(JsonElement? parameters)
    {
        var map = new SortedDictionary<string, string>(StringComparer.Ordinal);
        if (parameters is not { ValueKind: JsonValueKind.Object } obj) return map;
        foreach (var p in obj.EnumerateObject())
        {
            if (p.Name.Length == 0 || p.Name.Any(c => !(char.IsAsciiLetterOrDigit(c) || c == '_'))) return null;
            switch (p.Value.ValueKind)
            {
                case JsonValueKind.String: map[p.Name] = p.Value.GetString()!; break;
                case JsonValueKind.True: map[p.Name] = "true"; break;
                case JsonValueKind.False: map[p.Name] = "false"; break;
                case JsonValueKind.Null: break;
                case JsonValueKind.Number when p.Value.TryGetInt64(out var n): map[p.Name] = n.ToString(System.Globalization.CultureInfo.InvariantCulture); break;
                default: return null;
            }
        }
        return map;
    }

    public static byte[] Message(ReadOnlySpan<byte> nonce, string id, string action, IReadOnlyDictionary<string, string> canonical)
    {
        using var ms = new MemoryStream();
        ms.Write(Label);
        ms.WriteByte(0);
        ms.Write(nonce);
        void Lp(string s)
        {
            var b = Encoding.UTF8.GetBytes(s);
            Span<byte> len = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(len, (uint)b.Length);
            ms.Write(len);
            ms.Write(b);
        }
        Lp(id);
        Lp(action);
        foreach (var kv in canonical.OrderBy(kv => kv.Key, StringComparer.Ordinal)) { Lp(kv.Key); Lp(kv.Value); }
        return ms.ToArray();
    }

    public static byte[] Compute(byte[] confirmKey, ReadOnlySpan<byte> nonce, string id, string action, IReadOnlyDictionary<string, string> canonical) =>
        HMACSHA256.HashData(confirmKey, Message(nonce, id, action, canonical));

    public static bool Verify(byte[] confirmKey, ReadOnlySpan<byte> nonce, string id, string action,
        IReadOnlyDictionary<string, string> canonical, ReadOnlySpan<byte> proof) =>
        proof.Length == 32 && CryptographicOperations.FixedTimeEquals(Compute(confirmKey, nonce, id, action, canonical), proof);
}
