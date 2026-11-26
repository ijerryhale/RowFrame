// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RowFrameCore",
    products: [.library(name: "RowFrameCore", targets: ["RowFrameCore"])],
    targets: [
        .target(name: "RowFrameCore"),
        .testTarget(name: "RowFrameCoreTests", dependencies: ["RowFrameCore"]),
    ]
)
