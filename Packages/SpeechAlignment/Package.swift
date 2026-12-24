// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SpeechAlignment",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "SpeechAlignment", targets: ["SpeechAlignment"]),
        .library(name: "SpeechAlignmentApple", targets: ["SpeechAlignmentApple"]),
        // Links eSpeak-NG: an app that ships it is distributed under GPL-3.0.
        .library(name: "SpeechAlignmentESpeak", targets: ["SpeechAlignmentESpeak"]),
    ],
    targets: [
        .target(name: "SpeechAlignment"),
        .target(name: "SpeechAlignmentApple", dependencies: ["SpeechAlignment"]),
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
        .target(name: "SpeechAlignmentESpeak", dependencies: ["SpeechAlignment", "ESpeakBridge"]),
        .testTarget(name: "SpeechAlignmentTests", dependencies: ["SpeechAlignment"]),
        .testTarget(
            name: "SpeechAlignmentAppleTests",
            dependencies: ["SpeechAlignment", "SpeechAlignmentApple", "SpeechAlignmentESpeak"]),
        .testTarget(
            name: "SpeechAlignmentESpeakTests",
            dependencies: ["SpeechAlignment", "SpeechAlignmentESpeak", "ESpeakBridge"]),
    ]
)
