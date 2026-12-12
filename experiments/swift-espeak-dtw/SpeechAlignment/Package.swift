// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SpeechAlignment",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "SpeechAlignmentCore", targets: ["SpeechAlignmentCore"]),
        .executable(name: "AlignmentCLI", targets: ["AlignmentCLI"]),
    ],
    targets: [
        .target(name: "SpeechAlignmentCore"),
        .executableTarget(name: "AlignmentCLI", dependencies: ["SpeechAlignmentCore"]),
    ]
)
