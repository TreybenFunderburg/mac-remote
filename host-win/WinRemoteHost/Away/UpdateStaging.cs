using System.IO;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;

namespace WinRemote.Away;

/// The build side of self-update (README-away.md): the signing key and the
/// staging folder. Run by install.ps1 (key) and tools/stage-update.ps1
/// (staging), as the signed-in user, never elevated.
static class UpdateStaging
{
    public static string SigningDir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "update-signing");
    public static string StagingDir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "WinRemoteHost", "update", "staging");

    /// Makes the signing key if there is none. The private key stays in this
    /// user's profile (this user and SYSTEM only); update-pub.pem is what
    /// install.ps1 gives the service.
    public static int KeyGen(string? dir, Action<string> log)
    {
        dir ??= SigningDir;
        var priv = Path.Combine(dir, "update-key.pem");
        var pub = Path.Combine(dir, "update-pub.pem");
        if (File.Exists(priv) && File.Exists(pub)) { log($"update signing key already present in {dir}"); return 0; }
        Directory.CreateDirectory(dir);
        if (OperatingSystem.IsWindows()) RestrictToUser(dir);
        using var k = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        File.WriteAllText(priv, k.ExportPkcs8PrivateKeyPem());
        File.WriteAllText(pub, k.ExportSubjectPublicKeyInfoPem());
        log($"update signing key made in {dir}");
        return 0;
    }

    /// Puts a published build into the staging folder: old manifest out
    /// first, then files, then manifest.json, and manifest.sig last, so the
    /// service never installs a half-written build.
    public static int Stage(string source, string version, string? keyDir, string? staging, Action<string> log)
    {
        keyDir ??= SigningDir;
        staging ??= StagingDir;
        var privPath = Path.Combine(keyDir, "update-key.pem");
        if (!File.Exists(privPath)) { log($"no signing key in {keyDir}: run install.ps1 once (it makes one)"); return 66; }
        if (!File.Exists(Path.Combine(source, "WinRemoteHost.exe"))) { log($"{source} has no WinRemoteHost.exe"); return 66; }
        if (!Directory.Exists(staging)) { log($"{staging} is missing: run the elevated install once"); return 66; }
        foreach (var f in new[] { "manifest.sig", "manifest.json" })
        {
            var p = Path.Combine(staging, f);
            if (File.Exists(p)) File.Delete(p);
        }
        var files = Path.Combine(staging, "files");
        if (Directory.Exists(files)) Directory.Delete(files, recursive: true);
        Directory.CreateDirectory(files);
        foreach (var src in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
        {
            var info = new FileInfo(src);
            if ((info.Attributes & FileAttributes.ReparsePoint) != 0) continue;
            var rel = Path.GetRelativePath(source, src);
            if (rel.EndsWith(".pdb", StringComparison.OrdinalIgnoreCase)) continue;
            if (!UpdateManifest.SafeRelativePath(rel.Replace('\\', '/'))) { log($"skipped {rel} (name not allowed in an update)"); continue; }
            var dst = Path.Combine(files, rel);
            Directory.CreateDirectory(Path.GetDirectoryName(dst)!);
            File.Copy(src, dst);
        }
        var manifest = UpdateManifest.Build(files, version, DateTime.UtcNow);
        if (UpdateManifest.Parse(manifest, out var err) is null) { log("manifest not valid: " + err); return 65; }
        using var key = ECDsa.Create();
        key.ImportFromPem(File.ReadAllText(privPath));
        File.WriteAllBytes(Path.Combine(staging, "manifest.json"), manifest);
        File.WriteAllText(Path.Combine(staging, "manifest.sig"), UpdateManifest.Sign(manifest, key));
        log($"staged version {version} in {staging}; the WinRemoteSecure service installs it within 30 s");
        return 0;
    }

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    static void RestrictToUser(string dir)
    {
        var di = new DirectoryInfo(dir);
        var sec = new DirectorySecurity();
        sec.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        var me = WindowsIdentity.GetCurrent().User!;
        foreach (var sid in new[] { me, new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null) })
            sec.AddAccessRule(new FileSystemAccessRule(sid, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        sec.SetOwner(me);
        di.SetAccessControl(sec);
    }
}
