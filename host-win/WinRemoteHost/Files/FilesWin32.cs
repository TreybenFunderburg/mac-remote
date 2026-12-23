using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Media.Imaging;

namespace WinRemote.Files;

/// The Windows pieces of the Files tab: known folders, the Recycle Bin, the
/// WSL trash, image thumbnails and a screenshot of the streamed monitor.
static class FilesWin32
{
    // ------------------------------------------------------------ known folders

    static readonly Guid DownloadsId = new("374DE290-123F-4565-9164-39C4925E467B");

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid rfid, uint flags, IntPtr token, out IntPtr path);

    public static string? Downloads()
    {
        if (SHGetKnownFolderPath(DownloadsId, 0, IntPtr.Zero, out var p) != 0) return null;
        try { return Marshal.PtrToStringUni(p); }
        finally { Marshal.FreeCoTaskMem(p); }
    }

    // ------------------------------------------------------------ Recycle Bin

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct SHFILEOPSTRUCT
    {
        public IntPtr hwnd;
        public uint wFunc;
        public string pFrom;
        public string? pTo;
        public ushort fFlags;
        [MarshalAs(UnmanagedType.Bool)] public bool fAnyOperationsAborted;
        public IntPtr hNameMappings;
        public string? lpszProgressTitle;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHFileOperation(ref SHFILEOPSTRUCT op);

    const uint FO_DELETE = 3;
    const ushort FOF_SILENT = 0x4, FOF_NOCONFIRMATION = 0x10, FOF_ALLOWUNDO = 0x40, FOF_NOERRORUI = 0x400, FOF_NOCONFIRMMKDIR = 0x200;

    /// Moves a file or folder on a local fixed drive to the Recycle Bin. Never
    /// deletes for good: drives without a Recycle Bin are refused first.
    public static void Recycle(string full)
    {
        var root = Path.GetPathRoot(full);
        if (string.IsNullOrEmpty(root) || root.StartsWith(@"\\")) throw new IOException("this folder has no Recycle Bin");
        if (new DriveInfo(root).DriveType != DriveType.Fixed) throw new IOException("this drive has no Recycle Bin");
        var op = new SHFILEOPSTRUCT
        {
            wFunc = FO_DELETE,
            pFrom = full + "\0",   // the marshaller adds the second NUL
            fFlags = (ushort)(FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI | FOF_NOCONFIRMMKDIR),
        };
        int rc = SHFileOperation(ref op);
        if (rc != 0 || op.fAnyOperationsAborted) throw new IOException($"Windows could not move it to the Recycle Bin (error 0x{rc:X})");
        if (File.Exists(full) || Directory.Exists(full)) throw new IOException("it is still there after the move to the Recycle Bin");
    }

    /// WSL has no Recycle Bin: move into ~/.local/share/Trash (the desktop
    /// trash spec), with a .trashinfo saying where it came from.
    /// `homeUnc` is the WSL home through \\wsl.localhost; `wslPath` the item's Linux path.
    public static string TrashWsl(string homeUnc, string full, string wslPath, DateTime localNow)
    {
        if (!FilePaths.IsInside(homeUnc, full, caseSensitive: true)) throw new IOException("only files in the WSL home can go to its trash");
        var files = Path.Combine(homeUnc, ".local", "share", "Trash", "files");
        var info = Path.Combine(homeUnc, ".local", "share", "Trash", "info");
        Directory.CreateDirectory(files);
        Directory.CreateDirectory(info);
        var name = Path.GetFileName(full);
        var target = name;
        for (int n = 2; File.Exists(Path.Combine(files, target)) || Directory.Exists(Path.Combine(files, target)) || File.Exists(Path.Combine(info, target + ".trashinfo")); n++)
            target = $"{Path.GetFileNameWithoutExtension(name)}.{n}{Path.GetExtension(name)}";
        var encoded = string.Join("/", wslPath.Split('/').Select(Uri.EscapeDataString));
        File.WriteAllText(Path.Combine(info, target + ".trashinfo"),
            $"[Trash Info]\nPath={encoded}\nDeletionDate={localNow:yyyy-MM-ddTHH:mm:ss}\n", new UTF8Encoding(false));
        if (Directory.Exists(full)) Directory.Move(full, Path.Combine(files, target));
        else File.Move(full, Path.Combine(files, target));
        return target;
    }

    // ------------------------------------------------------------ thumbnails

    static readonly HashSet<string> ImageExt = new(StringComparer.OrdinalIgnoreCase)
    {
        ".jpg", ".jpeg", ".jpe", ".png", ".gif", ".bmp", ".tif", ".tiff", ".ico", ".heic", ".heif", ".webp", ".jxr", ".wdp", ".dng",
    };

    public static bool IsImage(string name) => ImageExt.Contains(Path.GetExtension(name));

    /// A JPEG no bigger than px x px, decoded at that size (WIC scales while
    /// decoding, so a huge photo never sits in memory at full size). Honors
    /// the EXIF orientation. Runs on its own STA thread.
    public static (byte[] jpeg, int w, int h) Thumbnail(string full, int px)
    {
        (byte[], int, int)? result = null;
        Exception? error = null;
        var t = new Thread(() =>
        {
            try { result = MakeThumbnail(full, px); }
            catch (Exception e) { error = e; }
        }) { IsBackground = true, Name = "thumb" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        if (!t.Join(15_000)) throw new IOException("the picture took too long to read");
        if (error is not null) throw new IOException($"can't read this picture ({error.GetType().Name})");
        return result!.Value;
    }

    static (byte[], int, int) MakeThumbnail(string full, int px)
    {
        int w0, h0;
        ushort orientation = 1;
        using (var fs = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 64 * 1024))
        {
            var dec = BitmapDecoder.Create(fs, BitmapCreateOptions.DelayCreation | BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.None);
            var f = dec.Frames[0];
            w0 = f.PixelWidth; h0 = f.PixelHeight;
            try { if (f.Metadata is BitmapMetadata md && md.GetQuery("System.Photo.Orientation") is ushort o) orientation = o; }
            catch (Exception) { }
        }
        using var fs2 = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 64 * 1024);
        var bi = new BitmapImage();
        bi.BeginInit();
        bi.CacheOption = BitmapCacheOption.OnLoad;
        bi.CreateOptions = BitmapCreateOptions.IgnoreColorProfile;
        if (w0 >= h0) bi.DecodePixelWidth = Math.Min(px, Math.Max(1, w0)); else bi.DecodePixelHeight = Math.Min(px, Math.Max(1, h0));
        bi.StreamSource = fs2;
        bi.EndInit();
        bi.Freeze();
        BitmapSource src = bi;
        double angle = orientation switch { 3 => 180, 6 => 90, 8 => 270, _ => 0 };
        if (angle != 0)
        {
            var tb = new TransformedBitmap(bi, new System.Windows.Media.RotateTransform(angle));
            tb.Freeze();
            src = tb;
        }
        var enc = new JpegBitmapEncoder { QualityLevel = 72 };
        enc.Frames.Add(BitmapFrame.Create(src));
        using var ms = new MemoryStream();
        enc.Save(ms);
        return (ms.ToArray(), src.PixelWidth, src.PixelHeight);
    }

    // ------------------------------------------------------------ screenshot

    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr hwnd);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleBitmap(IntPtr dc, int w, int h);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool BitBlt(IntPtr dst, int x, int y, int w, int h, IntPtr src, int sx, int sy, uint rop);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
    const uint SRCCOPY = 0x00CC0020, CAPTUREBLT = 0x40000000;

    /// A full-resolution PNG of one monitor (desktop pixels, as streamed),
    /// written to `path`. Returns its size in pixels.
    public static (int w, int h) Screenshot(Win32.RECT r, string path)
    {
        int w = r.Right - r.Left, h = r.Bottom - r.Top;
        if (w <= 0 || h <= 0) throw new IOException("no monitor to capture");
        Exception? error = null;
        var t = new Thread(() =>
        {
            IntPtr screen = GetDC(IntPtr.Zero), mem = IntPtr.Zero, bmp = IntPtr.Zero, old = IntPtr.Zero;
            try
            {
                mem = CreateCompatibleDC(screen);
                bmp = CreateCompatibleBitmap(screen, w, h);
                if (mem == IntPtr.Zero || bmp == IntPtr.Zero) throw new IOException("out of GDI memory");
                old = SelectObject(mem, bmp);
                if (!BitBlt(mem, 0, 0, w, h, screen, r.Left, r.Top, SRCCOPY | CAPTUREBLT)) throw new IOException("the screen could not be copied");
                SelectObject(mem, old);
                old = IntPtr.Zero;
                var src = System.Windows.Interop.Imaging.CreateBitmapSourceFromHBitmap(bmp, IntPtr.Zero, System.Windows.Int32Rect.Empty,
                    BitmapSizeOptions.FromEmptyOptions());
                var enc = new PngBitmapEncoder();
                enc.Frames.Add(BitmapFrame.Create(src));
                using var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read);
                enc.Save(fs);
            }
            catch (Exception e) { error = e; }
            finally
            {
                if (old != IntPtr.Zero) SelectObject(mem, old);
                if (bmp != IntPtr.Zero) DeleteObject(bmp);
                if (mem != IntPtr.Zero) DeleteDC(mem);
                ReleaseDC(IntPtr.Zero, screen);
            }
        }) { IsBackground = true, Name = "screenshot" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        if (!t.Join(20_000)) throw new IOException("the screenshot took too long");
        if (error is not null) throw error as IOException ?? new IOException($"screenshot failed ({error.GetType().Name}: {error.Message})");
        return (w, h);
    }

    // ------------------------------------------------------------ clipboard images

    /// The PC clipboard's picture as a PNG at `path`, or false if it has none.
    public static bool ClipboardImageToPng(string path)
    {
        bool ok = false;
        var t = new Thread(() =>
        {
            for (int attempt = 0; attempt < 5 && !ok; attempt++)
            {
                try
                {
                    if (!System.Windows.Clipboard.ContainsImage()) return;
                    var img = System.Windows.Clipboard.GetImage();
                    if (img is null) return;
                    var enc = new PngBitmapEncoder();
                    enc.Frames.Add(BitmapFrame.Create(img));
                    using var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read);
                    enc.Save(fs);
                    ok = true;
                }
                catch (COMException) { Thread.Sleep(50); }
                catch (Exception) { return; }
            }
        }) { IsBackground = true, Name = "clipboard-image" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join(5000);
        return ok;
    }

    /// Puts the picture in `path` on the PC clipboard.
    public static bool ImageToClipboard(string path)
    {
        bool ok = false;
        var t = new Thread(() =>
        {
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                var bi = new BitmapImage();
                bi.BeginInit();
                bi.CacheOption = BitmapCacheOption.OnLoad;
                bi.StreamSource = fs;
                bi.EndInit();
                bi.Freeze();
                for (int attempt = 0; attempt < 5 && !ok; attempt++)
                {
                    try { System.Windows.Clipboard.SetImage(bi); ok = true; }
                    catch (COMException) { Thread.Sleep(50); }
                }
            }
            catch (Exception) { }
        }) { IsBackground = true, Name = "clipboard-image" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join(10_000);
        return ok;
    }
}
