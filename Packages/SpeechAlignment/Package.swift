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
            // Built by Tools/ESpeakNG/build.sh. The release carries the source too.
            name: "ESpeakNG",
            url:
                "https://github.com/ghotriw/koro/releases/download/espeak-ng-1.52.0-3a04c042-koro.1/ESpeakNG.xcframework.zip",
            checksum: "e36bedff8513dde8f7a603178ddb161a9bcaee2001a7496b6b92748431ea1ec3"),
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
