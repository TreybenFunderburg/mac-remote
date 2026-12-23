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
    /// SendSAS (Windows ignores Ctrl+Alt+Del from SendInput). The client's
    /// key strip sends it (shared/Protocol.swift `secureAttention`); Ctrl+Alt
    /// held + Del does the same.
    SecureAttention = 0x26,
    // Power tools (PLAN-power-tools.md). 0x40-0x5F belong to the host-tools
    // work: client -> host 0x40-0x4F, host -> client 0x50-0x5F. JSON payloads
    // (UTF-8), shapes in PowerProtocol.cs. Accounts work uses 0x60-0x6F.
    /// {"id","action","params",("confirm":true | "nonce","proof")}: run a catalog action.
    ActionRequest = 0x40,
    /// {"id","text"}: input for an interactive action (sign-in codes later).
    ActionInput = 0x41,
    /// {"on":bool,"sections":["status","sessions"]}: push status while on screen.
    StatusSubscribe = 0x42,

    // Accounts (0x60-0x6F). Every payload is UTF-8 JSON except AccountsSubscribe.
    // The JSON shapes are documented in host-win/wsl/README-accounts.md.
    // client -> host (0x60-0x67)
    /// [u8 on]: 1 = send AccountsSnapshot now and whenever it changes; 0 = stop.
    AccountsSubscribe = 0x60,
    /// {id, op, ...}: refresh, setActive, switchAll, answerSuggestion, cancelSwitch,
    /// forceMove, setAutoSwitch, rename, signIn, signInCancel, moves. Answered by AccountsReply.
    AccountsRequest = 0x61,
    /// {signInId, text}: a code pasted on the phone for a running sign-in.
    /// Goes only to the CLI's input; never logged.
    AccountsSignInInput = 0x62,
    // Away-ready (0x70-0x77): push alerts, health, before-trip checklist.
    // JSON payloads; shapes in host-win/README-away.md.
    // client -> host (0x70-0x73)
    /// {token, env, topic, teamId, device}: the phone's APNs device token.
    PushRegister = 0x70,
    /// {"on": bool}: AwaySnapshot now and whenever it changes.
    AwaySubscribe = 0x71,
    /// {quietHours, urgentInQuiet, kinds, tz}: push alert settings.
    AwaySettings = 0x72,
    // host -> client (0x68-0x6F)
    /// The Usage page: accounts per tool, active, best, auto-switch settings,
    /// running switch and sign-ins. {"available": false, "error"} when the
    /// host has no accounts helper.
    AccountsSnapshot = 0x68,
    /// {id, op, ok, result? | error?}. forceMove (it cuts a turn) first gets
    /// {ok:false, needsConfirm:true, nonce, summary}; the phone sends the same
    /// request again with "nonce" and "proof" (ConfirmProof, action
    /// "accounts.forceMove", params provider and sessionId).
    AccountsReply = 0x69,
    /// A switch-all job's progress: {provider, state, to, toLabel, counts, sessions[]}.
    AccountsSwitch = 0x6A,
    /// A sign-in flow: {signInId, provider, account, state, url?, code?, needsInput, expiresAt, error?}.
    AccountsSignIn = 0x6B,
    /// Worth a notification: {provider, kind: preArm|maxed|noTarget|switchSuggested|
    /// switchStarted|switchDone, message, account?, target?, targetLabel?}.
    AccountsAlert = 0x6C,
    // Accounts, wave 3 (0x88-0x8F; host -> client 0x8C-0x8F).
    /// Every live Claude session's Remote Control link and account:
    /// {sessions: [{sessionId, name, status, account, accountLabel,
    /// remoteControl, url}], accounts: [ids]}. Sent on change and on subscribe.
    AccountsRemoteLinks = 0x8C,
    /// The switch log (answer to op "log"): {entries: [{ts, provider, event?,
    /// result?, session?, from?, to?, reason?, ...}]}, newest last.
    AccountsLog = 0x8D,
    /// One line for a banner on the phone after a switch: {provider, kind:
    /// switched|autoSwitching|autoSwitched|switchedBack|switchFailed, to,
    /// toLabel, from?, moved?, canUndo, undoUntil?, message}.
    AccountsBanner = 0x8E,
    // Away-ready, host -> client (0x74-0x77)
    /// {at, health, checklist, push, settings, watchdog, update}.
    AwaySnapshot = 0x74,
    /// {kind, title, body, at}: an alert, for a phone that is connected.
    AwayAlert = 0x75,

    // Files (0x78-0x7F): browse, move files both ways, Send to Claude, PC
    // screenshot. JSON shapes and chunk framing in Shared/FilesProtocol.cs.
    // client -> host
    /// {id, op, ...}: roots, list, search, cancel, thumb, mkdir, rename, delete,
    /// download, close, uploadBegin, uploadFinish, uploadCancel, inbox,
    /// screenshot, clipboardGet. Answered by FilesReply.
    FilesRequest = 0x78,
    /// One upload chunk: [u32 header length][{"up","offset"}][bytes].
    FilesUpload = 0x79,
    /// {dl, offset, length}: the next piece of a download; answered by FilesData.
    FilesRead = 0x7A,
    // host -> client
    /// {id, op, ok, result? | error? | needsConfirm, nonce, summary}.
    FilesReply = 0x7C,
    /// One download chunk: [u32 header length][{"dl","offset","eof"}][bytes].
    FilesData = 0x7D,
    /// {up, have} after each stored upload chunk; {id, op:"search", items[]} while a search runs.
    FilesProgress = 0x7E,
    // Routines (0x80-0x87): client -> host 0x80-0x83, host -> client 0x84-0x87.
    // UTF-8 JSON; shapes in WinRemoteHost/Power/Routines.cs.
    /// {"id","op":"run"|"cancel"|"catalog","routine"?,"params"?,("confirm":true | "nonce","proof")}.
    /// High-risk routines answer needsConfirm first; the proof's action is "routine.<id>".
    RoutineRequest = 0x80,
    /// {"version","routines":[{id,label,summary,symbol,risk,params,steps,available,reason?}],"caps":{...}}
    RoutineCatalog = 0x84,
    /// {"id","routine","label","state","nonce"?,"summary"?,"steps":[{id,label,type,state,detail?,lines?}],"startedAt"?,"finishedAt"?}
    RoutineUpdate = 0x85,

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
    // Power tools, host -> client (see the client -> host block above).
    /// {"version","actions":[...],"quickGrid":[...],"dirs":[...],"accounts":[...],"apps":[...]}
    ActionCatalog = 0x50,
    /// {"at","pc":{...},"disks":[...],"wsl":{...},"alerts":[...]}: full snapshot, sent when it changes.
    StatusSnapshot = 0x51,
    /// {"id","action","state","nonce"?,"summary"?,"lines"?,"result"?,"error"?}
    ActionUpdate = 0x52,
    /// {"at","wsl","claude":[...],"codex":[...]}: live sessions, sent when they change.
    SessionList = 0x53,
    /// {"display","width","height","scale","taskbar":{"edge","px","frac"}|null}:
    /// the streamed monitor's taskbar, sent after every DisplayList, so the
    /// phone's taskbar shelf fits it at any DPI scale.
    DisplayInfo = 0x54,
}

public sealed class HostInfo
{
    [JsonPropertyName("displayWidth")] public int DisplayWidth { get; set; }
    [JsonPropertyName("displayHeight")] public int DisplayHeight { get; set; }
    [JsonPropertyName("hostName")] public string HostName { get; set; } = "";
    // v2 additions; optional on the Swift side, so v1 clients ignore them.
    [JsonPropertyName("os")] public string? Os { get; set; }
    [JsonPropertyName("protocolVersion")] public int? ProtocolVersion { get; set; }
    /// Power tools the host offers, e.g. ["actions","status","sessions"]. Absent
    /// on the Mac host, so the client hides the Control tab there.
    [JsonPropertyName("features")] public List<string>? Features { get; set; }
    /// "control" when this connection is the control channel (no video).
    [JsonPropertyName("channel")] public string? Channel { get; set; }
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
