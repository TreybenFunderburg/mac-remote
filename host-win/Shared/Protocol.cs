// Mirror of shared/Protocol.swift. Keep the two in step: every message type,
// payload layout and the framing below must match that file byte for byte.
//
// Wire format: [UInt32 big-endian payload length][UInt8 type][payload bytes].
// Every integer and float32 is big-endian.

using System.IO;
using System.Buffers.Binary;
using System.Text.Json.Serialization;

namespace WinRemote;

public enum MessageType : byte
{
    // client -> host
    Hello = 0x01,
    MouseMove = 0x10,
    MouseDown = 0x11,
    MouseUp = 0x12,
    Scroll = 0x13,
    Key = 0x14,
    Text = 0x15,
    MouseMoveRel = 0x16,
    ScrollPhased = 0x17,
    SetQuality = 0x20,
    // v2, client -> host
    /// [u8 index] into the host's last DisplayList.
    SelectDisplay = 0x21,
    SetQuality2 = 0x22,
    /// Empty. Asks for the PC's clipboard text; answered with ClipboardText.
    ClipboardRequest = 0x23,
    /// UTF-8 text, both directions: host -> client answers ClipboardRequest;
    /// client -> host puts the text on the PC's clipboard.
    ClipboardText = 0x24,
    Pong = 0x25,
    /// Empty. Ctrl+Alt+Del: the host asks its secure-desktop service for
    /// SendSAS (Windows ignores Ctrl+Alt+Del from SendInput). Host-side only so
    /// far; shared/Protocol.swift needs the same case for a client button.
    /// Until then the key bar's Ctrl+Alt (held) + Del does the same.
    SecureAttention = 0x26,

    // host -> client
    /// The PC's monitors, sent after helloOK and after every switch:
    /// [u8 count][u8 current index] then per monitor [u16 width][u16 height]
    /// [u8 flags: bit0 primary], in pixels. The client offers a picker if count > 1.
    DisplayList = 0x0B,
    HelloOK = 0x02,
    HelloFail = 0x03,
    /// H.264 access unit, AVCC framed. First byte: 1 = keyframe, 0 = delta.
    VideoFrame = 0x04,
    /// [u16 spsLen][sps][u16 ppsLen][pps]. Must arrive before any frame.
    VideoConfig = 0x05,
    FocusState = 0x06,
    // v2, host -> client
    /// [u8 version=2][32-byte nonce]
    AuthChallenge = 0x07,
    /// [u8] 1 locked, 2 unlocked, 3 secure desktop, 4 capture lost, 5 displays changed
    HostStatus = 0x08,
    /// [u64 host microseconds][u32 last RTT microseconds][u32 current bitrate bps],
    /// sent every second. The client echoes the first 8 bytes as pong. Also the heartbeat.
    Ping = 0x09,
    /// [f32 nx][f32 ny][u8 visible]: where the PC's pointer is, normalized to the
    /// streamed display. Sent when it moves, at most once per video frame.
    CursorPos = 0x0A,
}

public sealed class HostInfo
{
    [JsonPropertyName("displayWidth")] public int DisplayWidth { get; set; }
    [JsonPropertyName("displayHeight")] public int DisplayHeight { get; set; }
    [JsonPropertyName("hostName")] public string HostName { get; set; } = "";
    // v2 additions; optional on the Swift side, so v1 clients ignore them.
    [JsonPropertyName("os")] public string? Os { get; set; }
    [JsonPropertyName("protocolVersion")] public int? ProtocolVersion { get; set; }
}

public static class ProtocolConstants
{
    public const ushort DefaultPort = 7788;
    public const byte Version2 = 2;
    /// Before authentication the host accepts only `hello`, at most this big.
    public const int MaxPreAuthFrame = 1024;
    /// Same cap as Framing.drain in Protocol.swift.
    public const int MaxFrame = 32 * 1024 * 1024;
}

public static class Framing
{
    public static byte[] Encode(MessageType type, ReadOnlySpan<byte> payload)
    {
        var buf = new byte[5 + payload.Length];
        BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)payload.Length);
        buf[4] = (byte)type;
        payload.CopyTo(buf.AsSpan(5));
        return buf;
    }

    /// Reads one frame. Returns null on a clean end of stream.
    public static async Task<(MessageType type, byte[] payload)?> ReadAsync(
        Stream s, int maxPayload, CancellationToken ct)
    {
        var header = new byte[5];
        if (!await ReadExactAsync(s, header, ct)) return null;
        uint len = BinaryPrimitives.ReadUInt32BigEndian(header);
        if (len > maxPayload) throw new InvalidDataException($"frame of {len} bytes exceeds {maxPayload}");
        var payload = new byte[len];
        if (len > 0 && !await ReadExactAsync(s, payload, ct)) return null;
        return ((MessageType)header[4], payload);
    }

    static async Task<bool> ReadExactAsync(Stream s, byte[] buf, CancellationToken ct)
    {
        int off = 0;
        while (off < buf.Length)
        {
            int n = await s.ReadAsync(buf.AsMemory(off), ct);
            if (n == 0) return false;
            off += n;
        }
        return true;
    }
}
