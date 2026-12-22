using System.IO;
using System.Windows.Automation;
using static WinRemote.Win32;

namespace WinRemote;

/// Reports whether the focused element accepts typing, so the phone can raise
/// its keyboard (plan 1.5). UI Automation's focus-changed event is system-wide
/// on Windows, so this listens instead of polling like the Mac host; a slow
/// 1 s poll backs the event up, since some apps don't raise it reliably.
///
/// Text input = an Edit; a Document or ComboBox whose Value is writable; or,
/// for legacy Win32 edits that expose little to UIA, a focused thread that
/// owns a system caret. Changes are debounced 150 ms and reported only when
/// the answer changes. Known gaps (same as the Mac): custom-drawn editors and
/// some terminals; the client's manual keyboard button covers those.
sealed class FocusMonitor : IDisposable
{
    public event Action<bool>? Changed;
    public bool? Current { get; private set; }

    readonly Action<string> _log;
    readonly Thread _thread;
    readonly AutoResetEvent _wake = new(false);
    volatile bool _stop;
    AutomationFocusChangedEventHandler? _handler;
    long _dirtyAt;

    public FocusMonitor(Action<string> log)
    {
        _log = log;
        _thread = new Thread(Run) { IsBackground = true, Name = "focus" };
        _thread.SetApartmentState(ApartmentState.MTA);
        _thread.Start();
    }

    void Run()
    {
        try
        {
            _handler = (_, _) =>
            {
                Interlocked.Exchange(ref _dirtyAt, Environment.TickCount64);
                _wake.Set();
            };
            Automation.AddAutomationFocusChangedEventHandler(_handler);
        }
        catch (Exception e) { _log($"focus: UIA event registration failed ({e.Message}); polling only"); }

        long lastPoll = 0;
        while (!_stop)
        {
            _wake.WaitOne(200);
            if (_stop) break;
            long now = Environment.TickCount64;
            long dirty = Interlocked.Read(ref _dirtyAt);
            bool debounced = dirty != 0 && now - dirty >= 150;
            if (!debounced && now - lastPoll < 1000) continue;
            if (debounced) Interlocked.CompareExchange(ref _dirtyAt, 0, dirty);
            lastPoll = now;
            var (isText, why) = Evaluate();
            if (Current != isText)
            {
                Current = isText;
                _log($"focus: textInput={isText} ({why})");
                Changed?.Invoke(isText);
            }
        }
    }

    /// Classifies the focused element. Public for the self-test.
    public static (bool isText, string why) Evaluate()
    {
        try
        {
            var el = AutomationElement.FocusedElement;
            if (el is not null)
            {
                var (t, why) = Classify(el);
                if (t) return (true, why);
                if (CaretInForeground()) return (true, $"{why}; system caret present");
                return (false, why);
            }
        }
        catch (Exception e) when (e is ElementNotAvailableException or InvalidOperationException
                                       or System.Runtime.InteropServices.COMException or TimeoutException)
        {
            if (CaretInForeground()) return (true, "UIA unavailable; system caret present");
            return (false, $"UIA unavailable: {e.GetType().Name}");
        }
        return (false, "no focused element");
    }

    public static (bool, string) Classify(AutomationElement el)
    {
        var ct = el.Current.ControlType;
        bool hasValue = el.TryGetCurrentPattern(ValuePattern.Pattern, out var vp);
        bool writable = hasValue && !((ValuePattern)vp).Current.IsReadOnly;
        string name = ct.ProgrammaticName.Replace("ControlType.", "");
        if (ct == ControlType.Edit)
            return (!hasValue || writable, $"{name}, value {(hasValue ? (writable ? "writable" : "read-only") : "n/a")}");
        if (ct == ControlType.Document || ct == ControlType.ComboBox)
            return (writable, $"{name}, value {(hasValue ? (writable ? "writable" : "read-only") : "n/a")}");
        return (false, name);
    }

    static bool CaretInForeground()
    {
        var fg = GetForegroundWindow();
        if (fg == IntPtr.Zero) return false;
        uint tid = GetWindowThreadProcessId(fg, out _);
        var info = new GUITHREADINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<GUITHREADINFO>() };
        return GetGUIThreadInfo(tid, ref info) && info.hwndCaret != IntPtr.Zero;
    }

    public void Dispose()
    {
        _stop = true;
        _wake.Set();
        _thread.Join(1000);
        try { if (_handler is not null) Automation.RemoveAutomationFocusChangedEventHandler(_handler); } catch { }
    }
}
