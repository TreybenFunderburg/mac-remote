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
/// M1 limits: the pointer is not composited yet (M2), and capture loss
/// (lock screen, UAC, mode change) is reported, not yet recovered (M5).
sealed class Capture : IDisposable
{
    public ID3D11Device Device { get; }
    public ID3D11DeviceContext Context { get; }
    public int SourceWidth { get; }
    public int SourceHeight { get; }
    public int Width { get; }   // encode size
    public int Height { get; }
    public string OutputName { get; }

    const int PoolSize = 6;

    readonly IDXGIOutputDuplication _dup;
    readonly ID3D11Texture2D _bgra;                 // last captured desktop image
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

    public Capture(int maxWidth, int fps)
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
                if (chosenOutput is null && d.AttachedToDesktop && d.DesktopCoordinates.Left == 0 && d.DesktopCoordinates.Top == 0)
                {
                    chosenOutput = output;
                    chosenAdapter = adapter;
                }
                else output.Dispose();
            }
            if (!ReferenceEquals(chosenAdapter, adapter)) adapter.Dispose();
        }
        if (chosenOutput is null || chosenAdapter is null) throw new InvalidOperationException("no primary monitor found");
        OutputName = chosenOutput.Description.DeviceName;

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

        _inView = _vdev.CreateVideoProcessorInputView(_bgra, _vpEnum, new VideoProcessorInputViewDescription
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

    public enum AcquireResult { NewImage, Timeout, NoImageChange, AccessLost }

    /// Waits up to `timeoutMs` for a desktop update and copies it into the
    /// internal BGRA texture. Pointer-only updates report NoImageChange.
    public AcquireResult Acquire(int timeoutMs)
    {
        var hr = _dup.AcquireNextFrame((uint)timeoutMs, out var info, out var resource);
        if (hr.Code == DXGI_ERROR_WAIT_TIMEOUT) return AcquireResult.Timeout;
        if (hr.Code == DXGI_ERROR_ACCESS_LOST) return AcquireResult.AccessLost;
        hr.CheckError();
        try
        {
            if (info.LastPresentTime == 0) return AcquireResult.NoImageChange;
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

    /// Converts the last captured image to NV12 into the next pool texture.
    public ID3D11Texture2D ConvertNext(out int slot)
    {
        slot = _next;
        _next = (_next + 1) % PoolSize;
        var streams = new[] { new VideoProcessorStream { Enable = true, InputSurface = _inView } };
        _vctx.VideoProcessorBlt(_vp, _outViews[slot], 0, 1, streams).CheckError();
        return _nv12[slot];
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
        _bgra.Dispose();
        _dup.Dispose();
        Context.ClearState();
        Context.Flush();
        Context.Dispose();
        Device.Dispose();
    }
}
