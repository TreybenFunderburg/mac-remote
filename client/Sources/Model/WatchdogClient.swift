import Foundation
import Network
import CryptoKit
import Security

/// The Mac watchdog's wake endpoint (host-win/README-away.md, "Wake and
/// recover"): plain HTTP over Tailscale (which encrypts it), authenticated
/// with an HMAC keyed by a key derived from the PC's pairing key. Raw
/// NWConnection, so no App Transport Security exception is needed.
struct WatchdogClient {
    struct Status: Equatable {
        /// up, hostDown, down, unknown
        var pc: String
        var since: Date?
        var lastUp: Date?
        var lastWakeAt: Date?
        var checkedAt: Date?
        var sent: Bool?
    }

    enum Failure: Error, Equatable, LocalizedError {
        case noWatchdog, unreachable(String), refused(Int, String), badReply
        var errorDescription: String? {
            switch self {
            case .noWatchdog: return "The PC hasn't told this phone where the Mac watchdog is yet. Open the app once while the PC is on."
            case .unreachable(let why): return "Couldn't reach the Mac watchdog (\(why))."
            case .refused(let code, let why): return "The Mac watchdog said no (\(code)\(why.isEmpty ? "" : ": \(why)"))."
            case .badReply: return "The Mac watchdog's answer made no sense."
            }
        }
    }

    let host: String
    let port: UInt16
    let wakeKey: Data

    /// wakeKey = HKDF-SHA256(ikm = pairing key, salt = none, info = "cwb-wake", 32 bytes).
    static func wakeKey(pairingKey: Data) -> Data {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pairingKey),
                                       info: Data("cwb-wake".utf8), outputByteCount: 32)
        return k.withUnsafeBytes { Data($0) }
    }

    /// HMAC-SHA256(wakeKey, "cwb-wake-v1" 0x00 op 0x00 ts 0x00 nonce), in hex.
    /// `ts` in decimal and `nonce` (32 hex digits) as ASCII text.
    static func mac(key: Data, op: String, ts: Int64, nonce: String) -> String {
        var m = Data("cwb-wake-v1".utf8)
        for part in [op, String(ts), nonce] {
            m.append(0)
            m.append(Data(part.utf8))
        }
        return Data(HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: key))).hexString
    }

    /// The request body for `op` ("wake" or "status").
    static func body(op: String, key: Data, now: Date = Date(), nonce: String = randomNonce()) -> Data {
        let ts = Int64(now.timeIntervalSince1970)
        let obj: [String: Any] = ["op": op, "ts": ts, "nonce": nonce, "mac": mac(key: key, op: op, ts: ts, nonce: nonce)]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    static func randomNonce() -> String {
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b).hexString
    }

    static func httpRequest(host: String, port: UInt16, op: String, body: Data) -> Data {
        var head = "POST /v1/\(op) HTTP/1.1\r\n"
        head += "Host: \(host):\(port)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    /// (status code, JSON body) from a whole HTTP/1.x response.
    static func parse(_ response: Data) -> (Int, [String: Any])? {
        guard let split = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: response[..<split.lowerBound], as: UTF8.self)
        let parts = head.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let code = Int(parts[1]) else { return nil }
        let body = response[split.upperBound...]
        let json = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
        return (code, json)
    }

    static func status(from json: [String: Any]) -> Status? {
        guard let pc = json["pc"] as? String else { return nil }
        func date(_ k: String) -> Date? { (json[k] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
        return Status(pc: pc, since: date("since"), lastUp: date("lastUp"), lastWakeAt: date("lastWakeAt"),
                      checkedAt: date("checkedAt"), sent: json["sent"] as? Bool)
    }

    /// The saved watchdog and the saved pairing's key, or nil.
    static func saved() -> WatchdogClient? {
        guard let w = WatchdogStore.load(), let text = WindowsPairingStore.load(), let link = PairingLink(text) else { return nil }
        return WatchdogClient(host: w.host, port: w.port, wakeKey: wakeKey(pairingKey: link.key))
    }

    func call(_ op: String, timeout: TimeInterval = 10) async throws -> Status {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw Failure.noWatchdog }
        let request = Self.httpRequest(host: host, port: port, op: op, body: Self.body(op: op, key: wakeKey))
        let raw = try await Self.exchange(.hostPort(host: NWEndpoint.Host(host), port: p), request, timeout: timeout)
        guard let (code, json) = Self.parse(raw) else { throw Failure.badReply }
        guard code == 200 else { throw Failure.refused(code, json["error"] as? String ?? "") }
        guard let s = Self.status(from: json) else { throw Failure.badReply }
        return s
    }

    /// Send the request, read until the server closes.
    private static func exchange(_ endpoint: NWEndpoint, _ request: Data, timeout: TimeInterval) async throws -> Data {
        let box = ExchangeBox()
        return try await withCheckedThrowingContinuation { cont in
            box.queue.async {
                box.cont = cont
                let params = NWParameters.tcp
                if let tcp = params.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options { tcp.connectionTimeout = 6 }
                let conn = NWConnection(to: endpoint, using: params)
                box.conn = conn
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready: conn.send(content: request, completion: .contentProcessed { _ in })
                    case .failed(let e), .waiting(let e): box.finish(.failure(Failure.unreachable(e.localizedDescription)))
                    default: break
                    }
                }
                conn.start(queue: box.queue)
                box.read()
                box.queue.asyncAfter(deadline: .now() + timeout) { box.finish(.failure(Failure.unreachable("timed out"))) }
            }
        }
    }

    private final class ExchangeBox: @unchecked Sendable {
        let queue = DispatchQueue(label: "cwbr.watchdog")
        var conn: NWConnection?
        var cont: CheckedContinuation<Data, Error>?
        var data = Data()

        func read() {
            conn?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] chunk, _, done, error in
                if let chunk { data.append(chunk) }
                if done || error != nil || data.count > 256 * 1024 {
                    finish(data.isEmpty ? .failure(Failure.unreachable("no answer")) : .success(data))
                } else {
                    read()
                }
            }
        }

        func finish(_ r: Result<Data, Error>) {
            guard let c = cont else { return }
            cont = nil
            conn?.cancel()
            c.resume(with: r)
        }
    }
}
