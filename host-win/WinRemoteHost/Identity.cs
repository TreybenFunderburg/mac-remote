using System.IO;
using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace WinRemote;

/// The host's TLS certificate and 32-byte pairing key, generated on first run
/// and stored with DPAPI (current user) under %LOCALAPPDATA%\WinRemoteHost.
/// "Re-pair" = delete and regenerate, which revokes every paired device.
sealed class Identity : IDisposable
{
    public X509Certificate2 Certificate { get; }
    public byte[] Key { get; }
    public byte[] Pin { get; }

    static readonly string Dir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost");
    static readonly string FilePath = Path.Combine(Dir, "identity.dat");
    static readonly byte[] Entropy = "WinRemoteHost identity v1"u8.ToArray();

    Identity(byte[] pfx, byte[] key)
    {
        // Schannel needs the private key in a key store, not an ephemeral key,
        // so the PFX is re-imported rather than used straight from CreateSelfSigned.
        Certificate = X509CertificateLoader.LoadPkcs12(pfx, null, X509KeyStorageFlags.UserKeySet);
        Key = key;
        Pin = Auth.SpkiPin(Certificate);
    }

    public static Identity LoadOrCreate(bool regenerate, Action<string> log)
    {
        if (!regenerate && File.Exists(FilePath))
        {
            try
            {
                var blob = ProtectedData.Unprotect(File.ReadAllBytes(FilePath), Entropy, DataProtectionScope.CurrentUser);
                int pfxLen = (int)BinaryPrimitives.ReadUInt32BigEndian(blob);
                var pfx = blob.AsSpan(4, pfxLen).ToArray();
                var key = blob.AsSpan(4 + pfxLen, 32).ToArray();
                return new Identity(pfx, key);
            }
            catch (Exception e)
            {
                log($"identity unreadable ({e.GetType().Name}); generating a new one");
            }
        }

        using var ec = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var req = new CertificateRequest("CN=WinRemoteHost", ec, HashAlgorithmName.SHA256);
        using var cert = req.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(10));
        var pfxBytes = cert.Export(X509ContentType.Pkcs12);
        var keyBytes = RandomNumberGenerator.GetBytes(32);

        var plain = new byte[4 + pfxBytes.Length + 32];
        BinaryPrimitives.WriteUInt32BigEndian(plain, (uint)pfxBytes.Length);
        pfxBytes.CopyTo(plain, 4);
        keyBytes.CopyTo(plain, 4 + pfxBytes.Length);
        Directory.CreateDirectory(Dir);
        File.WriteAllBytes(FilePath, ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser));
        CryptographicOperations.ZeroMemory(plain);
        log("generated a new host identity (all previously paired devices must re-pair)");
        return new Identity(pfxBytes, keyBytes);
    }

    public void Dispose() => Certificate.Dispose();
}
