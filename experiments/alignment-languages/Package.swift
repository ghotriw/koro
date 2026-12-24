// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentLanguages",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/ForcedAlignment"), .package(path: "../../Packages/KoroAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "AlignmentLanguages",
            dependencies: [
                .product(name: "ForcedAlignment", package: "ForcedAlignment"),
                .product(name: "AudioProcessing", package: "KoroAlignment"),
                .product(name: "KoroAlignment", package: "KoroAlignment"),
                .product(name: "ForcedAlignmentApple", package: "ForcedAlignment"),
                .product(name: "ForcedAlignmentESpeak", package: "ForcedAlignment"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
