// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SecondHand",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SecondHandCore", targets: ["SecondHandCore"]),
        .library(name: "SecondHandProtocol", targets: ["SecondHandProtocol"]),
        .library(name: "SecondHandCapture", targets: ["SecondHandCapture"]),
        .library(name: "SecondHandInput", targets: ["SecondHandInput"]),
        .library(name: "SecondHandProviders", targets: ["SecondHandProviders"]),
        .library(name: "SecondHandSafety", targets: ["SecondHandSafety"]),
        .library(name: "SecondHandAgent", targets: ["SecondHandAgent"]),
        .library(name: "SecondHandBench", targets: ["SecondHandBench"]),
        .library(name: "SecondHandTesting", targets: ["SecondHandTesting"]),
        .library(name: "SecondHandRuntime", targets: ["SecondHandRuntime"]),
        .executable(name: "secondhand", targets: ["SecondHandCLI"]),
    ],
    targets: [
        .target(name: "SecondHandCore"),
        .target(
            name: "SecondHandProtocol",
            dependencies: ["SecondHandCore"],
            resources: [.process("Resources")]
        ),
        .target(name: "SecondHandCapture", dependencies: ["SecondHandCore"]),
        .target(name: "SecondHandInput", dependencies: ["SecondHandCore"]),
        .target(name: "SecondHandProviders", dependencies: ["SecondHandCore", "SecondHandProtocol"]),
        .target(name: "SecondHandSafety", dependencies: ["SecondHandCore", "SecondHandProtocol"]),
        .target(name: "SecondHandAgent", dependencies: ["SecondHandCore", "SecondHandProtocol", "SecondHandSafety"]),
        .target(name: "SecondHandBench", dependencies: [
            "SecondHandCore", "SecondHandProtocol", "SecondHandCapture", "SecondHandInput", "SecondHandProviders",
        ]),
        .target(name: "SecondHandTesting", dependencies: ["SecondHandCore", "SecondHandProtocol", "SecondHandSafety"]),
        .target(name: "SecondHandRuntime", dependencies: [
            "SecondHandCore", "SecondHandProtocol", "SecondHandCapture", "SecondHandInput",
            "SecondHandProviders", "SecondHandSafety", "SecondHandAgent",
        ]),
        .executableTarget(name: "SecondHandCLI", dependencies: ["SecondHandRuntime", "SecondHandProtocol"]),

        .testTarget(name: "SecondHandCoreTests", dependencies: ["SecondHandCore"]),
        .testTarget(name: "SecondHandProtocolTests", dependencies: ["SecondHandProtocol"]),
        .testTarget(name: "SecondHandCaptureTests", dependencies: ["SecondHandCapture"]),
        .testTarget(name: "SecondHandInputTests", dependencies: ["SecondHandInput"]),
        .testTarget(name: "SecondHandProvidersTests", dependencies: ["SecondHandProviders"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SecondHandSafetyTests", dependencies: ["SecondHandSafety"]),
        .testTarget(name: "SecondHandAgentTests", dependencies: ["SecondHandAgent", "SecondHandTesting"]),
        .testTarget(name: "SecondHandBenchTests", dependencies: ["SecondHandBench"]),
        .testTarget(name: "SecondHandRuntimeTests", dependencies: ["SecondHandRuntime", "SecondHandTesting", "SecondHandProviders", "SecondHandSafety", "SecondHandAgent"]),
    ]
)
