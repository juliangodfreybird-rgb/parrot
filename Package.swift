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
        .target(name: "ParrotCore", plugins: ["TunnelPayloadHashes"]),
        .plugin(name: "TunnelPayloadHashes", capability: .buildTool()),
        .executableTarget(name: "parrot-poc", dependencies: ["ParrotCore"]),
        .target(name: "ParrotAppModel", dependencies: ["ParrotCore"], path: "App/Parrot/Model", exclude: ["PlaceSearch.swift"]),
        .testTarget(name: "ParrotCoreTests", dependencies: ["ParrotCore", "ParrotAppModel"]),
    ]
)
