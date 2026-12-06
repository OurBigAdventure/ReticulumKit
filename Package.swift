// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "ReticulumKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ReticulumKit", targets: ["ReticulumKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/fumoboy007/msgpack-swift.git", from: "2.0.6"),
        // CryptoKit API on Linux (system CryptoKit on Apple).
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
    ],
    targets: [
        .target(
            name: "CMonocypher",
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath("include")]
        ),
        .target(
            name: "CBZip2",
            // Vendored bzip2 1.0.8 under bzip2/ — no system libbz2-dev required on Linux.
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("bzip2"),
                .define("_FILE_OFFSET_BITS", to: "64"),
            ]
        ),
        .target(
            name: "ReticulumKit",
            dependencies: [
                "CMonocypher",
                "CBZip2",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "DMMessagePack", package: "msgpack-swift"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
            ]
        ),
        .testTarget(
            name: "ReticulumKitTests",
            dependencies: ["ReticulumKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
