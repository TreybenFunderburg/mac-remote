using System.IO;
using System.Runtime.InteropServices;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.Mathematics;

namespace WinRemote;

/// Desktop Duplication of one monitor, plus a D3D11 video processor that turns
/// the BGRA desktop into NV12 at the encode size on the GPU, so frames never
/// touch the CPU (plan 1.2).
///
/// Desktop Duplication doesn't draw the mouse pointer, so it is composited
/// here: the clean desktop stays in `_bgra`, each submitted frame is
/// `_bgra` copied into `_composed` with the pointer blended over the small
/// region it covers (read back, blended on the CPU, written back). That keeps
/// pointer-only moves cheap and needs no shaders.
///
/// Capture loss (lock screen, UAC, mode change) is reported, not yet
/// recovered (M5).
sealed class Capture : IDisposable
{
    public ID3D11Device Device { get; }
    public ID3D11DeviceContext Context { get; }
    public int SourceWidth { get; }
    public int SourceHeight { get; }
    public int Width { get; }   // encode size
    public int Height { get; }
    public string OutputName { get; }
    /// Where this monitor sits on the virtual desktop, in pixels.
    public Win32.RECT DesktopRect { get; }

    const int PoolSize = 6;

    readonly IDXGIOutputDuplication _dup;
    readonly ID3D11Texture2D _bgra;                 // last captured desktop image, no pointer
    readonly ID3D11Texture2D _composed;             // _bgra + pointer: what gets encoded
    ID3D11Texture2D? _staging;                      // CPU-readable pointer-sized region
    int _stagingW, _stagingH;
    readonly ID3D11VideoDevice _vdev;
    readonly ID3D11VideoContext _vctx;
    readonly ID3D11VideoProcessorEnumerator _vpEnum;
    readonly ID3D11VideoProcessor _vp;
    readonly ID3D11VideoProcessorInputView _inView;
    readonly ID3D11Texture2D[] _nv12 = new ID3D11Texture2D[PoolSize];
    readonly ID3D11VideoProcessorOutputView[] _outViews = new ID3D11VideoProcessorOutputView[PoolSize];
    int _next;

    public bool HasImage { get; private set; }

    const int DXGI_ERROR_WAIT_TIMEOUT = unchecked((int)0x887A0027);
    const int DXGI_ERROR_ACCESS_LOST = unchecked((int)0x887A0026);

    /// display: a DXGI device name (\\.\DISPLAYn) to capture; null or not
    /// found = the primary monitor.
    public Capture(int maxWidth, int fps, string? display = null)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        IDXGIAdapter1? chosenAdapter = null;
        IDXGIOutput? chosenOutput = null;
        for (uint a = 0; factory.EnumAdapters1(a, out var adapter).Success; a++)
        {
            for (uint o = 0; adapter.EnumOutputs(o, out var output).Success; o++)
            {
                var d = output.Description;
                // The primary monitor is the one whose desktop origin is (0,0).
                bool primary = d.AttachedToDesktop && d.DesktopCoordinates.Left == 0 && d.DesktopCoordinates.Top == 0;
                bool named = display is not null && d.AttachedToDesktop && d.DeviceName == display;
                if (named || (primary && chosenOutput is null))
                {
                    if (chosenOutput is not null && !ReferenceEquals(chosenAdapter, adapter)) chosenAdapter?.Dispose();
                    chosenOutput?.Dispose();
                    chosenOutput = output;
                    chosenAdapter = adapter;
                    if (named) display = null;   // found: stop looking
                }
                else output.Dispose();
            }
            if (!ReferenceEquals(chosenAdapter, adapter)) adapter.Dispose();
        }
        if (chosenOutput is null || chosenAdapter is null) throw new InvalidOperationException("no primary monitor found");
        OutputName = chosenOutput.Description.DeviceName;
        var dc = chosenOutput.Description.DesktopCoordinates;
        DesktopRect = new Win32.RECT { Left = dc.Left, Top = dc.Top, Right = dc.Right, Bottom = dc.Bottom };

        D3D11.D3D11CreateDevice(chosenAdapter, DriverType.Unknown,
            DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
            new[] { FeatureLevel.Level_11_1, FeatureLevel.Level_11_0 },
            out ID3D11Device? device, out ID3D11DeviceContext? context).CheckError();
        Device = device!;
        Context = context!;
        chosenAdapter.Dispose();

        // Media Foundation uses the same device from its own threads.
        using (var mt = Device.QueryInterface<ID3D11Multithread>()) mt.SetMultithreadProtected(true);

        using (chosenOutput)
        {
            try
            {
                using var o5 = chosenOutput.QueryInterface<IDXGIOutput5>();
                _dup = o5.DuplicateOutput1(Device, new[] { Format.B8G8R8A8_UNorm });
            }
            catch (SharpGen.Runtime.SharpGenException)
            {
                using var o1 = chosenOutput.QueryInterface<IDXGIOutput1>();
                _dup = o1.DuplicateOutput(Device);
            }
        }

        var mode = _dup.Description.ModeDescription;
        SourceWidth = (int)mode.Width;
        SourceHeight = (int)mode.Height;
        double scale = Math.Min(1.0, (double)maxWidth / SourceWidth);
        Width = (int)Math.Round(SourceWidth * scale) & ~1;
        Height = (int)Math.Round(SourceHeight * scale) & ~1;

        _bgra = Device.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)SourceWidth, Height = (uint)SourceHeight, MipLevels = 1, ArraySize = 1,
            Format = Format.B8G8R8A8_UNorm, SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Default, BindFlags = BindFlags.RenderTarget | BindFlags.ShaderResource,
        });

        _composed = Device.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)SourceWidth, Height = (uint)SourceHeight, MipLevels = 1, ArraySize = 1,
            Format = Format.B8G8R8A8_UNorm, SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Default, BindFlags = BindFlags.RenderTarget | BindFlags.ShaderResource,
        });

        _vdev = Device.QueryInterface<ID3D11VideoDevice>();
        _vctx = Context.QueryInterface<ID3D11VideoContext>();
        _vpEnum = _vdev.CreateVideoProcessorEnumerator(new VideoProcessorContentDescription
        {
            InputFrameFormat = VideoFrameFormat.Progressive,
            InputFrameRate = new Rational((uint)fps, 1), InputWidth = (uint)SourceWidth, InputHeight = (uint)SourceHeight,
            OutputFrameRate = new Rational((uint)fps, 1), OutputWidth = (uint)Width, OutputHeight = (uint)Height,
            Usage = VideoUsage.OptimalSpeed,
        });
        _vp = _vdev.CreateVideoProcessor(_vpEnum, 0);
        _vctx.VideoProcessorSetStreamAutoProcessingMode(_vp, 0, false);
        _vctx.VideoProcessorSetStreamFrameFormat(_vp, 0, VideoFrameFormat.Progressive);

        _inView = _vdev.CreateVideoProcessorInputView(_composed, _vpEnum, new VideoProcessorInputViewDescription
        {
            FourCC = 0, ViewDimension = VideoProcessorInputViewDimension.Texture2D,
            Texture2D = new Texture2DVideoProcessorInputView { MipSlice = 0, ArraySlice = 0 },
        });

        for (int i = 0; i < PoolSize; i++)
        {
            _nv12[i] = Device.CreateTexture2D(new Texture2DDescription
            {
                Width = (uint)Width, Height = (uint)Height, MipLevels = 1, ArraySize = 1,
                Format = Format.NV12, SampleDescription = new SampleDescription(1, 0),
                Usage = ResourceUsage.Default, BindFlags = BindFlags.RenderTarget,
            });
            _outViews[i] = _vdev.CreateVideoProcessorOutputView(_nv12[i], _vpEnum, new VideoProcessorOutputViewDescription
            {
                ViewDimension = VideoProcessorOutputViewDimension.Texture2D,
                Texture2D = new Texture2DVideoProcessorOutputView { MipSlice = 0 },
            });
        }
    }

    public enum AcquireResult { NewImage, PointerChanged, Timeout, NoImageChange, AccessLost }

    // Pointer state from Desktop Duplication.
    bool _ptrVisible;
    int _ptrX, _ptrY;                  // top-left of the shape, output coordinates
    int _ptrW, _ptrH;
    uint[] _ptrColor = [];             // BGRA, straight alpha
    byte[] _ptrMode = [];              // 0 transparent, 1 alpha blend, 2 XOR
    byte[] _shapeBuf = new byte[64 * 1024];

    int _hotX, _hotY;

    public (bool visible, int x, int y) Pointer => (_ptrVisible, _ptrX, _ptrY);

    /// The pointer's hot spot as a fraction of the captured display.
    public (bool visible, float nx, float ny) PointerNormalized =>
        (_ptrVisible, (float)((_ptrX + _hotX) / (double)SourceWidth), (float)((_ptrY + _hotY) / (double)SourceHeight));

    /// Waits up to `timeoutMs` for a desktop or pointer update. A new image is
    /// copied into `_bgra`; pointer-only updates report PointerChanged.
    public AcquireResult Acquire(int timeoutMs)
    {
        var hr = _dup.AcquireNextFrame((uint)timeoutMs, out var info, out var resource);
        if (hr.Code == DXGI_ERROR_WAIT_TIMEOUT) return AcquireResult.Timeout;
        if (hr.Code == DXGI_ERROR_ACCESS_LOST) return AcquireResult.AccessLost;
        hr.CheckError();
        try
        {
            bool pointerChanged = false;
            if (info.LastMouseUpdateTime != 0)
            {
                bool vis = info.PointerPosition.Visible;
                int x = info.PointerPosition.Position.X, y = info.PointerPosition.Position.Y;
                pointerChanged = vis != _ptrVisible || (vis && (x != _ptrX || y != _ptrY));
                _ptrVisible = vis; _ptrX = x; _ptrY = y;
            }
            if (info.PointerShapeBufferSize > 0) { ReadPointerShape(info.PointerShapeBufferSize); pointerChanged = true; }

            if (info.LastPresentTime == 0) return pointerChanged ? AcquireResult.PointerChanged : AcquireResult.NoImageChange;
            using var tex = resource!.QueryInterface<ID3D11Texture2D>();
            Context.CopyResource(_bgra, tex);
            HasImage = true;
            return AcquireResult.NewImage;
        }
        finally
        {
            resource?.Dispose();
            _dup.ReleaseFrame();
        }
    }

    unsafe void ReadPointerShape(uint size)
    {
        if (_shapeBuf.Length < size) _shapeBuf = new byte[size];
        OutduplPointerShapeInfo si;
        fixed (byte* buf = _shapeBuf)
        {
            var hr = _dup.GetFramePointerShape((uint)_shapeBuf.Length, (IntPtr)buf, out _, out si);
            if (hr.Failure) return;
        }
        int w = (int)si.Width, pitch = (int)si.Pitch;
        bool mono = si.Type == 1;                       // DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME
        int h = mono ? (int)si.Height / 2 : (int)si.Height;
        var color = new uint[w * h];
        var mode = new byte[w * h];
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                int i = y * w + x;
                if (mono)
                {
                    int bit = 0x80 >> (x & 7);
                    bool and = (_shapeBuf[y * pitch + x / 8] & bit) != 0;
                    bool xor = (_shapeBuf[(y + h) * pitch + x / 8] & bit) != 0;
                    if (and && !xor) mode[i] = 0;
                    else if (and && xor) { mode[i] = 2; color[i] = 0x00FFFFFF; }       // invert
                    else { mode[i] = 1; color[i] = xor ? 0xFFFFFFFF : 0xFF000000; }   // white / black
                }
                else
                {
                    uint px = BitConverter.ToUInt32(_shapeBuf, y * pitch + x * 4);
                    if (si.Type == 4) // MASKED_COLOR: alpha byte is a mask
                    {
                        if ((px >> 24) == 0) { mode[i] = 1; color[i] = px | 0xFF000000; }
                        else { mode[i] = 2; color[i] = px & 0x00FFFFFF; }
                    }
                    else { mode[i] = (px >> 24) == 0 ? (byte)0 : (byte)1; color[i] = px; } // COLOR
                }
            }
        _ptrW = w; _ptrH = h; _ptrColor = color; _ptrMode = mode;
        _hotX = si.HotSpot.X; _hotY = si.HotSpot.Y;
    }

    /// Builds `_composed` (desktop + pointer) and converts it to NV12 into the
    /// next pool texture.
    public ID3D11Texture2D ConvertNext(out int slot)
    {
        Context.CopyResource(_composed, _bgra);
        if (_ptrVisible && _ptrW > 0) DrawPointer();
        slot = _next;
        _next = (_next + 1) % PoolSize;
        var streams = new[] { new VideoProcessorStream { Enable = true, InputSurface = _inView } };
        _vctx.VideoProcessorBlt(_vp, _outViews[slot], 0, 1, streams).CheckError();
        return _nv12[slot];
    }

    unsafe void DrawPointer()
    {
        int left = Math.Max(0, _ptrX), top = Math.Max(0, _ptrY);
        int right = Math.Min(SourceWidth, _ptrX + _ptrW), bottom = Math.Min(SourceHeight, _ptrY + _ptrH);
        int w = right - left, h = bottom - top;
        if (w <= 0 || h <= 0) return;
        if (_staging is null || _stagingW < w || _stagingH < h)
        {
            _staging?.Dispose();
            _stagingW = Math.Max(w, 64); _stagingH = Math.Max(h, 64);
            _staging = Device.CreateTexture2D(new Texture2DDescription
            {
                Width = (uint)_stagingW, Height = (uint)_stagingH, MipLevels = 1, ArraySize = 1,
                Format = Format.B8G8R8A8_UNorm, SampleDescription = new SampleDescription(1, 0),
                Usage = ResourceUsage.Staging, CPUAccessFlags = CpuAccessFlags.Read | CpuAccessFlags.Write,
            });
        }
        var box = new Box(left, top, 0, right, bottom, 1);
        Context.CopySubresourceRegion(_staging, 0, 0, 0, 0, _bgra, 0, box);
        var map = Context.Map(_staging, 0, MapMode.ReadWrite, Vortice.Direct3D11.MapFlags.None);
        try
        {
            for (int y = 0; y < h; y++)
            {
                uint* row = (uint*)((byte*)map.DataPointer + y * map.RowPitch);
                int sy = top - _ptrY + y;
                for (int x = 0; x < w; x++)
                {
                    int sx = left - _ptrX + x;
                    int i = sy * _ptrW + sx;
                    uint c = _ptrColor[i];
                    switch (_ptrMode[i])
                    {
                        case 1:
                            uint a = c >> 24;
                            if (a == 255) row[x] = c | 0xFF000000;
                            else if (a > 0) row[x] = Blend(row[x], c, a);
                            break;
                        case 2:
                            row[x] = (row[x] ^ c) | 0xFF000000;
                            break;
                    }
                }
            }
        }
        finally { Context.Unmap(_staging, 0); }
        Context.CopySubresourceRegion(_composed, 0, (uint)left, (uint)top, 0, _staging, 0, new Box(0, 0, 0, w, h, 1));
    }

    static uint Blend(uint dst, uint src, uint a)
    {
        uint inv = 255 - a;
        uint b = ((src & 0xFF) * a + (dst & 0xFF) * inv) / 255;
        uint g = (((src >> 8) & 0xFF) * a + ((dst >> 8) & 0xFF) * inv) / 255;
        uint r = (((src >> 16) & 0xFF) * a + ((dst >> 16) & 0xFF) * inv) / 255;
        return 0xFF000000 | (r << 16) | (g << 8) | b;
    }

    public void Dispose()
    {
        foreach (var v in _outViews) v?.Dispose();
        foreach (var t in _nv12) t?.Dispose();
        _inView.Dispose();
        _vp.Dispose();
        _vpEnum.Dispose();
        _vctx.Dispose();
        _vdev.Dispose();
        _staging?.Dispose();
        _composed.Dispose();
        _bgra.Dispose();
        _dup.Dispose();
        Context.ClearState();
        Context.Flush();
        Context.Dispose();
        Device.Dispose();
    }
}
