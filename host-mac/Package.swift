// swift-tools-version:5.9
import PackageDescription

// CWB Remote's Mac host: protocol v2 (pinned TLS 1.3 + key challenge), the
// same wire format as the Windows host (shared/Protocol.swift), the Mac's
// screen and input (core/), and a Mac subset of the power tools.
// scripts/build-app.sh wraps the executable in "CWB Remote Host.app" so
// Screen Recording and Accessibility can be granted to a stable identity.
let package = Package(
    name: "cwb-mac-host",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CWBMacHostKit", path: "Sources/CWBMacHostKit"),
        .executableTarget(name: "cwb-mac-host", dependencies: ["CWBMacHostKit"], path: "Sources/cwb-mac-host"),
        .testTarget(name: "CWBMacHostKitTests", dependencies: ["CWBMacHostKit"], path: "Tests/CWBMacHostKitTests"),
    ]
)
