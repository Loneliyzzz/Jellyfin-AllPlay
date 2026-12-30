// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AllPlayCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "AllPlayCore", targets: ["AllPlayCore"])],
    targets: [
        .target(name: "AllPlayCore"),
        .testTarget(name: "AllPlayCoreTests", dependencies: ["AllPlayCore"]),
    ],
    swiftLanguageModes: [.v5]
)
