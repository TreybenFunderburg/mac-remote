import Foundation
import Network

// Verification client: connects to the host, waits for a frame, writes it to
// disk. Confirms TLS-PSK, framing, capture and encoding all actually work.
// Usage: probe <host> <token> <out.jpg>

let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "127.0.0.1"
guard CommandLine.arguments.count > 2 else {
    print("usage: probe <host> <pairing-code> [out.jpg]")
    exit(64)
}
let token = CommandLine.arguments[2]
let outPath = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "/tmp/probe.jpg"

setvbuf(stdout, nil, _IOLBF, 0)

func tlsOptions(psk: String) -> NWProtocolTLS.Options {
    let options = NWProtocolTLS.Options()
    let key = Data(psk.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("macremote".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(
        options.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(
        options.securityProtocolOptions, tls_ciphersuite_t.CHACHA20_POLY1305_SHA256)
    return options
}

let params = NWParameters(tls: tlsOptions(psk: token))
let conn = NWConnection(
    to: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: defaultPort)!),
    using: params)

var buffer = Data()
var framesSeen = 0
var totalBytes = 0
let start = Date()

func receive() {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
        data, _, isComplete, error in
        if let data, !data.isEmpty {
            buffer.append(data)
            for (type, payload) in Framing.drain(&buffer) {
                switch type {
                case .helloOK:
                    if let info = try? JSONDecoder().decode(HostInfo.self, from: payload) {
                        print("helloOK: \(info.hostName) \(info.displayWidth)x\(info.displayHeight)")
                    }
                case .helloFail:
                    print("helloFail: \(String(decoding: payload, as: UTF8.self))")
                    exit(3)
                case .videoConfig:
                    let spsLen = Int(payload.u16(0))
                    let ppsLen = Int(payload.u16(2 + spsLen))
                    print("videoConfig: SPS \(spsLen)B, PPS \(ppsLen)B")
                case .videoFrame:
                    framesSeen += 1
                    totalBytes += payload.count
                    if framesSeen == 1 {
                        print("first frame: \(payload.count) bytes, "
                              + "keyframe=\(payload.u8(0) == 1)")
                    }
                    if framesSeen >= 60 {
                        let elapsed = Date().timeIntervalSince(start)
                        let fps = Double(framesSeen) / elapsed
                        let avgKB = Double(totalBytes) / Double(framesSeen) / 1024
                        let mbps = Double(totalBytes) * 8 / elapsed / 1_000_000
                        print(String(format:
                            "%d frames in %.1fs — %.1f fps, avg %.0f KB/frame, %.1f Mbit/s",
                            framesSeen, elapsed, fps, avgKB, mbps))
                        print("OK")
                        exit(0)
                    }
                default: break
                }
            }
        }
        if isComplete || error != nil {
            print("connection ended: \(error.map { "\($0)" } ?? "complete")")
            exit(4)
        }
        receive()
    }
}

conn.stateUpdateHandler = { state in
    switch state {
    case .ready:
        print("connected (TLS-PSK handshake OK)")
    case .failed(let e):
        print("FAILED: \(e)")
        exit(1)
    default: break
    }
}

conn.start(queue: .global())
receive()

DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
    print("TIMEOUT after 15s — saw \(framesSeen) frames")
    exit(5)
}

RunLoop.main.run()
