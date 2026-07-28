// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CompoteProtocol",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CompoteProtocol", targets: ["CompoteProtocol"]),
        .library(name: "CompoteTransport", targets: ["CompoteTransport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "CompoteProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        .testTarget(name: "CompoteProtocolTests", dependencies: ["CompoteProtocol"]),
        .target(
            name: "CompoteTransport",
            dependencies: [
                "CompoteProtocol",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]
        ),
        .testTarget(name: "CompoteTransportTests", dependencies: ["CompoteTransport"]),
    ]
)
