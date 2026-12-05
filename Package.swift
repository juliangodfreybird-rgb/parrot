// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Parrot",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ParrotCore", targets: ["ParrotCore"]),
        .executable(name: "parrot-poc", targets: ["parrot-poc"]),
    ],
    targets: [
        .target(name: "ParrotCore"),
        .executableTarget(name: "parrot-poc", dependencies: ["ParrotCore"]),
        .testTarget(name: "ParrotCoreTests", dependencies: ["ParrotCore"]),
    ]
)
