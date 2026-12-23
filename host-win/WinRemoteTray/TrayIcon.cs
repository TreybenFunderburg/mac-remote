// The notification-area icon, on Shell_NotifyIconW directly instead of
// WinForms' NotifyIcon, so every shell call's result is logged: WinForms
// ignores a failed NIM_ADD, which left no way to tell "never added" from
// "added but hidden under ^".
//
// - NIM_ADD, then NIM_SETVERSION 4 (wParam = anchor point, lParam = event).
// - Re-added when Explorer restarts ("TaskbarCreated"), and retried every
//   2 s for a minute when the shell isn't ready yet (logon race).
// - Right-click or keyboard menu key: the tray menu; double-click or
//   single-click select: the default action.

using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace WinRemoteTray;

sealed class TrayIcon : IDisposable
{
    const int WM_APP_TRAY = 0x8000 + 1;   // WM_APP + 1
    const uint NIM_ADD = 0, NIM_MODIFY = 1, NIM_DELETE = 2, NIM_SETVERSION = 4;
    const uint NIF_MESSAGE = 1, NIF_ICON = 2, NIF_TIP = 4, NIF_INFO = 0x10, NIF_SHOWTIP = 0x80;
    const uint NIIF_INFO = 1, NIIF_USER = 4;
    const uint NOTIFYICON_VERSION_4 = 4;
    const int WM_CONTEXTMENU = 0x007B, WM_LBUTTONDBLCLK = 0x0203, NIN_SELECT = 0x0400, NIN_KEYSELECT = 0x0401;
    const uint IconId = 1;

    readonly MessageWindow _window;
    readonly ContextMenuStrip _menu;
    readonly Action<string> _log;
    readonly uint _taskbarCreated;
    Icon _icon;
    string _tip;
    bool _added;
    int _addAttempts;
    System.Windows.Forms.Timer? _retry;

    public event Action? DefaultAction;

    /// True once the shell has accepted the icon.
    public bool Added => _added;

    public TrayIcon(Icon icon, string tip, ContextMenuStrip menu, Action<string> log)
    {
        _icon = icon;
        _tip = Clip(tip, 127);
        _menu = menu;
        _log = log;
        _taskbarCreated = RegisterWindowMessage("TaskbarCreated");
        _window = new MessageWindow(this);
        Add("start");
    }

    public void SetTip(string tip)
    {
        _tip = Clip(tip, 127);
        if (!_added) return;
        var d = NewData(NIF_TIP | NIF_SHOWTIP);
        if (!Shell_NotifyIcon(NIM_MODIFY, ref d)) _log($"Shell_NotifyIcon NIM_MODIFY (tooltip) failed, error {Marshal.GetLastWin32Error()}");
    }

    /// A one-off notification balloon (a toast on Windows 11). Returns false
    /// if the shell refused it (notifications off, or the shell busy).
    public bool ShowBalloon(string title, string text)
    {
        if (!_added) return false;
        // Our own icon in the balloon first; the stock "info" icon if refused.
        foreach (var flags in new[] { NIIF_USER, NIIF_INFO })
        {
            var d = NewData(NIF_INFO);
            d.szInfoTitle = Clip(title, 63);
            d.szInfo = Clip(text, 255);
            d.dwInfoFlags = flags;
            d.hBalloonIcon = flags == NIIF_INFO ? IntPtr.Zero : _icon.Handle;
            if (Shell_NotifyIcon(NIM_MODIFY, ref d))
            {
                _log($"Shell_NotifyIcon NIM_MODIFY (balloon, flags 0x{flags:x}) ok");
                return true;
            }
            _log($"Shell_NotifyIcon NIM_MODIFY (balloon, flags 0x{flags:x}) failed");
        }
        return false;
    }

    /// Where the shell drew the icon, in screen pixels, or null (for example
    /// while it sits in the closed ^ overflow).
    public Rectangle? GetRect()
    {
        var id = new NOTIFYICONIDENTIFIER
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONIDENTIFIER>(), hWnd = _window.Handle, uID = IconId,
        };
        int hr = Shell_NotifyIconGetRect(ref id, out var r);
        if (hr != 0) return null;
        return Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom);
    }

    void Add(string why)
    {
        _addAttempts++;
        var d = NewData(NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP);
        bool ok = Shell_NotifyIcon(NIM_ADD, ref d);
        int err = ok ? 0 : Marshal.GetLastWin32Error();
        if (!ok)
        {
            // An icon left over from a crashed copy of this window: replace it.
            Shell_NotifyIcon(NIM_DELETE, ref d);
            ok = Shell_NotifyIcon(NIM_ADD, ref d);
            if (!ok) err = Marshal.GetLastWin32Error();
        }
        if (ok)
        {
            d.uTimeoutOrVersion = NOTIFYICON_VERSION_4;
            bool v = Shell_NotifyIcon(NIM_SETVERSION, ref d);
            _added = true;
            _retry?.Dispose();
            _retry = null;
            var rect = GetRect();
            _log($"Shell_NotifyIcon NIM_ADD ok ({why}, attempt {_addAttempts}); version 4 {(v ? "ok" : "failed")}; " +
                 (rect is { } rr ? $"icon at {rr.X},{rr.Y} {rr.Width}x{rr.Height}" : "icon has no visible rect (hidden under ^ or shell busy)"));
            return;
        }
        _added = false;
        _log($"Shell_NotifyIcon NIM_ADD failed ({why}, attempt {_addAttempts}), error {err}");
        if (_addAttempts < 30 && _retry is null)
        {
            _retry = new System.Windows.Forms.Timer { Interval = 2000 };
            _retry.Tick += (_, _) => { if (!_added) Add("retry"); };
            _retry.Start();
        }
    }

    NOTIFYICONDATAW NewData(uint flags) => new()
    {
        cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
        hWnd = _window.Handle,
        uID = IconId,
        uFlags = flags,
        uCallbackMessage = WM_APP_TRAY,
        hIcon = _icon.Handle,
        szTip = _tip,
        szInfo = "",
        szInfoTitle = "",
    };

    void OnMessage(ref Message m)
    {
        if (m.Msg == WM_APP_TRAY)
        {
            int evt = (int)(m.LParam.ToInt64() & 0xFFFF);
            switch (evt)
            {
                case WM_CONTEXTMENU:
                    {
                        long wp = m.WParam.ToInt64();
                        var at = new Point((short)(wp & 0xFFFF), (short)((wp >> 16) & 0xFFFF));
                        // The menu closes on a click elsewhere only if our window is foreground.
                        SetForegroundWindow(_window.Handle);
                        _menu.Show(at, ToolStripDropDownDirection.AboveLeft);
                        break;
                    }
                case WM_LBUTTONDBLCLK:
                case NIN_KEYSELECT:
                    DefaultAction?.Invoke();
                    break;
            }
            return;
        }
        if (_taskbarCreated != 0 && m.Msg == (int)_taskbarCreated)
        {
            _added = false;
            _addAttempts = 0;
            Add("Explorer restarted");
        }
    }

    bool _disposed;

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _retry?.Dispose();
        if (_added)
        {
            var d = NewData(0);
            Shell_NotifyIcon(NIM_DELETE, ref d);
            _added = false;
        }
        _window.DestroyHandle();
    }

    static string Clip(string s, int max) => s.Length <= max ? s : s[..max];

    sealed class MessageWindow : NativeWindow
    {
        readonly TrayIcon _owner;
        // A top-level (not message-only) hidden window: message-only windows
        // don't get the TaskbarCreated broadcast.
        public MessageWindow(TrayIcon owner) { _owner = owner; CreateHandle(new CreateParams { Caption = "WinRemoteTray" }); }
        protected override void WndProc(ref Message m)
        {
            _owner.OnMessage(ref m);
            base.WndProc(ref m);
        }
    }

    // MARK: interop

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public int uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szInfo;
        public uint uTimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct NOTIFYICONIDENTIFIER
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public Guid guidItem;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW", SetLastError = true)]
    static extern bool Shell_NotifyIcon(uint message, ref NOTIFYICONDATAW data);

    [DllImport("shell32.dll")]
    static extern int Shell_NotifyIconGetRect(ref NOTIFYICONIDENTIFIER identifier, out RECT iconLocation);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern uint RegisterWindowMessage(string message);

    [DllImport("user32.dll")]
    static extern bool SetForegroundWindow(IntPtr hWnd);
}
