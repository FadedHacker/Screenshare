// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ScreenshareKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ScreenshareKit", targets: ["ScreenshareKit"]),
    ],
    targets: [
        .target(name: "ScreenshareKit"),
        .testTarget(name: "ScreenshareKitTests", dependencies: ["ScreenshareKit"]),
    ]
)
