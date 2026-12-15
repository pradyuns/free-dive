// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FreeDiveMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FreeDiveBench", targets: ["FreeDiveBench"]),
        .library(name: "FreeDiveMacCore", targets: ["FreeDiveMacCore"]),
        .executable(name: "FreeDiveMacHost", targets: ["FreeDiveMacHost"]),
        .executable(name: "FreeDiveMacCoreTests", targets: ["FreeDiveMacCoreTests"])
    ],
    targets: [
        .target(name: "FreeDiveMacCore"),
        .executableTarget(name: "FreeDiveBench", dependencies: ["FreeDiveMacCore"]),
        .executableTarget(name: "SpokenActions", dependencies: ["FreeDiveMacCore"]),
        .executableTarget(name: "FreeDiveSetupDemo"),
        .executableTarget(
            name: "FreeDiveMacHost",
            dependencies: ["FreeDiveMacCore"]
        ),
        // Executable test runner so CI and CommandLineTools-only Macs run without Xcode.app's XCTest.
        .executableTarget(
            name: "FreeDiveMacCoreTests",
            dependencies: ["FreeDiveMacCore"]
        )
    ]
)
