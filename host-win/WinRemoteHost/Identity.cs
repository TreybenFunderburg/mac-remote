using System.IO;
using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Security.AccessControl;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;

namespace WinRemote;

/// The host's TLS certificate and 32-byte pairing key, generated on first run
/// and stored with DPAPI (current user) under %LOCALAPPDATA%\WinRemoteHost.
/// "Re-pair" = delete and regenerate, which revokes every paired device.
///
/// The secure-desktop helper (SYSTEM) can't read the user's DPAPI data, so
/// install.ps1 runs --provision-secure (elevated, as the same user) to put a
/// copy under %ProgramData%\WinRemoteHost\secure, DPAPI machine scope (which any
/// local process could decrypt, so the folder's ACL is the real lock: only
/// SYSTEM and Administrators can open it). After a re-pair that copy is
/// stale and the helper refuses every phone until install.ps1 runs again.
sealed class Identity : IDisposable
{
    public X509Certificate2 Certificate { get; }
    public byte[] Key { get; }
    public byte[] Pin { get; }

    static readonly string Dir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost");
    static readonly string FilePath = Path.Combine(Dir, "identity.dat");
    static readonly byte[] Entropy = "WinRemoteHost identity v1"u8.ToArray();

    static readonly byte[] MachineEntropy = "WinRemoteHost secure identity v1"u8.ToArray();
    public static readonly string MachineDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "secure");
    public static readonly string MachinePath = Path.Combine(MachineDir, "identity.dat");
    /// SYSTEM and Administrators only, nothing inherited.
    const string MachineDirSddl = "O:BAG:SYD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";

    Identity(byte[] pfx, byte[] key)
    {
        // Schannel needs the private key in a key store, not an ephemeral key,
        // so the PFX is re-imported rather than used straight from CreateSelfSigned.
        Certificate = X509CertificateLoader.LoadPkcs12(pfx, null, X509KeyStorageFlags.UserKeySet);
        Key = key;
        Pin = Auth.SpkiPin(Certificate);
    }

    /// `dir` (tests: --identity-dir) keeps a throwaway identity apart from the
    /// real one, so a test's --write-pairing never exports the real key.
    public static Identity LoadOrCreate(bool regenerate, Action<string> log, string? dir = null)
    {
        string folder = dir ?? Dir, file = Path.Combine(folder, "identity.dat");
        if (!regenerate && File.Exists(file))
        {
            try
            {
                var blob = ProtectedData.Unprotect(File.ReadAllBytes(file), Entropy, DataProtectionScope.CurrentUser);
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
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(file, ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser));
        CryptographicOperations.ZeroMemory(plain);
        log("generated a new host identity (all previously paired devices must re-pair)");
        return new Identity(pfxBytes, keyBytes);
    }

    static Identity FromBlob(byte[] blob)
    {
        int pfxLen = (int)BinaryPrimitives.ReadUInt32BigEndian(blob);
        if (pfxLen <= 0 || 4 + pfxLen + 32 > blob.Length) throw new InvalidDataException("identity blob is malformed");
        var pfx = blob.AsSpan(4, pfxLen).ToArray();
        var key = blob.AsSpan(4 + pfxLen, 32).ToArray();
        return new Identity(pfx, key);
    }

    /// The helper's copy (machine scope). Throws if missing or unreadable.
    public static Identity LoadMachine(string? path = null)
    {
        var blob = ProtectedData.Unprotect(File.ReadAllBytes(path ?? MachinePath), MachineEntropy, DataProtectionScope.LocalMachine);
        try { return FromBlob(blob); }
        finally { CryptographicOperations.ZeroMemory(blob); }
    }

    /// install.ps1's elevated step: copies this user's identity for the
    /// SYSTEM helper. Needs administrator rights (the folder's ACL shuts out
    /// normal users, the user's own unelevated processes included).
    public static void ProvisionMachineCopy(Action<string> log)
    {
        if (!File.Exists(FilePath)) throw new FileNotFoundException("no pairing identity yet; start the host once first", FilePath);
        var blob = ProtectedData.Unprotect(File.ReadAllBytes(FilePath), Entropy, DataProtectionScope.CurrentUser);
        try
        {
            using (FromBlob(blob)) { }   // fails here, not in the helper, if it's damaged
            var sec = new DirectorySecurity();
            sec.SetSecurityDescriptorSddlForm(MachineDirSddl);
            var dir = new DirectoryInfo(MachineDir);
            if (!dir.Exists) dir.Create(sec); else dir.SetAccessControl(sec);
            var tmp = MachinePath + ".new";
            // Never write through something already there (a planted link):
            // delete the name, then create it new.
            File.Delete(tmp);
            using (var f = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                f.Write(ProtectedData.Protect(blob, MachineEntropy, DataProtectionScope.LocalMachine));
            File.Move(tmp, MachinePath, overwrite: true);
            log($"secure-desktop identity written to {MachinePath} (SYSTEM and Administrators only)");
        }
        finally { CryptographicOperations.ZeroMemory(blob); }
    }

    public static bool IsElevated()
    {
        using var id = WindowsIdentity.GetCurrent();
        return new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator);
    }

    public void Dispose() => Certificate.Dispose();
}
