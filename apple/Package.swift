// swift-tools-version: 6.0
//
// The macOS front end. The engine is the Rust crate in ../crates/hop-core,
// linked as a static library; scripts/build-macos.sh builds it, generates the
// Swift bindings into Sources/Hop/Generated and Sources/hop_coreFFI, then
// builds this package and wraps it in Hop.app.

import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLib = root.appendingPathComponent("lib/libhop_core.a").path

let package = Package(
    name: "Hop",
    platforms: [.macOS("14.4")],
    products: [.executable(name: "Hop", targets: ["Hop"])],
    targets: [
        .target(name: "hop_coreFFI"),
        .executableTarget(
            name: "Hop",
            dependencies: ["hop_coreFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .unsafeFlags([rustLib]),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("SystemConfiguration"),
                .linkedLibrary("iconv"),
            ]
        ),
        // Run with scripts/test-app.sh.
        .testTarget(name: "HopTests", dependencies: ["Hop"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
