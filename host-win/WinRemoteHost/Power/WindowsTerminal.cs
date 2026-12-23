using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Windows.Automation;

namespace WinRemote.Power;

/// Windows Terminal: new tabs through wt.exe (argument list, never a joined
/// string), and its tabs through UI Automation. A tab's name is
/// "<status glyph> <session name>" (Claude sets it) or the --title we gave it.
static class WindowsTerminal
{
    public const string WindowClass = "CASCADIA_HOSTING_WINDOW_CLASS";

    /// wt.exe arguments for a new WSL tab running the helper in `mode`
    /// (launch or shell) with a base64 JSON spec. Free text (names, folders,
    /// prompts) travels only inside the base64, so wt's own parsing (";"
    /// separates commands, quotes are re-joined) can't change the command.
    public static List<string> NewTabArgs(string window, string title, string distro, string helperPath, string mode, object spec)
    {
        if (!Catalog.ValidName(title)) throw new ArgumentException("tab title has characters that are not allowed");
        var b64 = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(spec));
        return ["-w", window, "new-tab", "--title", title, "wsl.exe", "-d", distro, "-e", "/usr/bin/python3", helperPath, mode, b64];
    }

    public static void Run(List<string> args, Action<string> log, bool dry)
    {
        if (dry) { log($"[dry-run] wt.exe {string.Join(' ', args.Take(5))} ..."); return; }
        var psi = new ProcessStartInfo("wt.exe") { UseShellExecute = false, CreateNoWindow = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi) ?? throw new InvalidOperationException("wt.exe did not start");
        p.WaitForExit(10_000);
    }

    public sealed record Tab(AutomationElement Window, AutomationElement Item, IntPtr Hwnd, int Index, string Name);

    /// Tab name without Claude's leading status glyph ("✳ name", "◐ name").
    public static string StripGlyph(string tabName)
    {
        if (tabName.Length >= 3 && tabName[1] == ' ' && !char.IsAsciiLetterOrDigit(tabName[0])) return tabName[2..];
        return tabName;
    }

    /// Every Windows Terminal tab whose name (glyph removed) equals `name`.
    public static List<Tab> FindTabs(string name)
    {
        var hits = new List<Tab>();
        var windows = AutomationElement.RootElement.FindAll(TreeScope.Children,
            new PropertyCondition(AutomationElement.ClassNameProperty, WindowClass));
        foreach (AutomationElement w in windows)
        {
            var tabs = w.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
            int i = 0;
            foreach (AutomationElement t in tabs)
            {
                string n = t.Current.Name ?? "";
                if (StripGlyph(n) == name || n == name) hits.Add(new Tab(w, t, new IntPtr(w.Current.NativeWindowHandle), i, n));
                i++;
            }
        }
        return hits;
    }

    public static bool IsSelected(Tab t) =>
        t.Item.TryGetCurrentPattern(SelectionItemPattern.Pattern, out var p) && ((SelectionItemPattern)p).Current.IsSelected;

    /// The terminal area of the window (the selected tab's TermControl).
    static AutomationElement? Terminal(Tab t) =>
        t.Window.FindFirst(TreeScope.Descendants, new PropertyCondition(AutomationElement.ClassNameProperty, "TermControl"));

    /// Keys typed now would reach the terminal, not the tab strip.
    public static bool TerminalHasFocus(Tab t) => Terminal(t)?.Current.HasKeyboardFocus == true;

    /// Selects the tab, brings its window forward and puts the keyboard focus
    /// in the terminal (selecting a tab leaves it on the tab header, where
    /// typed keys do nothing). True when all three stuck.
    public static bool Focus(Tab t)
    {
        if (!t.Item.TryGetCurrentPattern(SelectionItemPattern.Pattern, out var p)) return false;
        ((SelectionItemPattern)p).Select();
        bool fg = PowerWin32.ForceForeground(t.Hwnd);
        Thread.Sleep(80);
        try { Terminal(t)?.SetFocus(); } catch (InvalidOperationException) { }
        Thread.Sleep(80);
        return fg && IsSelected(t) && TerminalHasFocus(t);
    }
}

/// Upright: the focused Windows Terminal window becomes a tall phone-shaped
/// window (centered on its monitor), so a portrait phone shows it at a readable
/// size. Off puts every window it changed back exactly (WINDOWPLACEMENT).
sealed class Upright
{
    readonly Dictionary<IntPtr, PowerWin32.WINDOWPLACEMENT> _saved = new();
    readonly object _lock = new();

    /// The focused window, or (hwnd given) the window that holds a session's tab.
    public object On(double aspect, IntPtr hwnd = default)
    {
        if (hwnd == IntPtr.Zero) hwnd = Win32.GetForegroundWindow();
        if (hwnd == IntPtr.Zero || PowerWin32.ClassName(hwnd) != WindowsTerminal.WindowClass)
            throw new InvalidOperationException("the focused window is not Windows Terminal");
        var wp = new PowerWin32.WINDOWPLACEMENT { length = System.Runtime.InteropServices.Marshal.SizeOf<PowerWin32.WINDOWPLACEMENT>() };
        PowerWin32.GetWindowPlacement(hwnd, ref wp);
        PowerWin32.GetWindowRect(hwnd, out var before);
        lock (_lock) _saved.TryAdd(hwnd, wp);   // keep the first (original) placement
        if (wp.showCmd == PowerWin32.SW_SHOWMAXIMIZED) PowerWin32.ShowWindow(hwnd, PowerWin32.SW_RESTORE);
        var work = PowerWin32.WorkArea(hwnd);
        int h = (int)(work.Height * 0.96);
        int w = Math.Min(work.Width, (int)(h * aspect));
        int x = work.Left + (work.Width - w) / 2, y = work.Top + (work.Height - h) / 2;
        PowerWin32.SetWindowPos(hwnd, IntPtr.Zero, x, y, w, h, PowerWin32.SWP_NOZORDER);
        PowerWin32.GetWindowRect(hwnd, out var after);
        return new { before = Rect(before), after = Rect(after) };
    }

    public object Off()
    {
        List<KeyValuePair<IntPtr, PowerWin32.WINDOWPLACEMENT>> items;
        lock (_lock) { items = _saved.ToList(); _saved.Clear(); }
        if (items.Count == 0) throw new InvalidOperationException("no window to restore");
        var restored = new List<object>();
        foreach (var (hwnd, wp) in items)
        {
            if (!PowerWin32.IsWindow(hwnd)) continue;
            var copy = wp;
            PowerWin32.SetWindowPlacement(hwnd, ref copy);
            PowerWin32.GetWindowRect(hwnd, out var r);
            restored.Add(Rect(r));
        }
        return new { restored };
    }

    static object Rect(Win32.RECT r) => new { x = r.Left, y = r.Top, w = r.Width, h = r.Height };
}
