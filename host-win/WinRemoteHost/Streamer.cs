using System.IO;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;

namespace WinRemote;

/// Capture + encode loop. Emits protocol payloads: videoConfig when SPS/PPS
/// change, videoFrame ([isKey][AVCC]) for every access unit.
sealed class Streamer : IDisposable
{
    public int Width => _capture.Width;
    public int Height => _capture.Height;
    public string EncoderName => _encoder.Name;
    public string OutputName => _capture.OutputName;
    public Win32.RECT DesktopRect => _capture.DesktopRect;

    public event Action<byte[]>? Config;
    public event Action<byte[], bool>? Frame;
    public event Action<string>? Status;
    /// The pointer moved or changed visibility: (visible, nx, ny).
    public event Action<bool, float, float>? PointerMoved;

    /// The encoder's configured frame rate (fixed for this Streamer).
    public int Fps => _fps;
    public int MaxWidth { get; }
    /// Capture rate cap, at most Fps. Lowered while the network is congested
    /// (skipping capture frames is safe; dropping encoded ones is not).
    public int CaptureFps { get => _captureFps; set => _captureFps = Math.Clamp(value, 1, _fps); }
    volatile int _captureFps;
    public int Bitrate => _encoder.Bitrate;
    public void SetBitrate(int bps) => _encoder.SetBitrate(bps);
    (bool, float, float) _lastPointer;

    readonly Capture _capture;
    readonly Encoder _encoder;
    readonly int _fps;
    readonly Thread _thread;
    readonly Action<string> _log;
    volatile bool _stop;
    volatile bool _keyRequested = true;
    byte[]? _sps, _pps;

    // Stats, read by Stats().
    long _framesOut, _bytesOut;
    long _totalSubmitted, _totalOut;   // monotonic, for the idle flush
    readonly ConcurrentDictionary<long, long> _submitTimes = new();
    long _latencyTicksSum, _latencyCount;
    long _maxLatencyTicks;

    readonly bool _constantRate;
    readonly bool _allKeyframes;

    /// constantRate: diagnostic only. Resubmit the last image every frame
    /// interval even when nothing changed, to measure throughput on an idle desktop.
    /// allKeyframes: test only. Every frame is an IDR, so even a still desktop
    /// produces a full-bitrate stream (for congestion tests).
    public Streamer(int fps, int bitrate, int maxWidth, bool constantRate, Action<string> log, bool allKeyframes = false,
        string? display = null)
    {
        _fps = fps;
        _captureFps = fps;
        MaxWidth = maxWidth;
        _constantRate = constantRate || allKeyframes;
        _allKeyframes = allKeyframes;
        _log = log;
        _capture = new Capture(maxWidth, fps, display);
        try
        {
            _encoder = new Encoder(_capture.Device, _capture.Width, _capture.Height, fps, bitrate, 6, log);
        }
        catch
        {
            _capture.Dispose();
            throw;
        }
        _encoder.Output += OnEncoded;
        _thread = new Thread(Loop) { IsBackground = true, Name = "capture", Priority = ThreadPriority.AboveNormal };
        _thread.Start();
    }

    public void RequestKeyframe() => _keyRequested = true;

    void Loop()
    {
        long start = Stopwatch.GetTimestamp();
        long lastSubmit = 0;
        long lastNewImage = 0;
        bool lostReported = false;
        using var timer = new HighResTimer();

        while (!_stop)
        {
            try
            {
                // Cap to the target fps: sleep until the next frame is due, then
                // take whatever the desktop accumulated meanwhile (the primary
                // runs at 239 Hz).
                long now = Stopwatch.GetTimestamp();
                long interval = Stopwatch.Frequency / _captureFps;
                long due = lastSubmit + interval;
                if (now < due)
                {
                    timer.Sleep(TimeSpan.FromTicks((due - now) * TimeSpan.TicksPerSecond / Stopwatch.Frequency));
                    continue;
                }

                if (!_encoder.WaitForInputSlot(100)) continue;

                // Block up to 100 ms for a change; nothing is sent while the
                // screen is still. In constant-rate mode, only poll.
                var r = _capture.Acquire(_constantRate ? 0 : 100);
                now = Stopwatch.GetTimestamp();
                bool submit = false;
                if (r is Capture.AcquireResult.NewImage or Capture.AcquireResult.PointerChanged && _capture.HasImage)
                {
                    submit = true;
                    lastNewImage = now;
                    lostReported = false;
                    var p = _capture.PointerNormalized;
                    if (p != _lastPointer) { _lastPointer = p; PointerMoved?.Invoke(p.visible, p.nx, p.ny); }
                }
                else if (r == Capture.AcquireResult.AccessLost)
                {
                    if (!lostReported) { Status?.Invoke("capture lost (lock screen, UAC, or display change)"); lostReported = true; }
                    // M1: no re-creation yet (M5). Keep the slot for later.
                    ReturnSlot();
                    Thread.Sleep(500);
                    continue;
                }
                else if (_capture.HasImage)
                {
                    // Nothing new on screen. Resubmit the last image when a client
                    // needs a keyframe, or as the idle flush (hardware MFTs can hold
                    // the last frame back until more input arrives).
                    bool encoderBehind = Interlocked.Read(ref _totalSubmitted) > Interlocked.Read(ref _totalOut);
                    bool idleFlush = encoderBehind && now - lastSubmit > Stopwatch.Frequency / 10;
                    submit = _keyRequested || idleFlush || _constantRate;
                }

                if (!submit) { ReturnSlot(); continue; }

                bool key = _keyRequested || _allKeyframes;
                _keyRequested = false;
                var tex = _capture.ConvertNext(out int slot);
                long sampleTime = (now - start) * 10_000_000 / Stopwatch.Frequency;
                _submitTimes[sampleTime] = now;
                Interlocked.Increment(ref _totalSubmitted);
                _encoder.Submit(tex, slot, sampleTime, key);
                lastSubmit = now;
            }
            catch (Exception e) when (!_stop)
            {
                _log($"capture loop error: {e.Message}");
                Thread.Sleep(500);
            }
        }
    }

    // We took a NeedInput credit but aren't using it this round.
    void ReturnSlot() => _encoder.ReleaseInputSlot();

    void OnEncoded(byte[] annexB, long sampleTime, bool cleanPoint)
    {
        if (_submitTimes.TryRemove(sampleTime, out var t0))
        {
            long lat = Stopwatch.GetTimestamp() - t0;
            Interlocked.Add(ref _latencyTicksSum, lat);
            Interlocked.Increment(ref _latencyCount);
            if (lat > _maxLatencyTicks) _maxLatencyTicks = lat;
        }

        var nals = H264.SplitAnnexB(annexB);
        byte[]? sps = null, pps = null;
        bool isKey = false;
        int avccLen = 0;
        foreach (var n in nals)
        {
            switch (H264.NalType(n))
            {
                case 7: sps = n.ToArray(); break;
                case 8: pps = n.ToArray(); break;
                case 9: break;                       // access unit delimiter: dropped
                case 5: isKey = true; avccLen += 4 + n.Count; break;
                default: avccLen += 4 + n.Count; break;
            }
        }
        if (isKey && sps is null && _sps is null)
        {
            // Not in-band: take them from the output media type.
            var hdr = _encoder.SequenceHeader();
            if (hdr is not null)
                foreach (var n in H264.SplitAnnexB(hdr))
                {
                    if (H264.NalType(n) == 7) sps = n.ToArray();
                    else if (H264.NalType(n) == 8) pps = n.ToArray();
                }
        }
        if (sps is not null && pps is not null &&
            (_sps is null || !_sps.AsSpan().SequenceEqual(sps) || !_pps!.AsSpan().SequenceEqual(pps)))
        {
            _sps = sps; _pps = pps;
            Config?.Invoke(H264.ConfigPayload(sps, pps));
        }
        if (avccLen == 0) return;

        var payload = new byte[1 + avccLen];
        payload[0] = (byte)(isKey ? 1 : 0);
        int o = 1;
        foreach (var n in nals)
        {
            int type = H264.NalType(n);
            if (type is 7 or 8 or 9) continue;
            BinaryPrimitives.WriteUInt32BigEndian(payload.AsSpan(o), (uint)n.Count);
            n.AsSpan().CopyTo(payload.AsSpan(o + 4));
            o += 4 + n.Count;
        }
        Interlocked.Increment(ref _framesOut);
        Interlocked.Increment(ref _totalOut);
        Interlocked.Add(ref _bytesOut, payload.Length);
        Frame?.Invoke(payload, isKey);
    }

    public byte[]? CurrentConfig => _sps is null || _pps is null ? null : H264.ConfigPayload(_sps, _pps);

    /// Returns and resets counters: frames, bytes, mean and max encode latency (ms).
    public (long frames, long bytes, double meanMs, double maxMs) TakeStats()
    {
        long f = Interlocked.Exchange(ref _framesOut, 0);
        long b = Interlocked.Exchange(ref _bytesOut, 0);
        long sum = Interlocked.Exchange(ref _latencyTicksSum, 0);
        long cnt = Interlocked.Exchange(ref _latencyCount, 0);
        long max = Interlocked.Exchange(ref _maxLatencyTicks, 0);
        double toMs = 1000.0 / Stopwatch.Frequency;
        return (f, b, cnt > 0 ? sum * toMs / cnt : 0, max * toMs);
    }

    public void Dispose()
    {
        _stop = true;
        _thread.Join(2000);
        try { _encoder.Dispose(); }
        finally { _capture.Dispose(); }
    }
}
