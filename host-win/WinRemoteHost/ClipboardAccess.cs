using System.Windows;

namespace WinRemote;

/// The PC's clipboard, text only. WPF's Clipboard needs an STA thread, and the
/// clipboard can be briefly held by another app, so each call runs on its own
/// short-lived STA thread and retries a few times. Contents are never logged.
static class ClipboardAccess
{
    public static string? GetText(Action<string> log)
    {
        string? result = null;
        RunSta(() => { if (Clipboard.ContainsText()) result = Clipboard.GetText(); }, "read", log);
        return result;
    }

    public static bool SetText(string text, Action<string> log) =>
        RunSta(() => Clipboard.SetDataObject(text, copy: true), "write", log);

    static bool RunSta(Action action, string what, Action<string> log)
    {
        bool ok = false;
        var t = new Thread(() =>
        {
            for (int attempt = 0; attempt < 5 && !ok; attempt++)
            {
                try { action(); ok = true; }
                catch (System.Runtime.InteropServices.COMException) { Thread.Sleep(50); }
                catch (Exception e) { log($"clipboard {what} failed: {e.GetType().Name}"); return; }
            }
        }) { IsBackground = true, Name = "clipboard" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        if (!t.Join(3000)) log($"clipboard {what} timed out");
        return ok;
    }
}
