using System.IO;
using System.Diagnostics;
using System.Windows.Automation;

namespace WinRemote;

/// `--focus-selftest <pid>`: classifies every element of that process's main
/// window with the same rules FocusMonitor uses, without changing focus.
/// Lets the classifier be checked against a window we started ourselves.
static class FocusSelfTest
{
    public static int Run(string pidText)
    {
        var proc = Process.GetProcessById(int.Parse(pidText));
        var hwnd = proc.MainWindowHandle;
        if (hwnd == IntPtr.Zero) { Console.WriteLine("process has no main window"); return 2; }
        var root = AutomationElement.FromHandle(hwnd);
        var all = root.FindAll(TreeScope.Subtree, Condition.TrueCondition);
        foreach (AutomationElement el in all)
        {
            try
            {
                var (isText, why) = FocusMonitor.Classify(el);
                Console.WriteLine($"textInput={isText,-5} {why,-40} name=\"{el.Current.Name}\" id=\"{el.Current.AutomationId}\"");
            }
            catch (Exception e) { Console.WriteLine($"(element unavailable: {e.GetType().Name})"); }
        }
        var (cur, curWhy) = FocusMonitor.Evaluate();
        Console.WriteLine($"currently focused element (not changed by this test): textInput={cur} ({curWhy})");
        return 0;
    }
}
