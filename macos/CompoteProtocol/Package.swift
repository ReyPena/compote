// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CompoteProtocol",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CompoteProtocol", targets: ["CompoteProtocol"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0")
    ],
    targets: [
        .target(
            name: "CompoteProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        .testTarget(
            name: "CompoteProtocolTests",
            dependencies: ["CompoteProtocol"]
        )
    ]
)
