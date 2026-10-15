// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "previewd",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "previewd", targets: ["previewd"]),
        .library(name: "PreviewWire", targets: ["PreviewWire"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
    ],
    targets: [
        .target(name: "PreviewWire"),
        .target(
            name: "PreviewDaemon",
            dependencies: [
                "PreviewWire",
                .product(name: "Hummingbird", package: "hummingbird"),
            ]
        ),
        .executableTarget(name: "previewd", dependencies: ["PreviewDaemon"]),
        .testTarget(name: "PreviewWireTests", dependencies: ["PreviewWire"]),
        .testTarget(name: "PreviewDaemonTests", dependencies: ["PreviewDaemon"], exclude: ["Fixtures"]),
    ]
)
