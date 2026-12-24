// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentLanguages",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/SpeechAlignment"), .package(path: "../../Packages/KoroAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "AlignmentLanguages",
            dependencies: [
                .product(name: "SpeechAlignment", package: "SpeechAlignment"),
                .product(name: "AudioProcessing", package: "KoroAlignment"),
                .product(name: "KoroAlignment", package: "KoroAlignment"),
                .product(name: "SpeechAlignmentApple", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentESpeak", package: "SpeechAlignment"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
