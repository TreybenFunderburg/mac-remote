using System.IO;
using System.Runtime.InteropServices;

namespace WinRemote;

/// Sub-millisecond sleeps. Thread.Sleep rounds up to the 15.6 ms system tick,
/// which caps a 30 fps loop at about 20 fps. A high-resolution waitable timer
/// is per-wait and changes no system-wide timer setting.
sealed partial class HighResTimer : IDisposable
{
    readonly IntPtr _handle;

    public HighResTimer()
    {
        const uint CREATE_WAITABLE_TIMER_HIGH_RESOLUTION = 0x2;
        const uint TIMER_ALL_ACCESS = 0x1F0003;
        _handle = CreateWaitableTimerExW(IntPtr.Zero, IntPtr.Zero, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
        if (_handle == IntPtr.Zero) throw new InvalidOperationException($"CreateWaitableTimerExW failed: {Marshal.GetLastPInvokeError()}");
    }

    public void Sleep(TimeSpan t)
    {
        long due = -Math.Max(1, t.Ticks);   // relative, in 100 ns units
        if (!SetWaitableTimer(_handle, ref due, 0, IntPtr.Zero, IntPtr.Zero, false)) { Thread.Sleep(t); return; }
        WaitForSingleObject(_handle, 0xFFFFFFFF);
    }

    public void Dispose() => CloseHandle(_handle);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    private static partial IntPtr CreateWaitableTimerExW(IntPtr attrs, IntPtr name, uint flags, uint access);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetWaitableTimer(IntPtr timer, ref long dueTime, int period, IntPtr completion, IntPtr arg,
        [MarshalAs(UnmanagedType.Bool)] bool resume);

    [LibraryImport("kernel32.dll")]
    private static partial uint WaitForSingleObject(IntPtr handle, uint ms);

    [LibraryImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseHandle(IntPtr handle);
}
