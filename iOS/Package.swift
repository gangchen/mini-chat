// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MiniChatPhone",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "MiniChatMobile", targets: ["MiniChatMobile"])],
    dependencies: [
        .package(name: "MiniChat", path: ".."),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-nio-ssh.git", exact: "0.15.5"),
    ],
    targets: [
        .target(name: "MiniChatMobile", dependencies: [
            .product(name: "MiniChatCore", package: "MiniChat"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
        ]),
        .executableTarget(name: "MiniChatPhone", dependencies: [
            "MiniChatMobile", .product(name: "MiniChatCore", package: "MiniChat")
        ], path: "App", exclude: ["Assets.xcassets"]),
        .testTarget(name: "MiniChatMobileTests", dependencies: [
            "MiniChatMobile", .product(name: "MiniChatCore", package: "MiniChat"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
