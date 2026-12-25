// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentTools",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ghotriw/swift-forced-alignment", exact: "0.1.0"),
        .package(path: "../../../Packages/KoroAlignment"),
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
