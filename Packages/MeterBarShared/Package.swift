// swift-tools-version: 5.9
import PackageDescription

// Shared wire-format models for the MeterBar app, widget extension, and CLI.
// Resolved by MeterBar.xcodeproj as a local package. Its macOS 13 / tools 5.9
// floor is below every consumer's macOS 26 deployment target.
let package = Package(
    name: "MeterBarShared",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "MeterBarShared", targets: ["MeterBarShared"])
    ],
    targets: [
        .target(
            name: "MeterBarShared",
            path: "Sources/MeterBarShared",
            // Compiled into the binary, so the bundled CLI and the widget need
            // no resource bundle next to them.
            resources: [.embedInCode("Resources/model-pricing.json")]
        )
    ]
)
