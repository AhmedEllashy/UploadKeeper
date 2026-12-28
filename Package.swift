// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UploadKeeper",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "UploadKeeper", targets: ["UploadKeeper"]),
    ],
    targets: [
        .target(name: "UploadKeeper"),
        .testTarget(name: "UploadKeeperTests", dependencies: ["UploadKeeper"]),
    ]
)
