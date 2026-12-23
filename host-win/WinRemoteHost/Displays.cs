using Vortice.DXGI;
using static WinRemote.Win32;

namespace WinRemote;

/// The monitors attached to the desktop, primary first, then left to right.
/// Indexes in DisplayList / SelectDisplay refer to this order.
static partial class Displays
{
    public sealed record Info(string DeviceName, RECT Rect, bool Primary);

    public static List<Info> Enumerate()
    {
        var list = new List<Info>();
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        for (uint a = 0; factory.EnumAdapters1(a, out var adapter).Success; a++)
        {
            using (adapter)
            {
                for (uint o = 0; adapter.EnumOutputs(o, out var output).Success; o++)
                {
                    using (output)
                    {
                        var d = output.Description;
                        if (!d.AttachedToDesktop) continue;
                        if (list.Exists(x => x.DeviceName == d.DeviceName)) continue;   // same output on two adapters
                        var r = new RECT
                        {
                            Left = d.DesktopCoordinates.Left, Top = d.DesktopCoordinates.Top,
                            Right = d.DesktopCoordinates.Right, Bottom = d.DesktopCoordinates.Bottom,
                        };
                        list.Add(new Info(d.DeviceName, r, r.Left == 0 && r.Top == 0));
                    }
                }
            }
        }
        list.Sort((x, y) => x.Primary != y.Primary ? (x.Primary ? -1 : 1)
            : x.Rect.Left != y.Rect.Left ? x.Rect.Left.CompareTo(y.Rect.Left) : x.Rect.Top.CompareTo(y.Rect.Top));
        return list;
    }

    /// DisplayList payload, marking the monitor named `current`.
    public static byte[] Payload(List<Info> list, string current)
    {
        int n = Math.Min(list.Count, 255);
        var b = new byte[2 + 5 * n];
        b[0] = (byte)n;
        b[1] = (byte)Math.Max(0, list.FindIndex(x => x.DeviceName == current));
        for (int i = 0; i < n; i++)
        {
            var r = list[i].Rect;
            System.Buffers.Binary.BinaryPrimitives.WriteUInt16BigEndian(b.AsSpan(2 + 5 * i), (ushort)Math.Clamp(r.Width, 0, 65535));
            System.Buffers.Binary.BinaryPrimitives.WriteUInt16BigEndian(b.AsSpan(4 + 5 * i), (ushort)Math.Clamp(r.Height, 0, 65535));
            b[6 + 5 * i] = (byte)(list[i].Primary ? 1 : 0);
        }
        return b;
    }
}

static partial class Displays
{
    [System.Runtime.InteropServices.LibraryImport("user32.dll")]
    private static partial IntPtr MonitorFromRect(ref RECT rect, uint flags);

    [System.Runtime.InteropServices.LibraryImport("shcore.dll")]
    private static partial int GetDpiForMonitor(IntPtr monitor, int type, out uint dpiX, out uint dpiY);

    /// The taskbar on this monitor: the edge where the work area is smaller
    /// than the monitor, in physical pixels and as a fraction of the monitor's
    /// height (or width, for a side taskbar). Null when there is none or it
    /// auto-hides. Works at any DPI scale: both rectangles are in the same
    /// physical pixels.
    public static (string edge, int px, double frac)? Taskbar(RECT monitor, RECT work)
    {
        int bottom = monitor.Bottom - work.Bottom, top = work.Top - monitor.Top;
        int left = work.Left - monitor.Left, right = monitor.Right - work.Right;
        int h = Math.Max(1, monitor.Height), w = Math.Max(1, monitor.Width);
        if (bottom > 0 && bottom >= Math.Max(top, Math.Max(left, right))) return ("bottom", bottom, (double)bottom / h);
        if (top > 0 && top >= Math.Max(left, right)) return ("top", top, (double)top / h);
        if (left > 0 && left >= right) return ("left", left, (double)left / w);
        if (right > 0) return ("right", right, (double)right / w);
        return null;
    }

    /// DisplayInfo (0x54) for the streamed monitor.
    public static byte[] InfoPayload(int index, RECT rect)
    {
        var r = rect;
        var mon = MonitorFromRect(ref r, 2 /* MONITOR_DEFAULTTONEAREST */);
        var mi = new MONITORINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<MONITORINFO>() };
        object? taskbar = null;
        double scale = 1;
        if (mon != IntPtr.Zero && GetMonitorInfo(mon, ref mi))
        {
            if (Taskbar(mi.rcMonitor, mi.rcWork) is var (edge, px, frac))
                taskbar = new { edge, px, frac = Math.Round(frac, 5) };
            if (GetDpiForMonitor(mon, 0 /* MDT_EFFECTIVE_DPI */, out var dx, out _) == 0 && dx > 0) scale = dx / 96.0;
        }
        return System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new
        {
            display = index, width = rect.Width, height = rect.Height, scale = Math.Round(scale, 3), taskbar,
        });
    }
}

/// The desktop rectangle of the monitor being streamed. Input maps onto it.
static class StreamedMonitor
{
    static readonly object Lock = new();
    static RECT? _rect;

    public static RECT Rect
    {
        get { lock (Lock) return _rect ?? PrimaryMonitorRect(); }
        set { lock (Lock) _rect = value; }
    }
}
