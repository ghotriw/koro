// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentTools",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../../Packages/SpeechAlignment"), .package(path: "../../../Packages/KoroAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "AlignmentCLI",
            dependencies: [
                .product(name: "SpeechAlignment", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentESpeak", package: "SpeechAlignment"),
                .product(name: "KoroAlignment", package: "KoroAlignment"),
            ])
    ]
)
