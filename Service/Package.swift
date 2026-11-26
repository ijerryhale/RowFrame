// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RowFrameService",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "RowFrameCore", path: "../Core"),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.4"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.34.0"),
    ],
    targets: [
        .executableTarget(
            name: "RowFrameService",
            dependencies: [
                .product(name: "RowFrameCore", package: "RowFrameCore"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            resources: [.copy("Resources/openapi.yaml")]
        ),
    ]
)
