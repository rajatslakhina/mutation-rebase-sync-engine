// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MutationRebaseSync",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Pure-Swift core: no UI framework dependency, so it builds and is
        // unit-tested headlessly (including on Linux CI).
        .library(name: "MutationRebaseSync", targets: ["MutationRebaseSync"]),
        // Thin SwiftUI layer used by the companion demo app.
        .library(name: "MutationRebaseSyncUI", targets: ["MutationRebaseSyncUI"])
    ],
    targets: [
        .target(name: "MutationRebaseSync"),
        .target(name: "MutationRebaseSyncUI", dependencies: ["MutationRebaseSync"]),
        .testTarget(name: "MutationRebaseSyncTests", dependencies: ["MutationRebaseSync"])
    ],
    swiftLanguageModes: [.v6]
)
