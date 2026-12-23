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
    public init(displayWidth: Int, displayHeight: Int, hostName: String,
                os: String? = nil, protocolVersion: Int? = nil) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.hostName = hostName
        self.os = os
        self.protocolVersion = protocolVersion
    }
}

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
