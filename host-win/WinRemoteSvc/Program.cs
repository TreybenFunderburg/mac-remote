// WinRemoteSvc: the WinRemoteSecure Windows service (LocalSystem, starts at
// boot before anyone signs in). It does three things, and logs each:
//
// 1. Keeps one secure-desktop helper (WinRemoteHost.exe --secure-helper, from
//    this service's own folder under Program Files) running as SYSTEM in the
//    active console session, on winsta0\winlogon, so the lock screen, UAC
//    prompts, the Ctrl+Alt+Del screen and the sign-in screen can be seen and
//    used. Started again after it exits (with backoff), and restarted when the
//    console session changes or someone signs in or out.
// 2. Sends the Secure Attention Sequence (SendSAS, Ctrl+Alt+Del) when that
//    helper asks over \\.\pipe\WinRemoteSecure-svc (SYSTEM only; the caller
//    must be the helper process this service started). The helper asks only
//    for a phone that proved the pairing key.
// 3. Away-ready (README-away.md): fixed operations for the signed-in user's
//    host over \\.\pipe\WinRemoteSecure-ops (pause Windows Update up to 35
//    days, the fixed power and Remote Desktop settings, status), and
//    self-update: a build staged in %ProgramData%\WinRemoteHost\update\staging
//    is installed only with a valid signature and matching hashes, and rolled
//    back if the host does not come back within 60 s.
// 4. Nothing else: it opens no network port and reads no user data.
//
// Log: %ProgramData%\WinRemoteHost\logs\secure-service.log.

using System.ServiceProcess;
using WinRemoteSvc;

if (Environment.UserInteractive && !args.Contains("--service"))
{
    Console.Error.WriteLine("WinRemoteSvc is the WinRemoteSecure Windows service; install.ps1 installs it. " +
                            "It isn't meant to be run by hand.");
    return 64;
}
ServiceBase.Run(new SecureService());
return 0;
