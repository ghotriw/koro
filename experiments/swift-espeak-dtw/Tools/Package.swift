// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignmentTools",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../Packages/SpeechAlignment")],
    targets: [
        .executableTarget(name: "AlignmentCLI", dependencies: [
            .product(name: "SpeechAlignmentCore", package: "SpeechAlignment"),
            .product(name: "SpeechAlignmentRuntime", package: "SpeechAlignment"),
        ])
    ]
)
