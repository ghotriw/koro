// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignWords",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "SpeechAlignment", path: "../..")],
    targets: [
        .executableTarget(
            name: "AlignWords",
            dependencies: [
                .product(name: "SpeechAlignment", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentApple", package: "SpeechAlignment"),
                .product(name: "SpeechAlignmentESpeak", package: "SpeechAlignment"),
            ])
    ]
)
