// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MiniChat",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .executable(name: "MiniChat", targets: ["MiniChat"]),
        .library(name: "MiniChatCore", targets: ["MiniChatCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
    ],
    targets: [
        .target(name: "MiniChatCore", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio"),
        ]),
        .executableTarget(name: "MiniChat", dependencies: ["MiniChatCore"]),
        .executableTarget(name: "ProtocolProbe", dependencies: ["MiniChatCore"], path: "Tools/ProtocolProbe"),
    ],
    swiftLanguageModes: [.v5]
)
