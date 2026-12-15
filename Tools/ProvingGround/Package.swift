// swift-tools-version: 6.0
// Proving Ground: deterministic test target for Second Hand.
// Independent of the root package on purpose; build and test from this directory.
import PackageDescription

let package = Package(
    name: "ProvingGround",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ProvingGroundKit", targets: ["ProvingGroundKit"]),
        .executable(name: "pg-driver", targets: ["pg-driver"]),
    ],
    targets: [
        .target(name: "ProvingGroundKit"),
        .executableTarget(name: "pg-driver", dependencies: ["ProvingGroundKit"], path: "Driver"),
        .testTarget(name: "ProvingGroundKitTests", dependencies: ["ProvingGroundKit"]),
    ]
)
