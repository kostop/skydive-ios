// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CellUse",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CellUse", targets: ["CellUse"]),
        .library(name: "CellUseTunnel", targets: ["CellUseTunnel"]),
        .library(name: "SkydiveLocalization", targets: ["SkydiveLocalization"])
    ],
    targets: [
        .target(name: "SkydiveLocalization"),
        .target(name: "CellUse", dependencies: ["SkydiveLocalization"]),
        .target(name: "CellUseTunnel", dependencies: ["SkydiveLocalization"]),
        .testTarget(name: "CellUseTests", dependencies: ["CellUse"]),
        .testTarget(name: "CellUseTunnelTests", dependencies: ["CellUseTunnel"]),
        .testTarget(name: "SkydiveLocalizationTests", dependencies: ["SkydiveLocalization"])
    ]
)
