// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SpeechAlignment",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "AppleTranscription", targets: ["AppleTranscription"]),
        .library(name: "AudioProcessing", targets: ["AudioProcessing"]),
        .library(name: "SpeechAlignmentCore", targets: ["SpeechAlignmentCore"]),
        .library(name: "SpeechAlignmentRuntime", targets: ["SpeechAlignmentRuntime"]),
    ],
    targets: [
        .target(name: "AudioProcessing"),
        .target(name: "SpeechAlignmentCore"),
        .target(name: "AppleTranscription", dependencies: ["SpeechAlignmentCore"]),
        .binaryTarget(
            // Built by Tools/ESpeakNG/build.sh. The release carries the source too.
            name: "ESpeakNG",
            url:
                "https://github.com/ghotriw/koro/releases/download/espeak-ng-1.52.0-3a04c042-koro.2/ESpeakNG.xcframework.zip",
            checksum: "67c271fba347161fff2d6f7c76055921276ebde649bf59d9da2c8e8ddf7edb3f"),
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
        .testTarget(
            name: "AppleTranscriptionTests",
            dependencies: ["AppleTranscription", "SpeechAlignmentCore", "SpeechAlignmentRuntime"]),
        .testTarget(name: "SpeechAlignmentCoreTests", dependencies: ["SpeechAlignmentCore"]),
        .testTarget(
            name: "SpeechAlignmentRuntimeTests",
            dependencies: ["SpeechAlignmentRuntime", "SpeechAlignmentCore", "AudioProcessing", "ESpeakBridge"]),
    ]
)
