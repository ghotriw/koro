// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SpeechAlignment",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "AudioProcessing", targets: ["AudioProcessing"]),
        .library(name: "SpeechAlignmentCore", targets: ["SpeechAlignmentCore"]),
        .library(name: "SpeechAlignmentRuntime", targets: ["SpeechAlignmentRuntime"]),
    ],
    targets: [
        .target(name: "AudioProcessing"),
        .target(name: "SpeechAlignmentCore"),
        .binaryTarget(
            name: "ESpeakNG",
            path: "Dependencies/eSpeakNGSwift/Frameworks/ESpeakNG.xcframework"),
        .target(
            name: "ESpeakBridge",
            dependencies: [
                .target(name: "ESpeakNG", condition: .when(platforms: [.iOS, .macOS]))
            ], publicHeadersPath: "include"),
        .target(
            name: "SpeechAlignmentRuntime",
            dependencies: [
                "SpeechAlignmentCore", "AudioProcessing", "ESpeakBridge",
            ]),
        .testTarget(name: "SpeechAlignmentCoreTests", dependencies: ["SpeechAlignmentCore"]),
        .testTarget(
            name: "SpeechAlignmentRuntimeTests",
            dependencies: ["SpeechAlignmentRuntime", "SpeechAlignmentCore", "AudioProcessing"]),
    ]
)
