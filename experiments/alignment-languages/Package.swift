// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentLanguages",
    platforms: [.macOS(.v26)],
    dependencies: [.package(path: "../../Packages/SpeechAlignment")],
    targets: [
        .executableTarget(
            name: "AlignmentLanguages",
            dependencies: [
                .product(name: "AppleTranscription", package: "SpeechAlignment"),
                .product(name: "AudioProcessing", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentCore", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentRuntime", package: "SpeechAlignment"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
