// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentTools",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../../Packages/ForcedAlignment"), .package(path: "../../../Packages/KoroAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "AlignmentCLI",
            dependencies: [
                .product(name: "ForcedAlignment", package: "ForcedAlignment"),
                .product(name: "ForcedAlignmentESpeak", package: "ForcedAlignment"),
                .product(name: "KoroAlignment", package: "KoroAlignment"),
            ])
    ]
)
