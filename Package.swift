// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Parrot",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ParrotCore", targets: ["ParrotCore"]),
    ],
    targets: [
        .target(name: "ParrotCore", plugins: ["TunnelPayloadHashes"]),
        .plugin(name: "TunnelPayloadHashes", capability: .buildTool()),
        .target(name: "ParrotAppModel", dependencies: ["ParrotCore"], path: "App/Parrot/Model", exclude: ["PlaceSearch.swift"]),
        .testTarget(name: "ParrotCoreTests", dependencies: ["ParrotCore", "ParrotAppModel"]),
    ]
)
