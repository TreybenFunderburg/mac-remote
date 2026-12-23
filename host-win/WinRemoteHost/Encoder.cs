using System.IO;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace WinRemote;

/// Hardware H.264 through a Media Foundation encoder MFT (NVIDIA's NVENC-backed
/// MFT on this PC), fed NV12 D3D11 textures zero-copy (plan 1.3).
///
/// Hardware encoder MFTs are asynchronous: they ask for input with
/// METransformNeedInput and announce output with METransformHaveOutput. A
/// dedicated thread pumps those events; ProcessInput is called from the
/// capture thread only against an outstanding NeedInput credit.
sealed class Encoder : IDisposable
{
    public string Name { get; }
    public int Width { get; }
    public int Height { get; }
    public int Fps { get; }

    /// Annex-B access unit, the sample time it was submitted with, and whether
    /// the encoder flagged it as a clean point.
    public event Action<byte[], long, bool>? Output;

    readonly IMFTransform _mft;
    readonly IMFActivate _activate;
    readonly IMFDXGIDeviceManager _devMgr;
    readonly IMFMediaEventGenerator _events;
    readonly IntPtr _codecApi;   // ICodecAPI, called through its vtable (Vortice doesn't wrap it)
    readonly SemaphoreSlim _needInput = new(0, int.MaxValue);
    readonly Thread _eventThread;
    readonly bool _mftProvidesSamples;
    readonly int _outputBufferSize;
    volatile bool _stopping;
    readonly ManualResetEventSlim _drained = new(false);
    readonly IMFSample[] _samples;
    readonly Action<string> _log;
    volatile int _pendingBitrate;

    /// The target bitrate: the last one set, even if no frame has been
    /// submitted since (a still desktop sends nothing).
    public int Bitrate { get { int p = _pendingBitrate; return p != 0 ? p : _appliedBitrate; } private set => _appliedBitrate = value; }
    int _appliedBitrate;

    /// Changes the CBR target; applied before the next frame is submitted.
    public void SetBitrate(int bps) => _pendingBitrate = bps;

    public Encoder(ID3D11Device device, int width, int height, int fps, int bitrate, int poolSize, Action<string> log)
    {
        Width = width; Height = height; Fps = fps; Bitrate = bitrate; _log = log;
        MediaFactory.MFStartup(false).CheckError();

        var reg = new RegisterTypeInfo { GuidMajorType = MF.MediaTypeVideo, GuidSubtype = MF.VideoFormatH264 };
        IMFActivate? chosen = null;
        IMFTransform? mft = null;
        string name = "?";
        using (var coll = MediaFactory.MFTEnumEx(TransformCategoryGuids.VideoEncoder,
                   (uint)(EnumFlag.EnumFlagHardware | EnumFlag.EnumFlagAsyncmft | EnumFlag.EnumFlagSortandfilter),
                   null, reg))
        {
            foreach (var act in coll)
            {
                string n;
                try { n = act.GetString(MF.FriendlyName); } catch { n = "(unnamed)"; }
                log($"hardware H.264 encoder available: {n}");
                // Activate while the collection still holds its references:
                // disposing the collection releases every IMFActivate in it.
                if (chosen is null)
                {
                    mft = act.ActivateObject<IMFTransform>();
                    chosen = act;
                    name = n;
                }
            }
            // Our own reference and wrapper: the collection's wrapper is dead
            // once the collection is disposed.
            if (chosen is not null)
            {
                chosen.AddRef();
                chosen = new IMFActivate(chosen.NativePointer);
            }
        }
        if (chosen is null || mft is null) throw new InvalidOperationException("no hardware H.264 encoder MFT found");
        _activate = chosen;
        Name = name;
        _mft = mft;

        var attrs = _mft.Attributes;
        attrs.Set(MF.TransformAsyncUnlock, 1u);
        attrs.Set(MF.LowLatency, 1u);
        if (attrs.GetUInt32(MF.D3D11Aware, out var aware).Failure || aware == 0)
            throw new InvalidOperationException($"{Name} is not D3D11-aware");

        _devMgr = MediaFactory.MFCreateDXGIDeviceManager();
        _devMgr.ResetDevice(device).CheckError();
        _mft.ProcessMessage(TMessageType.MessageSetD3DManager, (UIntPtr)(ulong)_devMgr.NativePointer);

        // Output type first, then input: encoders require that order.
        using (var outType = MediaFactory.MFCreateMediaType())
        {
            outType.Set(MF.MtMajorType, MF.MediaTypeVideo);
            outType.Set(MF.MtSubtype, MF.VideoFormatH264);
            outType.Set(MF.MtAvgBitrate, (uint)bitrate);
            MediaFactory.MFSetAttributeSize(outType, MF.MtFrameSize, (uint)width, (uint)height);
            MediaFactory.MFSetAttributeRatio(outType, MF.MtFrameRate, (uint)fps, 1);
            MediaFactory.MFSetAttributeRatio(outType, MF.MtPixelAspectRatio, 1, 1);
            outType.Set(MF.MtInterlaceMode, 2u); // progressive
            outType.Set(MF.MtMpeg2Profile, 100u); // High
            _mft.SetOutputType(0, outType, 0);
        }
        using (var inType = MediaFactory.MFCreateMediaType())
        {
            inType.Set(MF.MtMajorType, MF.MediaTypeVideo);
            inType.Set(MF.MtSubtype, MF.VideoFormatNV12);
            MediaFactory.MFSetAttributeSize(inType, MF.MtFrameSize, (uint)width, (uint)height);
            MediaFactory.MFSetAttributeRatio(inType, MF.MtFrameRate, (uint)fps, 1);
            MediaFactory.MFSetAttributeRatio(inType, MF.MtPixelAspectRatio, 1, 1);
            inType.Set(MF.MtInterlaceMode, 2u);
            _mft.SetInputType(0, inType, 0);
        }

        _codecApi = QueryCodecApi(_mft.NativePointer);
        if (_codecApi != IntPtr.Zero)
        {
            void Try(string what, Guid key, uint value, bool asBool = false)
            {
                int hr = SetCodecValue(key, value, asBool);
                if (hr < 0) log($"encoder ignored {what} (0x{hr:X8})");
            }
            Try("low-latency mode", MF.CodecLowLatencyMode, 1, asBool: true);
            Try("CBR rate control", MF.CodecRateControlMode, 0);
            Try("mean bitrate", MF.CodecMeanBitRate, (uint)bitrate);
            Try("GOP size", MF.CodecGopSize, (uint)(fps * 4));   // same as the Mac host
            Try("no B-frames", MF.CodecBPictureCount, 0);
        }
        else log("encoder has no ICodecAPI; using media-type settings only");

        var osi = _mft.GetOutputStreamInfo(0);
        _mftProvidesSamples = (osi.Flags & (0x100 | 0x200)) != 0; // PROVIDES_SAMPLES | CAN_PROVIDE_SAMPLES
        _outputBufferSize = Math.Max(osi.Size, width * height);

        // One reusable sample per capture pool slot.
        _samples = new IMFSample[poolSize];

        _events = _mft.QueryInterface<IMFMediaEventGenerator>();
        _mft.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, UIntPtr.Zero);
        _mft.ProcessMessage(TMessageType.MessageNotifyStartOfStream, UIntPtr.Zero);

        _eventThread = new Thread(EventLoop) { IsBackground = true, Name = "mft-events", Priority = ThreadPriority.AboveNormal };
        _eventThread.Start();
    }

    /// Waits for the encoder to ask for input.
    public bool WaitForInputSlot(int timeoutMs) => _needInput.Wait(timeoutMs);

    /// Gives back a credit taken by WaitForInputSlot but not used.
    public void ReleaseInputSlot() => _needInput.Release();

    /// Call only after WaitForInputSlot returned true.
    public void Submit(ID3D11Texture2D nv12, int slot, long sampleTime, bool forceKeyframe)
    {
        var sample = _samples[slot];
        if (sample is null)
        {
            var buffer = MediaFactory.MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, nv12, 0, false);
            using (var b2 = buffer.QueryInterface<IMF2DBuffer>())
                buffer.CurrentLength = (int)b2.ContiguousLength;
            sample = MediaFactory.MFCreateSample();
            sample.AddBuffer(buffer);
            buffer.Dispose();
            _samples[slot] = sample;
        }
        sample.SampleTime = sampleTime;
        sample.SampleDuration = 10_000_000L / Fps;
        int pb = _pendingBitrate;
        if (pb != 0 && _codecApi != IntPtr.Zero)
        {
            _pendingBitrate = 0;
            int hr = SetCodecValue(MF.CodecMeanBitRate, (uint)pb, false);
            if (hr < 0) _log($"encoder refused a bitrate change (0x{hr:X8})");
            else Bitrate = pb;
        }
        if (forceKeyframe && _codecApi != IntPtr.Zero) SetCodecValue(MF.CodecForceKeyFrame, 1, false);
        _mft.ProcessInput(0, sample, 0);
    }

    void EventLoop()
    {
        try
        {
            while (true)
            {
                using var ev = _events.GetEvent(0);
                int type = (int)ev.EventType;
                switch (type)
                {
                    case 601: // METransformNeedInput
                        _needInput.Release();
                        break;
                    case 602: // METransformHaveOutput
                        DrainOne();
                        break;
                    case 603: // METransformDrainComplete
                        _drained.Set();
                        if (_stopping) return;
                        break;
                }
                if (_stopping && type != 602) { _drained.Set(); return; }
            }
        }
        catch (Exception) when (_stopping) { _drained.Set(); }
        catch (Exception e)
        {
            Console.Error.WriteLine($"[encoder] event loop failed: {e.Message}");
            _drained.Set();
        }
    }

    void DrainOne()
    {
        IMFSample? own = null;
        if (!_mftProvidesSamples)
        {
            own = MediaFactory.MFCreateSample();
            using var mem = MediaFactory.MFCreateMemoryBuffer(_outputBufferSize);
            own.AddBuffer(mem);
        }
        var odb = new OutputDataBuffer { StreamID = 0, Sample = own! };
        var hr = _mft.ProcessOutput(0, 1, ref odb, out _);
        try
        {
            if (hr.Code == unchecked((int)0xC00D6D61)) // MF_E_TRANSFORM_STREAM_CHANGE
            {
                using var t = _mft.GetOutputAvailableType(0, 0);
                _mft.SetOutputType(0, t, 0);
                return;
            }
            if (hr.Failure) { Console.Error.WriteLine($"[encoder] ProcessOutput 0x{hr.Code:X8}"); return; }
            var sample = odb.Sample;
            if (sample is null) return;
            using var buf = sample.ConvertToContiguousBuffer();
            buf.Lock(out var ptr, out _, out var len);
            var bytes = new byte[len];
            Marshal.Copy(ptr, bytes, 0, len);
            buf.Unlock();
            bool clean = sample.GetUInt32(MF.SampleCleanPoint, out var cp).Success && cp != 0;
            Output?.Invoke(bytes, sample.SampleTime, clean);
        }
        finally
        {
            odb.Events?.Dispose();
            if (odb.Sample is not null && !ReferenceEquals(odb.Sample, own)) odb.Sample.Dispose();
            own?.Dispose();
        }
    }

    /// SPS/PPS from the output type, used if the encoder doesn't put them in-band.
    public byte[]? SequenceHeader()
    {
        try
        {
            using var t = _mft.GetOutputCurrentType(0);
            return t.GetBlob(MF.MtMpegSequenceHeader);
        }
        catch { return null; }
    }

    // MARK: ICodecAPI through its vtable

    static IntPtr QueryCodecApi(IntPtr unk)
    {
        var iid = new Guid("901db4c7-31ce-41a2-85dc-8fa0bf41b8da");
        return Marshal.QueryInterface(unk, in iid, out var p) >= 0 ? p : IntPtr.Zero;
    }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    struct Variant
    {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public uint ulVal;
        [FieldOffset(8)] public short boolVal;
    }

    unsafe int SetCodecValue(Guid key, uint value, bool asBool)
    {
        var v = new Variant();
        if (asBool) { v.vt = 11; v.boolVal = (short)(value != 0 ? -1 : 0); } // VT_BOOL
        else { v.vt = 19; v.ulVal = value; }                                 // VT_UI4
        // ICodecAPI vtable: IUnknown (0-2), IsSupported 3, IsModifiable 4,
        // GetParameterRange 5, GetParameterValues 6, GetDefaultValue 7,
        // GetValue 8, SetValue 9.
        var vtbl = *(IntPtr**)_codecApi;
        var setValue = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, Variant*, int>)vtbl[9];
        return setValue(_codecApi, &key, &v);
    }

    public void Dispose()
    {
        _stopping = true;
        try
        {
            _mft.ProcessMessage(TMessageType.MessageNotifyEndOfStream, UIntPtr.Zero);
            _mft.ProcessMessage(TMessageType.MessageCommandDrain, UIntPtr.Zero);
        }
        catch { }
        _drained.Wait(1000);
        try { _mft.ProcessMessage(TMessageType.MessageNotifyEndStreaming, UIntPtr.Zero); } catch { }
        foreach (var s in _samples) s?.Dispose();
        if (_codecApi != IntPtr.Zero) Marshal.Release(_codecApi);
        _activate.ShutdownObject();
        _events.Dispose();
        _mft.Dispose();
        _activate.Dispose();
        _devMgr.Dispose();
        _needInput.Dispose();
    }
}

/// Media Foundation and Codec API GUIDs (mfapi.h, codecapi.h).
static class MF
{
    public static readonly Guid MediaTypeVideo = new("73646976-0000-0010-8000-00AA00389B71");
    public static readonly Guid VideoFormatH264 = new("34363248-0000-0010-8000-00AA00389B71");
    public static readonly Guid VideoFormatNV12 = new("3231564E-0000-0010-8000-00AA00389B71");
    public static readonly Guid MtMajorType = new("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    public static readonly Guid MtSubtype = new("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    public static readonly Guid MtFrameSize = new("1652c33d-d6b2-4012-b834-72030849a37d");
    public static readonly Guid MtFrameRate = new("c459a2e8-3d2c-4e44-b132-fee5156c7bb0");
    public static readonly Guid MtAvgBitrate = new("20332624-fb0d-4d9e-bd0d-cbf6786c102e");
    public static readonly Guid MtInterlaceMode = new("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
    public static readonly Guid MtPixelAspectRatio = new("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6");
    public static readonly Guid MtMpeg2Profile = new("ad76a80b-2d5c-4e0b-b375-64e520137036");
    public static readonly Guid MtMpegSequenceHeader = new("3c036de7-3ad0-4c9e-9216-ee6d6ac21cb3");
    public static readonly Guid TransformAsyncUnlock = new("e5666d6b-3422-4eb6-a421-da7db1f8e207");
    public static readonly Guid LowLatency = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    public static readonly Guid D3D11Aware = new("206b4fc8-fcf9-4c51-afe3-9764369e33a0");
    public static readonly Guid FriendlyName = new("314ffbae-5b41-4c95-9c19-4e7d586face3");
    public static readonly Guid SampleCleanPoint = new("9cdf01d8-a0f0-43ba-b077-eaa06cbd728a");

    public static readonly Guid CodecLowLatencyMode = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    public static readonly Guid CodecRateControlMode = new("1c0608e9-370c-4710-8a58-cb6181c42423");
    public static readonly Guid CodecMeanBitRate = new("f7222374-2144-4815-b550-a37f8e12ee52");
    public static readonly Guid CodecGopSize = new("95f31b26-95a4-41aa-9303-246a7fc6eef1");
    public static readonly Guid CodecBPictureCount = new("8d390aac-dc5c-4200-b57f-814d04babab2");
    public static readonly Guid CodecForceKeyFrame = new("398c1b98-8353-475a-9ef2-8f265d260345");
}
