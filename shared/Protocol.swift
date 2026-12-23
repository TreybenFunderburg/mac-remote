import Foundation

// Wire format: [UInt32 big-endian payload length][UInt8 type][payload bytes]
// Raw TCP over the LAN via Network.framework. No HTTP/WebSocket layer — we own
// both ends, so the handshake and masking a browser would need are dead weight.

public enum MessageType: UInt8 {
    // client -> host
    case hello       = 0x01
    case mouseMove   = 0x10
    case mouseDown   = 0x11
    case mouseUp     = 0x12
    case scroll      = 0x13
    case key         = 0x14
    case text        = 0x15
    /// Relative cursor delta in points: [f32 dx][f32 dy]. Used by trackpad mode,
    /// where the finger drives the cursor by displacement, not position.
    case mouseMoveRel = 0x16
    /// [f32 dx][f32 dy][u8 phase] — phase 1 began, 2 changed, 4 ended.
    /// Phase makes macOS treat it as trackpad scrolling (momentum, rubber-band)
    /// rather than a mouse wheel.
    case scrollPhased = 0x17
    case setQuality  = 0x20
    // v2 (Windows host), client -> host
    /// [u8 index] into the last `displayList`; the host answers with a new
    /// videoConfig, a keyframe and an updated `displayList`.
    case selectDisplay = 0x21
    /// [u32 maxBps][u8 maxFps][u16 maxWidth][u8 flags: bit0 auto]
    case setQuality2 = 0x22
    /// Empty: asks for the PC's clipboard text, answered with `clipboardText`.
    case clipboardRequest = 0x23
    /// UTF-8 text, both directions: host -> client answers `clipboardRequest`;
    /// client -> host puts the text on the PC's clipboard.
    case clipboardText = 0x24
    /// Echo of `ping`: [u64 host microseconds].
    case pong        = 0x25
    /// Empty. Ctrl+Alt+Del: the host asks its secure-desktop service for
    /// SendSAS (Windows ignores Ctrl+Alt+Del sent with SendInput).
    case secureAttention = 0x26
    // Power tools (PLAN-power-tools.md), client -> host. JSON (UTF-8) payloads.
    // 0x40-0x5F belong to the host-tools work; accounts use 0x60-0x6F.
    /// {"id","action","params", ("confirm":true | "nonce","proof")}: run a
    /// catalog action. Medium risk needs "confirm":true (slide to confirm);
    /// high risk needs the Face ID proof (see ConfirmProof).
    case actionRequest = 0x40
    /// {"id","text"}: input for an interactive action.
    case actionInput = 0x41
    /// {"on": Bool, "sections": ["status","sessions"]}: push while on screen.
    case statusSubscribe = 0x42
    // Accounts (0x60-0x6F), client -> host. JSON payloads (see Accounts below).
    /// [u8 on]: 1 = send `accountsSnapshot` now and on every change; 0 = stop.
    case accountsSubscribe = 0x60
    /// `AccountsRequest` JSON; answered by `accountsReply`.
    case accountsRequest = 0x61
    /// {signInId, text}: a code pasted for a running sign-in. Secret.
    case accountsSignInInput = 0x62
    // Away-ready (0x70-0x77), client -> host. JSON payloads; shapes in
    // host-win/README-away.md.
    /// {token, env, topic, teamId, device}: this phone's APNs device token.
    case pushRegister = 0x70
    /// {"on": Bool}: send `awaySnapshot` now and whenever it changes.
    case awaySubscribe = 0x71
    /// {quietHours, urgentInQuiet, kinds, tz}: push alert settings.
    case awaySettings = 0x72
    // Files (0x78-0x7F), client -> host. Sent on the transfer channel (a
    // control connection), so big files never slow the video. Shapes and
    // chunk framing: host-win/Shared/FilesProtocol.cs, client FilesWire.swift.
    /// {id, op, ...} JSON; answered by `filesReply`.
    case filesRequest = 0x78
    /// One upload chunk: [u32 header length][{"up","offset"}][bytes].
    case filesUpload = 0x79
    /// {dl, offset, length}: the next piece of a download (`filesData`).
    case filesRead = 0x7A
    // Routines (0x80-0x87), client -> host 0x80-0x83. JSON payloads (see Routines below).
    /// `RoutineRequestWire`: run, cancel or re-send the catalog. High-risk
    /// routines get needsConfirm first; the proof's action is "routine.<id>".
    case routineRequest = 0x80

    // host -> client
    case helloOK     = 0x02
    case helloFail   = 0x03
    /// H.264 access unit, AVCC framed. First byte: 1 = keyframe, 0 = delta.
    case videoFrame  = 0x04
    /// SPS/PPS parameter sets: [UInt16 spsLen][sps][UInt16 ppsLen][pps].
    /// Must arrive before any frame — the decoder can't build a format
    /// description without them.
    case videoConfig = 0x05
    /// [UInt8 isTextInput] — the Mac's focused element accepts typing, so the
    /// phone should raise its keyboard. Sent only on change.
    case focusState  = 0x06
    // v2 (Windows host), host -> client. Older peers drop these (see drain).
    /// [u8 version=2][32-byte nonce]; answered with `hello`.
    case authChallenge = 0x07
    /// [u8] 1 locked, 2 unlocked, 3 secure desktop, 4 capture lost, 5 displays changed.
    case hostStatus  = 0x08
    /// [u64 host microseconds][u32 last RTT µs][u32 current bitrate bps], every
    /// second; the client echoes the first 8 bytes as `pong`. Also the heartbeat.
    case ping        = 0x09
    /// [f32 nx][f32 ny][u8 visible]: the PC's pointer, normalized to the
    /// streamed display. Sent when it moves, at most once per video frame.
    case cursorPos   = 0x0A
    /// The PC's monitors, after helloOK and after every switch: [u8 count]
    /// [u8 current] then per monitor [u16 width][u16 height][u8 flags: bit0 primary].
    case displayList = 0x0B
    // Power tools, host -> client. JSON (UTF-8) payloads.
    /// {"version","actions":[{id,label,risk,group,params:[...]}],"quickGrid",
    /// "dirs","accounts","apps"}; sent after helloOK when the host has actions.
    case actionCatalog = 0x50
    /// {"at","pc","disks","wsl","tailscale","windowsUpdate","mac","alerts"}:
    /// full snapshot, pushed when it changes while subscribed.
    case statusSnapshot = 0x51
    /// {"id","action","state":"accepted|needsConfirm|progress|done|failed",
    /// "nonce"?,"summary"?,"lines"?,"result"?,"error"?}
    case actionUpdate = 0x52
    /// {"at","wsl":"up|down|restarting","claude":[...],"codex":[...]}: live
    /// sessions, pushed when they change while subscribed.
    case sessionList = 0x53
    /// `DisplayInfoWire`: the streamed monitor's taskbar (edge, pixels,
    /// fraction) and DPI scale, after every `displayList`.
    case displayInfo = 0x54
    // Accounts, host -> client. JSON payloads.
    /// `AccountsSnapshot`: the Usage page.
    case accountsSnapshot = 0x68
    /// `AccountsReply`: the answer to one `accountsRequest`.
    case accountsReply = 0x69
    /// `AccountsSwitch`: a switch-all job's progress.
    case accountsSwitch = 0x6A
    /// `AccountsSignIn`: a sign-in flow (link, device code, state).
    case accountsSignIn = 0x6B
    /// `AccountsAlert`: worth a notification (pre-arm, maxed, suggestion, done).
    case accountsAlert = 0x6C
    // Accounts, wave 3 (0x88-0x8F), host -> client.
    /// `AccountsRemoteLinks`: every live session's Remote Control link and account.
    case accountsRemoteLinks = 0x8C
    /// `AccountsLog`: the switch log (answer to op "log").
    case accountsLog = 0x8D
    /// `AccountsBanner`: one line for a banner after a switch (with Undo).
    case accountsBanner = 0x8E
    // Away-ready, host -> client. JSON payloads (host-win/README-away.md).
    /// {at, health, checklist, push, settings, watchdog, update}.
    case awaySnapshot = 0x74
    /// {kind, title, body, at}: the alert a push just carried, for an open app.
    case awayAlert = 0x75
    // Files, host -> client.
    /// {id, op, ok, result? | error? | needsConfirm, nonce, summary, action}.
    case filesReply = 0x7C
    /// One download chunk: [u32 header length][{"dl","offset","eof"}][bytes].
    case filesData = 0x7D
    /// {up, have} per stored upload chunk; {id, op:"search", items} while searching.
    case filesProgress = 0x7E
    // Routines, host -> client 0x84-0x87. JSON payloads.
    /// `RoutineCatalogWire`: the host's routines (from its routines.json).
    case routineCatalog = 0x84
    /// `RoutineUpdateWire`: a run's live step progress and result.
    case routineUpdate = 0x85
}

/// Bits of hello's u32 clientCaps.
public enum ClientCaps {
    /// Control channel: the host authenticates it but starts no video and
    /// displaces nobody (up to two next to one video connection).
    public static let control: UInt32 = 1
}

public enum MouseButton: UInt8 {
    case left = 0, right = 1
}

public struct HostInfo: Codable {
    public var displayWidth: Int
    public var displayHeight: Int
    public var hostName: String
    /// v2 additions, absent from the Mac host: "windows", and 2.
    public var os: String?
    public var protocolVersion: Int?
    /// Power tools the host offers, e.g. ["actions","status","sessions"].
    /// Absent on the Mac host: hide the Control tab.
    public var features: [String]?
    /// "control" when this connection is the control channel.
    public var channel: String?
    public init(displayWidth: Int, displayHeight: Int, hostName: String,
                os: String? = nil, protocolVersion: Int? = nil,
                features: [String]? = nil, channel: String? = nil) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.hostName = hostName
        self.os = os
        self.protocolVersion = protocolVersion
        self.features = features
        self.channel = channel
    }
}

#if canImport(CryptoKit)
import CryptoKit

/// Face ID proof for high-risk actions. Mirror of host-win/Shared/PowerProtocol.cs.
/// confirmKey = HKDF-SHA256(pairing key, no salt, info "cwb-confirm", 32 bytes).
/// The app keeps it in its own Keychain item with SecAccessControl
/// (.biometryCurrentSet or .devicePasscode) and reads it only with the
/// LAContext the user just passed Face ID on (client ConfirmKeyStore).
/// proof = HMAC-SHA256(confirmKey, message) where
/// message = "cwb-confirm-v1" 0x00 || nonce || lp(id) || lp(action) ||
/// lp(key) || lp(value) per param, keys sorted by byte value, and
/// lp = u32 big-endian length + UTF-8. Values: strings as is, integers in
/// decimal, booleans "true"/"false"; nil values are left out.
public enum ConfirmProof {
    public static func deriveKey(pairingKey: Data) -> Data {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pairingKey),
                                       info: Data("cwb-confirm".utf8), outputByteCount: 32)
        return k.withUnsafeBytes { Data($0) }
    }

    public static func message(nonce: Data, id: String, action: String, params: [String: String]) -> Data {
        var m = Data("cwb-confirm-v1".utf8)
        m.append(0)
        m.append(nonce)
        func lp(_ s: String) {
            let b = Data(s.utf8)
            m.append(Data.from(u32: UInt32(b.count)))
            m.append(b)
        }
        lp(id)
        lp(action)
        for key in params.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            lp(key)
            lp(params[key]!)
        }
        return m
    }

    public static func proof(confirmKey: Data, nonce: Data, id: String, action: String,
                             params: [String: String]) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: message(nonce: nonce, id: id, action: action, params: params),
                                                  using: SymmetricKey(data: confirmKey))
        return Data(mac)
    }
}
#endif

public let serviceType = "_macremote._tcp"
public let defaultPort: UInt16 = 7788

// MARK: - Framing

public enum Framing {
    public static func encode(_ type: MessageType, _ payload: Data = Data()) -> Data {
        var out = Data(capacity: payload.count + 5)
        let len = UInt32(payload.count)
        out.append(UInt8(truncatingIfNeeded: len >> 24))
        out.append(UInt8(truncatingIfNeeded: len >> 16))
        out.append(UInt8(truncatingIfNeeded: len >> 8))
        out.append(UInt8(truncatingIfNeeded: len))
        out.append(type.rawValue)
        out.append(payload)
        return out
    }

    /// Pulls as many complete frames as possible out of `buffer`, consuming them.
    /// Returns the decoded frames; leaves any partial frame in the buffer.
    public static func drain(_ buffer: inout Data) -> [(MessageType, Data)] {
        var frames: [(MessageType, Data)] = []
        while true {
            guard buffer.count >= 5 else { break }
            let b = buffer.startIndex
            let len = UInt32(buffer[b]) << 24 | UInt32(buffer[b + 1]) << 16
                    | UInt32(buffer[b + 2]) << 8 | UInt32(buffer[b + 3])
            let total = 5 + Int(len)
            // Guard against a malformed/hostile length driving unbounded buffering.
            guard len <= 32 * 1024 * 1024 else {
                buffer.removeAll()
                break
            }
            guard buffer.count >= total else { break }
            let rawType = buffer[buffer.startIndex + 4]
            let payload = buffer.subdata(in: (buffer.startIndex + 5)..<(buffer.startIndex + total))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + total))
            if let t = MessageType(rawValue: rawType) {
                frames.append((t, payload))
            }
            // Unknown types are dropped, not fatal — lets us add messages later.
        }
        return frames
    }
}

// MARK: - Payload helpers

public extension Data {
    func u8(_ offset: Int) -> UInt8 {
        guard offset < count else { return 0 }
        return self[startIndex + offset]
    }

    func u16(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        let i = startIndex + offset
        return UInt16(self[i]) << 8 | UInt16(self[i + 1])
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16
             | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func f32(_ offset: Int) -> Float {
        Float(bitPattern: u32(offset))
    }

    static func from(u16 value: UInt16) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 8),
              UInt8(truncatingIfNeeded: value)])
    }

    static func from(u32 value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24),
              UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8),
              UInt8(truncatingIfNeeded: value)])
    }

    static func from(f32 value: Float) -> Data {
        from(u32: value.bitPattern)
    }
}

// MARK: - Lenient JSON
//
// The control messages come from a host that can be newer than this app.
// Unknown keys are ignored; a missing or odd field takes a default; one bad
// item in a list is dropped, never the whole list.

/// Any JSON value (action results, reply results).
public enum JSONValue: Codable, Hashable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { self = .null }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n):
            if n == n.rounded(), abs(n) < 9e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }

    public subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var double: Double? { if case .number(let n) = self { return n }; return nil }
    public var int: Int? { double.map { Int($0) } }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
}

/// Decodes each element on its own and drops the ones that fail.
public struct Lossy<T: Decodable>: Decodable {
    public var items: [T]
    public init(_ items: [T] = []) { self.items = items }
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [T] = []
        while !c.isAtEnd {
            if let v = try? c.decode(T.self) { out.append(v) }
            else { _ = try? c.decode(JSONValue.self) }
        }
        items = out
    }
}

public extension KeyedDecodingContainer {
    /// The value, or `fallback` when it is missing, null or another type.
    func soft<T: Decodable>(_ key: Key, _ fallback: T) -> T { ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback }
    func soft<T: Decodable>(_ key: Key) -> T? { (try? decodeIfPresent(T.self, forKey: key)) ?? nil }
    /// A number sent as a number or a numeric string.
    func softDouble(_ key: Key) -> Double? {
        if let d: Double = soft(key) { return d }
        if let s: String = soft(key) { return Double(s) }
        return nil
    }
    func lossy<T: Decodable>(_ key: Key) -> [T] { (soft(key) as Lossy<T>?)?.items ?? [] }
}

/// A key for any JSON object.
public struct AnyKey: CodingKey {
    public var stringValue: String
    public var intValue: Int? { nil }
    public init(_ s: String) { stringValue = s }
    public init?(stringValue: String) { self.stringValue = stringValue }
    public init?(intValue: Int) { return nil }
}

// MARK: - Power tools (0x40-0x5F)
//
// JSON shapes of the Windows host's power-tools messages
// (host-win/WinRemoteHost/Power, host-win/wsl/cwb-remote). Field names here
// are the wire names.

public struct PowerParam: Decodable, Hashable {
    public var name: String
    /// text, int, bool, enum, dirRef, sessionRef, accountRef, appRef
    public var type: String
    public var required: Bool
    public var maxLen: Int?
    public var min: Int64?
    public var max: Int64?
    public var options: [String]?
    public init(name: String, type: String, required: Bool = true, maxLen: Int? = nil, min: Int64? = nil,
                max: Int64? = nil, options: [String]? = nil) {
        self.name = name; self.type = type; self.required = required; self.maxLen = maxLen
        self.min = min; self.max = max; self.options = options
    }
    enum CodingKeys: String, CodingKey { case name, type, required, maxLen, min, max, options }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = c.soft(.type, "text")
        required = c.soft(.required, false)
        maxLen = c.soft(.maxLen); min = c.soft(.min); max = c.soft(.max); options = c.soft(.options)
    }
}

public struct PowerAction: Decodable, Hashable {
    public var id: String
    public var label: String
    /// sessions, screen, wsl, pc, power, status (unknown groups are shown under "More")
    public var group: String
    /// low, medium, high (anything else is treated as high)
    public var risk: String
    public var params: [PowerParam]
    public init(id: String, label: String, group: String, risk: String, params: [PowerParam] = []) {
        self.id = id; self.label = label; self.group = group; self.risk = risk; self.params = params
    }
    enum CodingKeys: String, CodingKey { case id, label, group, risk, params }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id)
        group = c.soft(.group, "more")
        risk = c.soft(.risk, "high")
        params = c.lossy(.params)
    }
}

public struct PowerNamed: Decodable, Hashable {
    public var id: String
    public var label: String
    public var path: String?
    public var provider: String?
    public init(id: String, label: String, path: String? = nil, provider: String? = nil) {
        self.id = id; self.label = label; self.path = path; self.provider = provider
    }
    enum CodingKeys: String, CodingKey { case id, label, path, provider }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id); path = c.soft(.path); provider = c.soft(.provider)
    }
}

/// 0x50 actionCatalog.
public struct PowerCatalog: Decodable {
    public var version: Int
    public var actions: [PowerAction]
    public var quickGrid: [String]
    public var dirs: [PowerNamed]
    /// The Claude config roots the host can start sessions on.
    public var accounts: [PowerNamed]
    public var apps: [PowerNamed]
    enum CodingKeys: String, CodingKey { case version, actions, quickGrid, dirs, accounts, apps }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.soft(.version, 1)
        actions = c.lossy(.actions); quickGrid = c.soft(.quickGrid, [])
        dirs = c.lossy(.dirs); accounts = c.lossy(.accounts); apps = c.lossy(.apps)
    }
}

public struct WireLastLine: Decodable, Hashable { public var role: String?; public var text: String? }

public struct WireChoice: Decodable, Hashable {
    public var n: Int
    public var label: String
    enum CodingKeys: String, CodingKey { case n, label }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = try c.decode(Int.self, forKey: .n); label = c.soft(.label, "")
    }
}

/// What a waiting session asks: the pending tool call (transcript) and, for
/// tmux sessions, the numbered options read from the screen.
public struct WirePending: Decodable, Hashable {
    public var tool: String?
    public var preview: String?
    public var question: String?
    public var questionCount: Int?
    public var options: [String]
    public var choices: [WireChoice]
    enum CodingKeys: String, CodingKey { case tool, preview, question, questionCount, options, choices }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = c.soft(.tool); preview = c.soft(.preview); question = c.soft(.question)
        questionCount = c.soft(.questionCount); options = c.lossy(.options); choices = c.lossy(.choices)
    }
}

/// One live Claude session (registry record + transcript facts).
public struct WireClaudeSession: Decodable, Hashable {
    /// "pid:procStart": what actions take as `session`.
    public var ref: String
    public var pid: Int?
    public var procStart: String?
    public var sessionId: String
    public var cwd: String?
    public var name: String
    /// busy, idle, shell, waiting, unknown, or a value a newer CLI added.
    public var status: String
    /// Epoch milliseconds; `claude.answer` sends it back as `statusAt`.
    public var statusUpdatedAt: Int64?
    /// "permission prompt", "input needed", ...
    public var waitingFor: String?
    public var startedAt: Int64?
    /// The account label from the host's config.
    public var account: String?
    public var remoteControl: Bool
    public var tmux: Bool
    public var lastLine: WireLastLine?
    public var pending: WirePending?
    /// Reopened by the WSL restart (false = its id is in ~/.cwb/reopen-skip.tsv).
    /// Nil from hosts that don't say.
    public var reopen: Bool?
    enum CodingKeys: String, CodingKey {
        case ref, pid, procStart, sessionId, cwd, name, status, statusUpdatedAt, waitingFor, startedAt, account,
             remoteControl, tmux, lastLine, pending, reopen
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(String.self, forKey: .ref)
        pid = c.soft(.pid)
        if let s: String = c.soft(.procStart) { procStart = s } else if let n: Int64 = c.soft(.procStart) { procStart = String(n) }
        sessionId = c.soft(.sessionId, ref)
        cwd = c.soft(.cwd); name = c.soft(.name, ""); status = c.soft(.status, "unknown")
        statusUpdatedAt = c.soft(.statusUpdatedAt); waitingFor = c.soft(.waitingFor); startedAt = c.soft(.startedAt)
        account = c.soft(.account); remoteControl = c.soft(.remoteControl, false); tmux = c.soft(.tmux, false)
        lastLine = c.soft(.lastLine); pending = c.soft(.pending); reopen = c.soft(.reopen)
    }
}

public struct WireCodexSession: Decodable, Hashable {
    public var ref: String
    public var pid: Int?
    public var sessionId: String?
    public var cwd: String?
    public var account: String?
    public var status: String
    enum CodingKeys: String, CodingKey { case ref, pid, sessionId, cwd, account, status }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(String.self, forKey: .ref)
        pid = c.soft(.pid); sessionId = c.soft(.sessionId); cwd = c.soft(.cwd); account = c.soft(.account)
        status = c.soft(.status, "unknown")
    }
}

/// 0x53 sessionList.
public struct SessionListWire: Decodable {
    /// up, down, restarting, off
    public var wsl: String
    public var claude: [WireClaudeSession]
    public var codex: [WireCodexSession]
    enum CodingKeys: String, CodingKey { case wsl, claude, codex }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        wsl = c.soft(.wsl, "unknown"); claude = c.lossy(.claude); codex = c.lossy(.codex)
    }
}

/// 0x51 statusSnapshot. Every part is optional: a partial snapshot still renders.
public struct StatusSnapshotWire: Decodable {
    public struct PC: Decodable {
        public var name: String?; public var locked: Bool?
        public var uptimeSeconds: Double?; public var idleSeconds: Double?; public var cpuPercent: Double?
        public var ramUsedBytes: Double?; public var ramTotalBytes: Double?
    }
    public struct GPU: Decodable {
        public var utilPercent: Double?; public var vramUsedMB: Double?; public var vramTotalMB: Double?; public var tempC: Double?
    }
    public struct Disk: Decodable { public var drive: String?; public var freeBytes: Double?; public var totalBytes: Double? }
    public struct WSLStats: Decodable {
        public var rootFreeBytes: Double?; public var rootTotalBytes: Double?
        public var memTotalBytes: Double?; public var memAvailableBytes: Double?
        public var sliceMemoryCurrent: Double?; public var mode: String?
    }
    public struct WSL: Decodable { public var state: String?; public var stats: WSLStats? }
    public struct Tailscale: Decodable { public var backendState: String?; public var online: Bool?; public var keyExpiry: String? }
    public struct WindowsUpdate: Decodable { public var rebootRequired: Bool?; public var pausedUntil: String? }

    public var pc: PC?
    public var gpu: GPU?
    public var disks: [Disk]
    public var wsl: WSL?
    public var storageOk: Bool?
    public var tailscale: Tailscale?
    public var windowsUpdate: WindowsUpdate?
    public var mac: JSONValue?
    public var alerts: [String]
    enum CodingKeys: String, CodingKey { case pc, gpu, disks, wsl, storageOk, tailscale, windowsUpdate, mac, alerts }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pc = c.soft(.pc); gpu = c.soft(.gpu); disks = c.lossy(.disks); wsl = c.soft(.wsl); storageOk = c.soft(.storageOk)
        tailscale = c.soft(.tailscale); windowsUpdate = c.soft(.windowsUpdate); mac = c.soft(.mac); alerts = c.lossy(.alerts)
    }
}

/// 0x52 actionUpdate.
public struct ActionUpdateWire: Decodable {
    public var id: String?
    public var action: String?
    /// accepted, needsConfirm, progress, done, failed
    public var state: String
    /// needsConfirm: 64 hex digits for the Face ID proof.
    public var nonce: String?
    public var summary: String?
    public var lines: [String]
    public var result: JSONValue?
    public var error: String?
    enum CodingKeys: String, CodingKey { case id, action, state, nonce, summary, lines, result, error }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.soft(.id); action = c.soft(.action); state = c.soft(.state, "failed"); nonce = c.soft(.nonce)
        summary = c.soft(.summary); lines = c.lossy(.lines); result = c.soft(.result); error = c.soft(.error)
    }
}

/// 0x40 actionRequest. Medium risk sends `confirm: true` (slide to
/// confirm); high risk first gets needsConfirm and then sends the same id,
/// action and params with `nonce` and `proof` (ConfirmProof).
public struct ActionRequestWire: Encodable, Equatable {
    public var id: String
    public var action: String
    public var params: [String: JSONValue]
    public var confirm: Bool?
    public var nonce: String?
    public var proof: String?
    public init(id: String = UUID().uuidString, action: String, params: [String: JSONValue] = [:],
                confirm: Bool? = nil, nonce: String? = nil, proof: String? = nil) {
        self.id = id; self.action = action; self.params = params; self.confirm = confirm; self.nonce = nonce; self.proof = proof
    }

    /// The params as the proof covers them: strings as is, whole numbers in
    /// decimal, booleans "true"/"false", nulls left out.
    public var canonicalParams: [String: String] {
        var out: [String: String] = [:]
        for (k, v) in params {
            switch v {
            case .string(let s): out[k] = s
            case .bool(let b): out[k] = b ? "true" : "false"
            case .number(let n):
                // Whole numbers only (the host refuses to confirm fractions);
                // never trap on NaN, infinity or a value past Int64.
                if n.isFinite, n == n.rounded(), abs(n) < 9.2e18 { out[k] = String(Int64(n)) } else { out[k] = String(n) }
            default: break
            }
        }
        return out
    }
}

/// 0x42 statusSubscribe.
public struct StatusSubscribeWire: Encodable {
    public var on: Bool
    public var sections: [String]
    public init(on: Bool, sections: [String] = ["status", "sessions"]) { self.on = on; self.sections = sections }
}

/// 0x54 displayInfo.
public struct DisplayInfoWire: Decodable, Equatable {
    public struct Taskbar: Decodable, Equatable {
        /// bottom, top, left, right
        public var edge: String
        public var px: Int
        /// Of the monitor's height (bottom/top) or width (left/right).
        public var frac: Double
    }
    public var display: Int
    public var width: Int
    public var height: Int
    public var scale: Double
    /// nil when the taskbar auto-hides.
    public var taskbar: Taskbar?
    enum CodingKeys: String, CodingKey { case display, width, height, scale, taskbar }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        display = c.soft(.display, 0); width = c.soft(.width, 0); height = c.soft(.height, 0)
        scale = c.soft(.scale, 1); taskbar = c.soft(.taskbar)
    }
}

public enum PowerWire {
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    public static func request(_ r: ActionRequestWire) -> Data {
        Framing.encode(.actionRequest, (try? encoder.encode(r)) ?? Data())
    }
    public static func subscribe(_ on: Bool) -> Data {
        Framing.encode(.statusSubscribe, (try? encoder.encode(StatusSubscribeWire(on: on))) ?? Data())
    }
    public static func decode<T: Decodable>(_ type: T.Type, _ payload: Data) -> T? {
        try? JSONDecoder().decode(T.self, from: payload)
    }
    /// The message types this group uses (power tools, accounts, displayInfo,
    /// and the wave-3 ranges 0x70-0x8F). Files (0x78-0x7F) are not among
    /// them: they run on their own transfer connection, never the Pit Wall's.
    public static func isControl(_ raw: UInt8) -> Bool {
        (0x40...0x8F).contains(raw) && !(0x78...0x7F).contains(raw)
    }
}

// MARK: - Accounts (0x60-0x6F)
//
// JSON shapes for the accounts messages. The Windows host forwards them from
// its WSL helper (host-win/wsl/README-accounts.md). Labels are "Claude 1",
// "Codex 2" and so on from the host's config; no email ever arrives here.
// Unknown keys are ignored, missing fields take defaults, a bad card is
// dropped alone (a new chip or status from a newer helper is just a string).

public struct AccountWindow: Codable, Hashable {
    public var key: String?
    public var label: String?
    public var pct: Double
    public var resetsAt: String?
    /// Where this number came from: "pc" (read on the PC under the account's
    /// own sign-in) or "tracker" (the shared usage tracker); nil = not said.
    public var from: String?
    /// When that source read it (ISO 8601).
    public var at: String?
    public init(key: String?, label: String?, pct: Double, resetsAt: String?, from: String? = nil, at: String? = nil) {
        self.key = key; self.label = label; self.pct = pct; self.resetsAt = resetsAt; self.from = from; self.at = at
    }
    enum CodingKeys: String, CodingKey { case key, label, pct, resetsAt, from, at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = c.soft(.key); label = c.soft(.label); pct = c.softDouble(.pct) ?? 0; resetsAt = c.soft(.resetsAt)
        from = c.soft(.from); at = c.soft(.at)
    }
}

public struct AccountCard: Codable, Hashable, Identifiable {
    public var id: String
    public var label: String
    /// native (own config dir, Remote Control), pool (ccpool token, no Remote Control), codex
    public var kind: String
    public var signedIn: Bool?
    /// ok, reauth, stale, pending, unknown
    public var status: String
    public var plan: String?
    public var windows: [AccountWindow]
    public var checkedAt: String?
    public var sessions: Int
    public var headroom: Double?
    public var maxed: Bool
    public var eligible: Bool
    public var reason: String?
    /// active, free, maxed, inUse, needsSignIn, stale, low, excluded
    public var chip: String
    public var active: Bool
    public var best: Bool
    public var backAt: String?
    public var loginExpiresAt: String?
    public var remoteControl: Bool
    /// The login ends within 10 days.
    public var loginWarn: Bool
    /// Could take sessions now (signed in, not maxed, room left).
    public var hasRoom: Bool
    /// Place in the order dragged on the phone (0 = first choice).
    public var rank: Int
    /// pc, tracker or mixed: where this row's usage numbers came from.
    public var usageFrom: String?

    public init(id: String, label: String, kind: String = "native", signedIn: Bool? = true, status: String = "ok",
                plan: String? = nil, windows: [AccountWindow] = [], checkedAt: String? = nil, sessions: Int = 0,
                headroom: Double? = nil, maxed: Bool = false, eligible: Bool = true, reason: String? = nil,
                chip: String = "free", active: Bool = false, best: Bool = false, backAt: String? = nil,
                loginExpiresAt: String? = nil, remoteControl: Bool = false, loginWarn: Bool = false,
                hasRoom: Bool? = nil, rank: Int = 0, usageFrom: String? = nil) {
        self.usageFrom = usageFrom
        self.loginWarn = loginWarn; self.hasRoom = hasRoom ?? eligible; self.rank = rank
        self.id = id; self.label = label; self.kind = kind; self.signedIn = signedIn; self.status = status
        self.plan = plan; self.windows = windows; self.checkedAt = checkedAt; self.sessions = sessions
        self.headroom = headroom; self.maxed = maxed; self.eligible = eligible; self.reason = reason; self.chip = chip
        self.active = active; self.best = best; self.backAt = backAt; self.loginExpiresAt = loginExpiresAt
        self.remoteControl = remoteControl
    }

    enum CodingKeys: String, CodingKey {
        case id, label, kind, signedIn, status, plan, windows, checkedAt, sessions, headroom, maxed, eligible, reason,
             chip, active, best, backAt, loginExpiresAt, remoteControl, loginWarn, hasRoom, rank, usageFrom
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id); kind = c.soft(.kind, "native"); signedIn = c.soft(.signedIn)
        status = c.soft(.status, "unknown"); plan = c.soft(.plan); windows = c.lossy(.windows)
        checkedAt = c.soft(.checkedAt); sessions = c.soft(.sessions, 0); headroom = c.softDouble(.headroom)
        maxed = c.soft(.maxed, false); eligible = c.soft(.eligible, false); reason = c.soft(.reason)
        chip = c.soft(.chip, "unknown"); active = c.soft(.active, false); best = c.soft(.best, false)
        backAt = c.soft(.backAt); loginExpiresAt = c.soft(.loginExpiresAt); remoteControl = c.soft(.remoteControl, false)
        loginWarn = c.soft(.loginWarn, false); hasRoom = c.soft(.hasRoom, eligible); rank = c.soft(.rank, 0)
        usageFrom = c.soft(.usageFrom)
    }
}

public struct AccountsNextBack: Codable, Hashable {
    public var account: String
    public var label: String
    public var at: String?
}

/// Why the helper picked the next account: "Next: Claude 4 (resets Fri
/// 6 PM, 100% left)". `why` is soonestReset or pinned (or a newer value).
public struct AccountsNextReason: Codable, Hashable {
    public var account: String
    public var label: String
    public var why: String
    /// When its weekly window resets.
    public var resetsAt: String?
    /// Percent left (100 minus its highest blocking window).
    public var left: Double?
    public init(account: String, label: String, why: String = "soonestReset", resetsAt: String? = nil, left: Double? = nil) {
        self.account = account; self.label = label; self.why = why; self.resetsAt = resetsAt; self.left = left
    }
    enum CodingKeys: String, CodingKey { case account, label, why, resetsAt, left }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        account = try c.decode(String.self, forKey: .account)
        label = c.soft(.label, account); why = c.soft(.why, "soonestReset"); resetsAt = c.soft(.resetsAt)
        left = c.softDouble(.left)
    }
}

public struct AccountsUsageSource: Codable, Hashable {
    public var name: String
    public var error: String?
    public var fetchedAt: String?
}

/// The next account's last sign-in check (pre-arm).
public struct AccountsPrearm: Codable, Hashable {
    public var account: String
    public var ok: Bool
    public var at: String?
    public var method: String?
    public var error: String?
    public init(account: String, ok: Bool, at: String? = nil, method: String? = nil, error: String? = nil) {
        self.account = account; self.ok = ok; self.at = at; self.method = method; self.error = error
    }
    enum CodingKeys: String, CodingKey { case account, ok, at, method, error }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        account = c.soft(.account, ""); ok = c.soft(.ok, false); at = c.soft(.at); method = c.soft(.method); error = c.soft(.error)
    }
}

/// The last finished switch, for Undo.
public struct AccountsLastSwitch: Codable, Hashable {
    public var from: String?
    public var fromLabel: String?
    public var to: String
    public var toLabel: String?
    public var moved: Int
    public var state: String?
    public var at: String?
    public var undo: Bool
    public var canUndo: Bool
    public var undoUntil: String?
    public init(from: String?, fromLabel: String? = nil, to: String, toLabel: String? = nil, moved: Int = 0,
                state: String? = "done", at: String? = nil, undo: Bool = false, canUndo: Bool = true, undoUntil: String? = nil) {
        self.from = from; self.fromLabel = fromLabel; self.to = to; self.toLabel = toLabel; self.moved = moved
        self.state = state; self.at = at; self.undo = undo; self.canUndo = canUndo; self.undoUntil = undoUntil
    }
    enum CodingKeys: String, CodingKey { case from, fromLabel, to, toLabel, moved, state, at, undo, canUndo, undoUntil }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = c.soft(.from); fromLabel = c.soft(.fromLabel); to = c.soft(.to, ""); toLabel = c.soft(.toLabel)
        moved = c.soft(.moved, 0); state = c.soft(.state); at = c.soft(.at); undo = c.soft(.undo, false)
        canUndo = c.soft(.canUndo, false); undoUntil = c.soft(.undoUntil)
    }
}

public struct ProviderAccounts: Codable {
    public var active: String?
    public var activeLabel: String?
    /// ask, auto, off
    public var autoSwitch: String
    public var threshold: Double
    public var preArm: Double
    public var best: String?
    /// The account a switch would move to now (best, not counting the active one).
    public var next: String?
    public var nextBack: AccountsNextBack?
    public var accounts: [AccountCard]
    public var attention: Int
    public var sessions: Int
    public var usageSource: AccountsUsageSource?
    /// Auto-switch preference order (account ids, first = first choice).
    public var order: [String]
    /// How long a switch waits for a busy session before moving the rest.
    public var idleWaitMinutes: Double
    public var prearm: AccountsPrearm?
    public var lastSwitch: AccountsLastSwitch?
    public var loginWarnings: Int
    /// Why `next` was picked (soonest weekly reset, or pinned).
    public var nextReason: AccountsNextReason?
    /// Accounts with less than this percent left are skipped (0-50).
    public var roomFloor: Double
    /// The pinned account: picked whenever it qualifies.
    public var pin: String?

    public init(active: String? = nil, activeLabel: String? = nil, autoSwitch: String = "ask", threshold: Double = 100,
                preArm: Double = 95, best: String? = nil, next: String? = nil, nextBack: AccountsNextBack? = nil,
                accounts: [AccountCard] = [], attention: Int = 0, sessions: Int = 0, usageSource: AccountsUsageSource? = nil,
                order: [String] = [], idleWaitMinutes: Double = 10, prearm: AccountsPrearm? = nil,
                lastSwitch: AccountsLastSwitch? = nil, loginWarnings: Int = 0, nextReason: AccountsNextReason? = nil,
                roomFloor: Double = 10, pin: String? = nil) {
        self.order = order; self.idleWaitMinutes = idleWaitMinutes; self.prearm = prearm; self.lastSwitch = lastSwitch
        self.loginWarnings = loginWarnings; self.nextReason = nextReason; self.roomFloor = roomFloor; self.pin = pin
        self.active = active; self.activeLabel = activeLabel; self.autoSwitch = autoSwitch; self.threshold = threshold
        self.preArm = preArm; self.best = best; self.next = next; self.nextBack = nextBack; self.accounts = accounts
        self.attention = attention; self.sessions = sessions; self.usageSource = usageSource
    }
    enum CodingKeys: String, CodingKey {
        case active, activeLabel, autoSwitch, threshold, preArm, best, next, nextBack, accounts, attention, sessions, usageSource
        case order, idleWaitMinutes, prearm, lastSwitch, loginWarnings, nextReason, roomFloor, pin
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        active = c.soft(.active); activeLabel = c.soft(.activeLabel); autoSwitch = c.soft(.autoSwitch, "ask")
        threshold = c.softDouble(.threshold) ?? 100; preArm = c.softDouble(.preArm) ?? 95
        best = c.soft(.best); next = c.soft(.next); nextBack = c.soft(.nextBack); accounts = c.lossy(.accounts)
        attention = c.soft(.attention, 0); sessions = c.soft(.sessions, 0); usageSource = c.soft(.usageSource)
        order = c.soft(.order, []); idleWaitMinutes = c.softDouble(.idleWaitMinutes) ?? 10; prearm = c.soft(.prearm)
        lastSwitch = c.soft(.lastSwitch); loginWarnings = c.soft(.loginWarnings, 0)
        nextReason = c.soft(.nextReason); roomFloor = c.softDouble(.roomFloor) ?? 10; pin = c.soft(.pin)
    }
}

public struct SwitchSessionState: Codable, Identifiable, Hashable {
    public var sessionId: String
    public var name: String
    public var from: String
    public var fromLabel: String
    /// queued, waiting-turn, waiting-background, moving, moved, gone,
    /// still-busy, failed, skipped, cancelled (or a newer value)
    public var state: String
    public var status: String?
    public var note: String?
    public var seconds: Double?
    /// After a move: process, transcript, remoteControl -> passed?
    public var checks: [String: Bool]
    public var remoteControlUrl: String?
    /// The account it is on now (after a move).
    public var account: String?
    public var id: String { sessionId }
    public init(sessionId: String, name: String, from: String, fromLabel: String, state: String,
                status: String? = nil, note: String? = nil, seconds: Double? = nil, checks: [String: Bool] = [:],
                remoteControlUrl: String? = nil, account: String? = nil) {
        self.sessionId = sessionId; self.name = name; self.from = from; self.fromLabel = fromLabel
        self.state = state; self.status = status; self.note = note; self.seconds = seconds
        self.checks = checks; self.remoteControlUrl = remoteControlUrl; self.account = account
    }
    enum CodingKeys: String, CodingKey {
        case sessionId, name, from, fromLabel, state, status, note, seconds, checks, remoteControlUrl, account
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        name = c.soft(.name, ""); from = c.soft(.from, ""); fromLabel = c.soft(.fromLabel, "")
        state = c.soft(.state, "unknown"); status = c.soft(.status); note = c.soft(.note); seconds = c.softDouble(.seconds)
        checks = c.soft(.checks, [:]); remoteControlUrl = c.soft(.remoteControlUrl); account = c.soft(.account)
    }
}

public struct AccountsSwitch: Codable {
    public var provider: String
    /// planning, running, done, partial, cancelled, failed
    public var state: String
    public var reason: String
    public var initiator: String
    public var to: String
    public var toLabel: String
    public var from: [String]
    public var startedAt: String?
    public var finishedAt: String?
    public var counts: [String: Int]
    public var sessions: [SwitchSessionState]
    /// The account active before this switch (Undo goes back to it).
    public var previous: String?
    /// The target's sign-in check before the cutover.
    public var prearm: AccountsPrearm?
    public var undo: Bool
    public init(provider: String, state: String, reason: String = "manual", initiator: String = "phone", to: String,
                toLabel: String, from: [String] = [], startedAt: String? = nil, finishedAt: String? = nil,
                counts: [String: Int] = [:], sessions: [SwitchSessionState] = [], previous: String? = nil,
                prearm: AccountsPrearm? = nil, undo: Bool = false) {
        self.provider = provider; self.state = state; self.reason = reason; self.initiator = initiator; self.to = to
        self.toLabel = toLabel; self.from = from; self.startedAt = startedAt; self.finishedAt = finishedAt
        self.counts = counts; self.sessions = sessions; self.previous = previous; self.prearm = prearm; self.undo = undo
    }
    enum CodingKeys: String, CodingKey {
        case provider, state, reason, initiator, to, toLabel, from, startedAt, finishedAt, counts, sessions
        case previous, prearm, undo
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        state = c.soft(.state, "unknown"); reason = c.soft(.reason, ""); initiator = c.soft(.initiator, "")
        to = c.soft(.to, ""); toLabel = c.soft(.toLabel, ""); from = c.soft(.from, [])
        startedAt = c.soft(.startedAt); finishedAt = c.soft(.finishedAt); counts = c.soft(.counts, [:])
        sessions = c.lossy(.sessions); previous = c.soft(.previous); prearm = c.soft(.prearm); undo = c.soft(.undo, false)
    }
    /// Still moving sessions (not finished).
    public var isRunning: Bool { state == "planning" || state == "running" || state == "checking" }
}

public struct AccountsSuggestion: Codable {
    public var provider: String
    public var from: String
    public var fromLabel: String
    public var to: String
    public var toLabel: String
    public var reason: String
    public var pct: Double?
    public var sessions: Int
    public var at: String?
    enum CodingKeys: String, CodingKey { case provider, from, fromLabel, to, toLabel, reason, pct, sessions, at }
    public init(provider: String, from: String, fromLabel: String, to: String, toLabel: String, reason: String,
                pct: Double? = nil, sessions: Int = 0, at: String? = nil) {
        self.provider = provider; self.from = from; self.fromLabel = fromLabel; self.to = to; self.toLabel = toLabel
        self.reason = reason; self.pct = pct; self.sessions = sessions; self.at = at
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        from = c.soft(.from, ""); fromLabel = c.soft(.fromLabel, ""); to = try c.decode(String.self, forKey: .to)
        toLabel = c.soft(.toLabel, ""); reason = c.soft(.reason, ""); pct = c.softDouble(.pct)
        sessions = c.soft(.sessions, 0); at = c.soft(.at)
    }
}

public struct AccountsSignIn: Codable {
    public var signInId: String
    public var provider: String
    public var account: String
    public var label: String
    /// starting, code, done, failed, cancelled
    public var state: String
    public var url: String?
    /// Codex device code, shown large on the phone.
    public var code: String?
    /// Claude: the provider page may show a code to paste back.
    public var needsInput: Bool
    public var expiresAt: String?
    public var error: String?
    public init(signInId: String, provider: String, account: String, label: String, state: String,
                url: String? = nil, code: String? = nil, needsInput: Bool = false, expiresAt: String? = nil, error: String? = nil) {
        self.signInId = signInId; self.provider = provider; self.account = account; self.label = label; self.state = state
        self.url = url; self.code = code; self.needsInput = needsInput; self.expiresAt = expiresAt; self.error = error
    }
    enum CodingKeys: String, CodingKey { case signInId, provider, account, label, state, url, code, needsInput, expiresAt, error }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signInId = try c.decode(String.self, forKey: .signInId)
        provider = c.soft(.provider, "claude"); account = c.soft(.account, ""); label = c.soft(.label, account)
        state = c.soft(.state, "starting"); url = c.soft(.url); code = c.soft(.code)
        needsInput = c.soft(.needsInput, false); expiresAt = c.soft(.expiresAt); error = c.soft(.error)
    }
}

public struct AccountsSnapshot: Codable {
    public var v: Int?
    /// false when the host has no accounts helper (then `error` says why).
    public var available: Bool?
    public var error: String?
    public var updatedAt: String?
    public var claude: ProviderAccounts?
    public var codex: ProviderAccounts?
    public var switches: [String: AccountsSwitch]
    public var suggestions: [String: AccountsSuggestion]
    public var signIns: [AccountsSignIn]

    public init(claude: ProviderAccounts? = nil, codex: ProviderAccounts? = nil, switches: [String: AccountsSwitch] = [:],
                suggestions: [String: AccountsSuggestion] = [:], signIns: [AccountsSignIn] = []) {
        self.v = 1; self.claude = claude; self.codex = codex; self.switches = switches
        self.suggestions = suggestions; self.signIns = signIns
    }

    enum CodingKeys: String, CodingKey {
        case v, available, error, updatedAt, claude, codex, suggestions, signIns
        case switches = "switch"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = c.soft(.v); available = c.soft(.available); error = c.soft(.error); updatedAt = c.soft(.updatedAt)
        claude = c.soft(.claude); codex = c.soft(.codex); signIns = c.lossy(.signIns)
        // {"claude": {...} | null, "codex": ...}: nulls and bad entries are skipped.
        func map<T: Decodable>(_ key: CodingKeys) -> [String: T] {
            guard let raw: [String: JSONValue] = c.soft(key) else { return [:] }
            var out: [String: T] = [:]
            for (k, v) in raw where v != .null {
                if let data = try? JSONEncoder().encode(v), let t = try? JSONDecoder().decode(T.self, from: data) { out[k] = t }
            }
            return out
        }
        switches = map(.switches)
        suggestions = map(.suggestions)
    }
}

public struct AccountsReply: Codable {
    public var id: String?
    public var op: String?
    public var ok: Bool
    public var result: JSONValue?
    public var error: String?
    /// forceMove: the host wants the Face ID proof for `nonce`.
    public var needsConfirm: Bool?
    public var nonce: String?
    public var summary: String?
    enum CodingKeys: String, CodingKey { case id, op, ok, result, error, needsConfirm, nonce, summary }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.soft(.id); op = c.soft(.op); ok = c.soft(.ok, false); result = c.soft(.result); error = c.soft(.error)
        needsConfirm = c.soft(.needsConfirm); nonce = c.soft(.nonce); summary = c.soft(.summary)
    }
}

public struct AccountsAlert: Codable {
    public var provider: String
    /// preArm, maxed, noTarget, switchSuggested, switchStarted, switchDone
    public var kind: String
    public var message: String
    public var account: String?
    public var label: String?
    public var target: String?
    public var targetLabel: String?
    public var state: String?
    enum CodingKeys: String, CodingKey { case provider, kind, message, account, label, target, targetLabel, state }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = c.soft(.provider, "claude"); kind = c.soft(.kind, "info"); message = c.soft(.message, "")
        account = c.soft(.account); label = c.soft(.label); target = c.soft(.target); targetLabel = c.soft(.targetLabel)
        state = c.soft(.state)
    }
}

/// One live session's Remote Control link and the account it runs on.
public struct RemoteLink: Codable, Identifiable, Hashable {
    public var sessionId: String
    public var name: String
    public var status: String?
    public var account: String?
    public var accountLabel: String?
    public var remoteControl: Bool
    public var url: String?
    public var id: String { sessionId }
    public init(sessionId: String, name: String, status: String? = "idle", account: String?, accountLabel: String?,
                remoteControl: Bool, url: String?) {
        self.sessionId = sessionId; self.name = name; self.status = status; self.account = account
        self.accountLabel = accountLabel; self.remoteControl = remoteControl; self.url = url
    }
    enum CodingKeys: String, CodingKey { case sessionId, name, status, account, accountLabel, remoteControl, url }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        name = c.soft(.name, ""); status = c.soft(.status); account = c.soft(.account); accountLabel = c.soft(.accountLabel)
        remoteControl = c.soft(.remoteControl, false)
        // Only claude.ai links: the phone opens this URL.
        let u: String? = c.soft(.url)
        url = u.flatMap { $0.hasPrefix("https://claude.ai/code/") ? $0 : nil }
    }
}

/// `accountsRemoteLinks` (0x8C).
public struct AccountsRemoteLinks: Codable {
    public var sessions: [RemoteLink]
    public var accounts: [String]
    public init(sessions: [RemoteLink], accounts: [String] = []) { self.sessions = sessions; self.accounts = accounts }
    enum CodingKeys: String, CodingKey { case sessions, accounts }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = c.lossy(.sessions); accounts = c.soft(.accounts, [])
    }
}

/// One line of the switch log (moves.jsonl).
public struct AccountsLogEntry: Codable, Hashable, Identifiable {
    public var ts: String?
    public var provider: String?
    public var event: String?
    public var result: String?
    public var session: String?
    public var from: String?
    public var to: String?
    public var reason: String?
    public var initiator: String?
    public var note: String?
    public var seconds: Double?
    public var state: String?
    public var checks: [String: Bool]?
    public var id: String { [ts ?? "", event ?? result ?? "", session ?? "", to ?? ""].joined(separator: "|") }
    public init(ts: String?, provider: String? = "claude", event: String? = nil, result: String? = nil, session: String? = nil,
                from: String? = nil, to: String? = nil, reason: String? = nil, initiator: String? = nil, note: String? = nil,
                seconds: Double? = nil, state: String? = nil, checks: [String: Bool]? = nil) {
        self.ts = ts; self.provider = provider; self.event = event; self.result = result; self.session = session
        self.from = from; self.to = to; self.reason = reason; self.initiator = initiator; self.note = note
        self.seconds = seconds; self.state = state; self.checks = checks
    }
    enum CodingKeys: String, CodingKey { case ts, provider, event, result, session, from, to, reason, initiator, note, seconds, state, checks }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = c.soft(.ts); provider = c.soft(.provider); event = c.soft(.event); result = c.soft(.result)
        session = c.soft(.session); from = c.soft(.from); to = c.soft(.to); reason = c.soft(.reason)
        initiator = c.soft(.initiator); note = c.soft(.note); seconds = c.softDouble(.seconds); state = c.soft(.state)
        checks = c.soft(.checks)
    }
}

/// `accountsLog` (0x8D).
public struct AccountsLog: Codable {
    public var entries: [AccountsLogEntry]
    public init(entries: [AccountsLogEntry]) { self.entries = entries }
    enum CodingKeys: String, CodingKey { case entries }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = c.lossy(.entries)
    }
}

/// `accountsBanner` (0x8E): shown at the top of the app after a switch.
public struct AccountsBanner: Codable, Hashable {
    public var provider: String
    /// switched, autoSwitching, autoSwitched, switchedBack, switchFailed
    public var kind: String
    public var to: String?
    public var toLabel: String?
    public var from: String?
    public var moved: Int?
    public var canUndo: Bool
    public var undoUntil: String?
    public var message: String
    public var at: String?
    public init(provider: String = "claude", kind: String, to: String? = nil, toLabel: String? = nil, from: String? = nil,
                moved: Int? = nil, canUndo: Bool = false, undoUntil: String? = nil, message: String, at: String? = nil) {
        self.provider = provider; self.kind = kind; self.to = to; self.toLabel = toLabel; self.from = from
        self.moved = moved; self.canUndo = canUndo; self.undoUntil = undoUntil; self.message = message; self.at = at
    }
    enum CodingKeys: String, CodingKey { case provider, kind, to, toLabel, from, moved, canUndo, undoUntil, message, at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = c.soft(.provider, "claude"); kind = c.soft(.kind, "switched"); to = c.soft(.to); toLabel = c.soft(.toLabel)
        from = c.soft(.from); moved = c.soft(.moved); canUndo = c.soft(.canUndo, false); undoUntil = c.soft(.undoUntil)
        message = c.soft(.message, ""); at = c.soft(.at)
    }
}

/// One `accountsRequest`. Use the static builders; `id` matches the reply.
public struct AccountsRequest: Encodable, Equatable {
    public var id: String = UUID().uuidString
    public var op: String
    public var provider: String?
    public var account: String?
    public var target: String?
    public var mode: String?
    public var threshold: Int?
    public var preArm: Int?
    public var accept: Bool?
    public var sessionId: String?
    public var label: String?
    public var signInId: String?
    public var n: Int?
    public var order: [String]?
    public var idleWaitMinutes: Int?
    /// setAutoSwitch: skip accounts under this percent left (0-50).
    public var roomFloor: Int?
    /// setAutoSwitch: the pinned account id; "" clears the pin.
    public var pin: String?
    /// Ops that need Face ID: the host's nonce and the proof (hex).
    public var nonce: String?
    public var proof: String?

    /// The action name and params the forceMove proof covers.
    public static let forceMoveAction = "accounts.forceMove"
    /// Does the host want the Face ID proof for this request? (Account
    /// switches and Move anyway; the host decides, this only labels the UI.)
    public var needsProof: Bool {
        ["forceMove", "switchAll", "setActive", "undoSwitch"].contains(op) || (op == "answerSuggestion" && accept == true)
    }
    /// "accounts.<op>": the action name the proof covers.
    public var proofAction: String { "accounts." + op }
    /// The params the proof covers (same as the host's ProofParams).
    public var proofParams: [String: String] {
        var d = ["provider": provider ?? ""]
        switch op {
        case "forceMove": d["sessionId"] = sessionId ?? ""
        case "switchAll": d["target"] = target ?? ""
        case "setActive": d["account"] = account ?? ""
        case "answerSuggestion": d["accept"] = "true"
        default: break
        }
        return d
    }

    public static func refresh() -> Self { .init(op: "refresh") }
    public static func setActive(_ provider: String, _ account: String) -> Self {
        .init(op: "setActive", provider: provider, account: account)
    }
    /// Move every session; `target` nil = the best free account.
    public static func switchAll(_ provider: String, target: String? = nil) -> Self {
        .init(op: "switchAll", provider: provider, target: target)
    }
    public static func answerSuggestion(_ provider: String, accept: Bool) -> Self {
        .init(op: "answerSuggestion", provider: provider, accept: accept)
    }
    public static func cancelSwitch(_ provider: String) -> Self { .init(op: "cancelSwitch", provider: provider) }
    /// Move one session now even though it is busy (cuts its turn, ends its
    /// background tasks). The host answers needsConfirm first; send it again
    /// with `nonce` and `proof`.
    public static func forceMove(_ provider: String, sessionId: String) -> Self {
        .init(op: "forceMove", provider: provider, sessionId: sessionId)
    }
    public static func setAutoSwitch(_ provider: String, mode: String? = nil, threshold: Int? = nil,
                                     preArm: Int? = nil) -> Self {
        .init(op: "setAutoSwitch", provider: provider, mode: mode, threshold: threshold, preArm: preArm)
    }
    public static func rename(_ provider: String, _ account: String, label: String) -> Self {
        .init(op: "rename", provider: provider, account: account, label: label)
    }
    public static func signIn(_ provider: String, _ account: String) -> Self {
        .init(op: "signIn", provider: provider, account: account)
    }
    public static func signInCancel(_ signInId: String) -> Self { .init(op: "signInCancel", signInId: signInId) }
    public static func moves(_ n: Int = 50) -> Self { .init(op: "moves", n: n) }
    /// Switch back to the account active before the last switch.
    public static func undoSwitch(_ provider: String) -> Self { .init(op: "undoSwitch", provider: provider) }
    /// Auto-switch preference: account ids, first = first choice.
    public static func setOrder(_ provider: String, _ order: [String]) -> Self {
        .init(op: "setOrder", provider: provider, order: order)
    }
    public static func setIdleWait(_ provider: String, minutes: Int) -> Self {
        .init(op: "setAutoSwitch", provider: provider, idleWaitMinutes: minutes)
    }
    /// Skip accounts with less than `percent` left (0-50).
    public static func setRoomFloor(_ provider: String, percent: Int) -> Self {
        .init(op: "setAutoSwitch", provider: provider, roomFloor: percent)
    }
    /// Pin an account (picked whenever it qualifies); nil clears the pin.
    public static func setPin(_ provider: String, _ account: String?) -> Self {
        .init(op: "setAutoSwitch", provider: provider, pin: account ?? "")
    }
    /// Check an account's sign-in now (one tiny prompt on the PC).
    public static func prearm(_ provider: String, _ account: String) -> Self {
        .init(op: "prearm", provider: provider, account: account)
    }
    /// Ask for the switch log; it arrives as `accountsLog`.
    public static func log(_ n: Int = 100) -> Self { .init(op: "log", n: n) }
}

public enum AccountsWire {
    public static func subscribe(_ on: Bool) -> Data { Framing.encode(.accountsSubscribe, Data([on ? 1 : 0])) }

    public static func request(_ r: AccountsRequest) -> Data {
        Framing.encode(.accountsRequest, (try? JSONEncoder().encode(r)) ?? Data())
    }

    /// The pasted code for a running sign-in. Not kept anywhere on the phone.
    public static func signInInput(_ signInId: String, _ text: String) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["signInId": signInId, "text": text])) ?? Data()
        return Framing.encode(.accountsSignInInput, body)
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ payload: Data) -> T? {
        try? JSONDecoder().decode(T.self, from: payload)
    }
}

// MARK: - Away-ready (0x70-0x77)
//
// Push alerts, health, before-trip checklist (host-win/README-away.md).
// Field names are the wire names; every field decodes leniently.

/// 0x70 pushRegister: this phone's APNs device token.
public struct PushRegisterWire: Codable, Hashable {
    /// The device token in lowercase hex.
    public var token: String
    /// "production" (TestFlight, App Store) or "sandbox" (Xcode debug builds).
    public var env: String
    /// The bundle id (APNs topic).
    public var topic: String
    public var teamId: String
    /// "iPhone" or "iPad".
    public var device: String
    public init(token: String, env: String, topic: String, teamId: String, device: String) {
        self.token = token; self.env = env; self.topic = topic; self.teamId = teamId; self.device = device
    }
}

public struct AwayQuietHours: Codable, Hashable {
    public var on: Bool
    /// "HH:mm" in `AwaySettings.tz`.
    public var start: String
    public var end: String
    public init(on: Bool = false, start: String = "22:00", end: String = "07:00") { self.on = on; self.start = start; self.end = end }
    enum CodingKeys: String, CodingKey { case on, start, end }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = c.soft(.on, false); start = c.soft(.start, "22:00"); end = c.soft(.end, "07:00")
    }
}

/// 0x72 awaySettings, and `settings` in the snapshot.
public struct AwaySettings: Codable, Hashable {
    /// Push kinds, in the order the phone lists them.
    public static let kindOrder = ["claude", "pc", "disk", "account", "health", "work"]
    public var quietHours: AwayQuietHours
    public var urgentInQuiet: Bool
    /// claude, pc, disk, account, health, work -> on. A missing kind is on.
    public var kinds: [String: Bool]
    /// The phone's IANA time zone.
    public var tz: String
    public init(quietHours: AwayQuietHours = AwayQuietHours(), urgentInQuiet: Bool = true,
                kinds: [String: Bool] = Dictionary(uniqueKeysWithValues: AwaySettings.kindOrder.map { ($0, true) }),
                tz: String = TimeZone.current.identifier) {
        self.quietHours = quietHours; self.urgentInQuiet = urgentInQuiet; self.kinds = kinds; self.tz = tz
    }
    public func isOn(_ kind: String) -> Bool { kinds[kind] ?? true }
    enum CodingKeys: String, CodingKey { case quietHours, urgentInQuiet, kinds, tz }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietHours = c.soft(.quietHours, AwayQuietHours()); urgentInQuiet = c.soft(.urgentInQuiet, true)
        kinds = c.soft(.kinds, [:]); tz = c.soft(.tz, TimeZone.current.identifier)
    }
}

public struct AwayHealthItem: Decodable, Hashable, Identifiable {
    /// host, wsl, tailscale, disk.<drive>, disk.linux, ram, sessions, watchdog
    public var id: String
    public var label: String
    /// ok, warn, bad, unknown
    public var state: String
    public var value: String?
    public var detail: String?
    public init(id: String, label: String, state: String, value: String? = nil, detail: String? = nil) {
        self.id = id; self.label = label; self.state = state; self.value = value; self.detail = detail
    }
    enum CodingKeys: String, CodingKey { case id, label, state, value, detail }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id); state = c.soft(.state, "unknown"); value = c.soft(.value); detail = c.soft(.detail)
    }
}

public struct AwayHealth: Decodable, Hashable {
    public var checkedAt: Int64?
    /// ok, warn, bad, unknown
    public var worst: String
    public var items: [AwayHealthItem]
    public init(checkedAt: Int64? = nil, worst: String, items: [AwayHealthItem]) {
        self.checkedAt = checkedAt; self.worst = worst; self.items = items
    }
    enum CodingKeys: String, CodingKey { case checkedAt, worst, items }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkedAt = c.soft(.checkedAt); worst = c.soft(.worst, "unknown"); items = c.lossy(.items)
    }
}

/// A one-tap fix: a catalog action with fixed params.
public struct AwayFix: Decodable, Hashable {
    public var action: String
    public var label: String
    public var params: [String: JSONValue]
    /// low, medium, high
    public var risk: String
    public init(action: String, label: String, params: [String: JSONValue] = [:], risk: String) {
        self.action = action; self.label = label; self.params = params; self.risk = risk
    }
    enum CodingKeys: String, CodingKey { case action, label, params, risk }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        action = try c.decode(String.self, forKey: .action)
        label = c.soft(.label, action); params = c.soft(.params, [:]); risk = c.soft(.risk, "high")
    }
}

public struct AwayCheckItem: Decodable, Hashable, Identifiable {
    /// wu, tailscale.pc, tailscale.mac, rdp, power, wol, accounts, disk, push, watchdog, update, bios
    public var id: String
    public var label: String
    /// ok, warn, bad, unknown, manual
    public var state: String
    public var value: String?
    public var detail: String?
    public var fix: AwayFix?
    /// A one-time step for a person.
    public var manual: String?
    public init(id: String, label: String, state: String, value: String? = nil, detail: String? = nil,
                fix: AwayFix? = nil, manual: String? = nil) {
        self.id = id; self.label = label; self.state = state; self.value = value; self.detail = detail
        self.fix = fix; self.manual = manual
    }
    enum CodingKeys: String, CodingKey { case id, label, state, value, detail, fix, manual }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id); state = c.soft(.state, "unknown"); value = c.soft(.value)
        detail = c.soft(.detail); fix = c.soft(.fix); manual = c.soft(.manual)
    }
}

public struct AwayPush: Decodable, Hashable {
    public var keyPresent: Bool
    public var keyId: String?
    public var devices: Int
    public var lastSentAt: Int64?
    public var lastError: String?
    public init(keyPresent: Bool, keyId: String? = nil, devices: Int, lastSentAt: Int64? = nil, lastError: String? = nil) {
        self.keyPresent = keyPresent; self.keyId = keyId; self.devices = devices; self.lastSentAt = lastSentAt; self.lastError = lastError
    }
    enum CodingKeys: String, CodingKey { case keyPresent, keyId, devices, lastSentAt, lastError }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyPresent = c.soft(.keyPresent, false); keyId = c.soft(.keyId); devices = c.soft(.devices, 0)
        lastSentAt = c.soft(.lastSentAt); lastError = c.soft(.lastError)
    }
}

public struct AwayWatchdog: Decodable, Hashable {
    /// The Mac's Tailscale address, or nil until the first sync.
    public var host: String?
    public var port: Int
    public var installed: Bool
    public var lastSyncAt: Int64?
    /// The Mac's Tailscale key expiry (ISO 8601), or nil.
    public var keyExpiry: String?
    public init(host: String? = nil, port: Int = 7789, installed: Bool = false, lastSyncAt: Int64? = nil, keyExpiry: String? = nil) {
        self.host = host; self.port = port; self.installed = installed; self.lastSyncAt = lastSyncAt; self.keyExpiry = keyExpiry
    }
    enum CodingKeys: String, CodingKey { case host, port, installed, lastSyncAt, keyExpiry }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = c.soft(.host); port = c.soft(.port, 7789); installed = c.soft(.installed, false)
        lastSyncAt = c.soft(.lastSyncAt); keyExpiry = c.soft(.keyExpiry)
    }
}

public struct AwayUpdate: Decodable, Hashable {
    public struct Last: Decodable, Hashable {
        public var at: Int64?
        /// applied, rolledBack, failed, refused
        public var result: String
        public var detail: String?
        public init(at: Int64? = nil, result: String, detail: String? = nil) { self.at = at; self.result = result; self.detail = detail }
        enum CodingKeys: String, CodingKey { case at, result, detail }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = c.soft(.at); result = c.soft(.result, "failed"); detail = c.soft(.detail)
        }
    }
    public var available: Bool
    public var installed: String?
    public var staged: String?
    public var last: Last?
    public init(available: Bool, installed: String? = nil, staged: String? = nil, last: Last? = nil) {
        self.available = available; self.installed = installed; self.staged = staged; self.last = last
    }
    enum CodingKeys: String, CodingKey { case available, installed, staged, last }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = c.soft(.available, false); installed = c.soft(.installed); staged = c.soft(.staged); last = c.soft(.last)
    }
}

/// 0x74 awaySnapshot. Every part is optional: a partial snapshot still renders.
public struct AwaySnapshotWire: Decodable, Hashable {
    public var at: Int64?
    public var health: AwayHealth?
    public var checklist: [AwayCheckItem]
    public var push: AwayPush?
    public var settings: AwaySettings?
    public var watchdog: AwayWatchdog?
    public var update: AwayUpdate?
    public init(at: Int64? = nil, health: AwayHealth? = nil, checklist: [AwayCheckItem] = [], push: AwayPush? = nil,
                settings: AwaySettings? = nil, watchdog: AwayWatchdog? = nil, update: AwayUpdate? = nil) {
        self.at = at; self.health = health; self.checklist = checklist; self.push = push
        self.settings = settings; self.watchdog = watchdog; self.update = update
    }
    enum CodingKeys: String, CodingKey { case at, health, checklist, push, settings, watchdog, update }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = c.soft(.at); health = c.soft(.health); checklist = c.lossy(.checklist); push = c.soft(.push)
        settings = c.soft(.settings); watchdog = c.soft(.watchdog); update = c.soft(.update)
    }
}

/// 0x75 awayAlert.
public struct AwayAlertWire: Decodable, Hashable {
    public var kind: String
    public var title: String
    public var body: String
    public var at: Int64?
    enum CodingKeys: String, CodingKey { case kind, title, body, at }
    public init(kind: String, title: String, body: String, at: Int64? = nil) { self.kind = kind; self.title = title; self.body = body; self.at = at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = c.soft(.kind, "work"); title = c.soft(.title, ""); body = c.soft(.body, ""); at = c.soft(.at)
    }
}

/// 0x71 awaySubscribe.
public struct AwaySubscribeWire: Codable, Hashable {
    public var on: Bool
    public init(on: Bool) { self.on = on }
}

public enum AwayWire {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    public static func register(_ r: PushRegisterWire) -> Data { Framing.encode(.pushRegister, (try? encoder.encode(r)) ?? Data()) }
    public static func subscribe(_ on: Bool) -> Data { Framing.encode(.awaySubscribe, (try? encoder.encode(AwaySubscribeWire(on: on))) ?? Data()) }
    public static func settings(_ s: AwaySettings) -> Data { Framing.encode(.awaySettings, (try? encoder.encode(s)) ?? Data()) }
    public static func decode<T: Decodable>(_ type: T.Type, _ payload: Data) -> T? { try? JSONDecoder().decode(T.self, from: payload) }
}
// MARK: - Routines (0x80-0x87)
//
// One-tap named sequences the Windows host runs (host-win/WinRemoteHost/Power/
// Routines.cs). The phone names a routine and fills its declared params; the
// steps come from the host's allow-list and never from the phone.

public struct RoutineParamWire: Decodable, Hashable {
    public var name: String
    /// sessionRef
    public var type: String
    public var label: String
    enum CodingKeys: String, CodingKey { case name, type, label }
    public init(name: String, type: String, label: String) { self.name = name; self.type = type; self.label = label }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = c.soft(.type, "text"); label = c.soft(.label, name)
    }
}

public struct RoutineStepWire: Decodable, Hashable {
    public var id: String
    public var type: String
    public var label: String
    /// Catalog: low, medium, high.
    public var risk: String?
    /// Update: pending, running, ok, warn, failed, skipped.
    public var state: String?
    public var detail: String?
    public var lines: [String]
    enum CodingKeys: String, CodingKey { case id, type, label, risk, state, detail, lines }
    public init(id: String, type: String, label: String, risk: String? = nil, state: String? = nil,
                detail: String? = nil, lines: [String] = []) {
        self.id = id; self.type = type; self.label = label; self.risk = risk; self.state = state
        self.detail = detail; self.lines = lines
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = c.soft(.type, ""); label = c.soft(.label, id); risk = c.soft(.risk); state = c.soft(.state)
        detail = c.soft(.detail); lines = c.lossy(.lines)
    }
}

public struct RoutineWire: Decodable, Hashable {
    public var id: String
    public var label: String
    public var summary: String
    public var symbol: String
    /// low, medium, high (anything else is treated as high)
    public var risk: String
    public var params: [RoutineParamWire]
    public var steps: [RoutineStepWire]
    public var available: Bool
    public var reason: String?
    enum CodingKeys: String, CodingKey { case id, label, summary, symbol, risk, params, steps, available, reason }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.soft(.label, id); summary = c.soft(.summary, ""); symbol = c.soft(.symbol, "bolt")
        risk = c.soft(.risk, "high"); params = c.lossy(.params); steps = c.lossy(.steps)
        available = c.soft(.available, true); reason = c.soft(.reason)
    }
}

/// 0x84 routineCatalog.
public struct RoutineCatalogWire: Decodable {
    public var version: Int
    public var routines: [RoutineWire]
    /// Why routines in the host's routines.json were skipped.
    public var errors: [String]
    public var restartSession: Bool
    enum CodingKeys: String, CodingKey { case version, routines, errors, caps }
    enum CapKeys: String, CodingKey { case restartSession }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.soft(.version, 1); routines = c.lossy(.routines); errors = c.lossy(.errors)
        let caps = try? c.nestedContainer(keyedBy: CapKeys.self, forKey: .caps)
        restartSession = caps?.soft(.restartSession, false) ?? false
    }
}

/// 0x85 routineUpdate.
public struct RoutineUpdateWire: Decodable {
    public var id: String?
    public var routine: String?
    public var label: String?
    /// needsConfirm, running, done, partial, failed, cancelled
    public var state: String
    public var nonce: String?
    public var summary: String?
    public var error: String?
    public var steps: [RoutineStepWire]
    public var startedAt: String?
    public var finishedAt: String?
    enum CodingKeys: String, CodingKey { case id, routine, label, state, nonce, summary, error, steps, startedAt, finishedAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.soft(.id); routine = c.soft(.routine); label = c.soft(.label); state = c.soft(.state, "failed")
        nonce = c.soft(.nonce); summary = c.soft(.summary); error = c.soft(.error); steps = c.lossy(.steps)
        startedAt = c.soft(.startedAt); finishedAt = c.soft(.finishedAt)
    }
}

/// 0x80 routineRequest. Medium risk sends `confirm: true`; high risk sends
/// the same id, routine and params again with `nonce` and `proof`
/// (ConfirmProof over action "routine.<id>").
public struct RoutineRequestWire: Encodable, Equatable {
    public var id: String
    public var op: String
    public var routine: String?
    public var params: [String: String]?
    public var confirm: Bool?
    public var nonce: String?
    public var proof: String?
    public init(id: String = UUID().uuidString, op: String = "run", routine: String? = nil, params: [String: String]? = nil,
                confirm: Bool? = nil, nonce: String? = nil, proof: String? = nil) {
        self.id = id; self.op = op; self.routine = routine; self.params = params; self.confirm = confirm
        self.nonce = nonce; self.proof = proof
    }
    /// What the Face ID proof covers.
    public var proofAction: String { "routine." + (routine ?? "") }
}

public enum RoutinesWire {
    public static func isRoutine(_ raw: UInt8) -> Bool { (0x80...0x87).contains(raw) }
    public static func request(_ r: RoutineRequestWire) -> Data {
        Framing.encode(.routineRequest, (try? PowerWire.encoder.encode(r)) ?? Data())
    }
}
