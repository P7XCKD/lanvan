// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Lanvan",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "LanvanServerCore",
            targets: ["LanvanServerCore"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.20.0")
    ],
    targets: [
        .target(
            name: "LanvanServerCore",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services")
            ],
            path: "Lanvan",
            sources: [
                "Server",
                "Services"
            ]
        ),
        .testTarget(
            name: "LanvanTests",
            dependencies: [
                "LanvanServerCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ],
            path: "LanvanTests"
        )
    ]
)
