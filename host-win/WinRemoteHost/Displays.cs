using Vortice.DXGI;
using static WinRemote.Win32;

namespace WinRemote;

/// The monitors attached to the desktop, primary first, then left to right.
/// Indexes in DisplayList / SelectDisplay refer to this order.
static class Displays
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
