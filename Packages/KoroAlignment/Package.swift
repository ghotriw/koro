// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KoroAlignment",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "AudioProcessing", targets: ["AudioProcessing"]),
        .library(name: "KoroAlignment", targets: ["KoroAlignment"]),
    ],
    dependencies: [.package(path: "../../../swift-forced-alignment")],
    targets: [
        .target(name: "AudioProcessing"),
        .target(
            name: "KoroAlignment",
            dependencies: [
                "AudioProcessing",
                .product(name: "ForcedAlignment", package: "swift-forced-alignment"),
                .product(name: "ForcedAlignmentESpeak", package: "swift-forced-alignment"),
            ]),
        .testTarget(
            name: "KoroAlignmentTests",
            dependencies: [
                "AudioProcessing", "KoroAlignment",
                .product(name: "ForcedAlignment", package: "swift-forced-alignment"),
                .product(name: "ForcedAlignmentESpeak", package: "swift-forced-alignment"),
            ]),
    ]
)
