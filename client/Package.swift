// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TransferMeIt",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TransferKit", targets: ["TransferKit"]),
        .executable(name: "TransferMeIt", targets: ["TransferMeIt"]),
    ],
    targets: [
        .target(name: "TransferKit"),
        .executableTarget(name: "TransferMeIt", dependencies: ["TransferKit"]),
        .testTarget(name: "TransferKitTests", dependencies: ["TransferKit"]),
    ]
)
