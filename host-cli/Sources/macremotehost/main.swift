import Foundation
import CoreGraphics
import ApplicationServices

// Usage: macremotehost <pairing-token>

setvbuf(stdout, nil, _IOLBF, 0)

func log(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(message)")
}

guard CommandLine.arguments.count > 1 else {
    print("usage: macremotehost <pairing-code>   e.g. macremotehost ABCD-1234")
    exit(64)
}
let token = CommandLine.arguments[1]

// Preflight. These report the grants of the *responsible* process — the app
// that launched us — not of this binary.
let screenOK = CGPreflightScreenCaptureAccess()
let axOK = AXIsProcessTrusted()

log("screen recording: \(screenOK ? "granted" : "DENIED")")
log("accessibility:    \(axOK ? "granted" : "DENIED")")

if !screenOK {
    log("FATAL: no screen capture access. Launch this from a process that has it.")
    exit(2)
}
if !axOK {
    log("WARNING: no accessibility access — video will work but input will be ignored.")
}

let server = Server(token: token)
server.onState = { state in
    switch state {
    case .idle:                log("stopped")
    case .listening:           log("listening on port \(defaultPort), token \(token)")
    case .connected(let who):  log("client connected: \(who)")
    case .failed(let message): log("error: \(message)")
    }
}

// Mouse-move spam is suppressed; clicks and gestures are what we care about.
server.onInput = { message in log("input: \(message)") }

signal(SIGTERM) { _ in log("SIGTERM, exiting"); exit(0) }
signal(SIGINT)  { _ in log("SIGINT, exiting");  exit(0) }

server.start()
log("host starting…")

RunLoop.main.run()
