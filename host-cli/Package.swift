// swift-tools-version:5.9
import PackageDescription

// Headless build of the host. Runs as a bare executable rather than an .app
// bundle so it inherits the TCC grants of whatever launched it, instead of
// needing Screen Recording / Accessibility granted to its own bundle identity.
let package = Package(
    name: "macremotehost",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "macremotehost", path: "Sources/macremotehost"),
        .executableTarget(name: "probe", path: "Sources/probe"),
    ]
)
