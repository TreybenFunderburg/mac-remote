using System.Runtime.InteropServices;
using System.Security.Principal;

namespace WinRemote;

/// Desktop and session calls for the secure-desktop path.
static partial class SecureWin32
{
    const uint DESKTOP_READOBJECTS = 0x0001, DESKTOP_CREATEWINDOW = 0x0002, DESKTOP_HOOKCONTROL = 0x0008,
        DESKTOP_JOURNALPLAYBACK = 0x0020, DESKTOP_WRITEOBJECTS = 0x0080, DESKTOP_SWITCHDESKTOP = 0x0100,
        GENERIC_ALL = 0x10000000;
    const int UOI_NAME = 2;

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial IntPtr OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint access);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseDesktop(IntPtr desktop);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetThreadDesktop(IntPtr desktop);

    [LibraryImport("user32.dll", EntryPoint = "GetUserObjectInformationW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool GetUserObjectInformation(IntPtr obj, int index, void* info, uint length, out uint needed);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool ProcessIdToSessionId(uint pid, out uint sessionId);

    [LibraryImport("wtsapi32.dll", EntryPoint = "WTSQuerySessionInformationW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool WTSQuerySessionInformation(IntPtr server, uint sessionId, int infoClass, out IntPtr buffer, out uint bytes);

    [LibraryImport("wtsapi32.dll")]
    private static partial void WTSFreeMemory(IntPtr memory);

    /// The input desktop's name ("Default", "Winlogon", "Screen-saver"), or
    /// null when this process may not open it: a normal user process can't
    /// open Winlogon, so null from the user-level host means "secure desktop".
    public static unsafe string? InputDesktopName()
    {
        var d = OpenInputDesktop(0, false, DESKTOP_READOBJECTS);
        if (d == IntPtr.Zero) return null;
        try
        {
            char* buf = stackalloc char[128];
            if (!GetUserObjectInformation(d, UOI_NAME, buf, 256, out _)) return null;
            return new string(buf);
        }
        finally { CloseDesktop(d); }
    }

    /// Attaches the calling thread to the current input desktop (for SendInput
    /// and Desktop Duplication on the secure desktop). Must be called on a
    /// thread that owns no windows or hooks. Returns the desktop's name, or
    /// null if it couldn't switch.
    public static string? AttachThreadToInputDesktop(Action<string>? log = null)
    {
        uint access = DESKTOP_READOBJECTS | DESKTOP_CREATEWINDOW | DESKTOP_HOOKCONTROL | DESKTOP_JOURNALPLAYBACK |
                      DESKTOP_WRITEOBJECTS | DESKTOP_SWITCHDESKTOP | GENERIC_ALL;
        var d = OpenInputDesktop(0, false, access);
        if (d == IntPtr.Zero)
        {
            log?.Invoke($"OpenInputDesktop failed, error {Marshal.GetLastPInvokeError()}");
            return null;
        }
        if (!SetThreadDesktop(d))
        {
            int err = Marshal.GetLastPInvokeError();
            CloseDesktop(d);
            log?.Invoke($"SetThreadDesktop failed, error {err}");
            return null;
        }
        // The handle stays open while the thread uses the desktop; the OS
        // closes it with the process. One per attach, so attach rarely.
        return InputDesktopName();
    }

    public static uint CurrentSessionId()
    {
        ProcessIdToSessionId((uint)Environment.ProcessId, out var s);
        return s;
    }

    /// The SID of the user signed in to a session, or null (sign-in screen).
    public static string? SessionUserSid(uint sessionId)
    {
        string? user = QueryString(sessionId, 5 /* WTSUserName */);
        if (string.IsNullOrEmpty(user)) return null;
        string? domain = QueryString(sessionId, 7 /* WTSDomainName */);
        try
        {
            var acct = new NTAccount(string.IsNullOrEmpty(domain) ? user : $"{domain}\\{user}");
            return ((SecurityIdentifier)acct.Translate(typeof(SecurityIdentifier))).Value;
        }
        catch { return null; }
    }

    static string? QueryString(uint sessionId, int infoClass)
    {
        if (!WTSQuerySessionInformation(IntPtr.Zero, sessionId, infoClass, out var buf, out _)) return null;
        try { return Marshal.PtrToStringUni(buf); }
        finally { WTSFreeMemory(buf); }
    }

    /// True if the session is locked (Win+L or idle lock), false if not, null
    /// if Windows won't say. Tells the lock screen from a UAC prompt: both are
    /// on the Winlogon desktop.
    public static bool? IsSessionLocked(uint sessionId)
    {
        if (!WTSQuerySessionInformation(IntPtr.Zero, sessionId, 25 /* WTSSessionInfoEx */, out var buf, out var bytes)) return null;
        try
        {
            // WTSINFOEXW: DWORD Level, then the 8-aligned WTSINFOEX_LEVEL1_W
            // { ULONG SessionId; WTS_CONNECTSTATE_CLASS SessionState; LONG SessionFlags; ... }.
            if (bytes < 20 || Marshal.ReadInt32(buf) != 1) return null;
            int flags = Marshal.ReadInt32(buf, 16);
            return flags switch { 0 => true /* WTS_SESSIONSTATE_LOCK */, 1 => false, _ => null };
        }
        finally { WTSFreeMemory(buf); }
    }

    public static bool IsSystem => WindowsIdentity.GetCurrent().User?.Value == SecureConstants.SystemSid;
}
