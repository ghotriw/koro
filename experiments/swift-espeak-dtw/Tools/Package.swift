// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentTools",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../../../swift-forced-alignment"), .package(path: "../../../Packages/KoroAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "AlignmentCLI",
            dependencies: [
                .product(name: "ForcedAlignment", package: "swift-forced-alignment"),
                .product(name: "ForcedAlignmentESpeak", package: "swift-forced-alignment"),
                .product(name: "KoroAlignment", package: "KoroAlignment"),
            ])
    ]
)
