// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ParrotAnisette",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "parrot-anisette", targets: ["parrot-anisette"])],
    dependencies: [
        .package(url: "https://github.com/SideStore/MacAnisette.git",
                 revision: "a27e20fb91828b7daaaf954d2549d98d7f410cc7"),
    ],
    targets: [
        .target(name: "AnisetteException"),
        .executableTarget(name: "parrot-anisette", dependencies: [
            "AnisetteException",
            .product(name: "MacAnisette", package: "MacAnisette"),
        ]),
    ]
)
