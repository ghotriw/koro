// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ForcedAlignment",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "ForcedAlignment", targets: ["ForcedAlignment"]),
        .library(name: "ForcedAlignmentApple", targets: ["ForcedAlignmentApple"]),
        // Links eSpeak-NG: an app that ships it is distributed under GPL-3.0.
        .library(name: "ForcedAlignmentESpeak", targets: ["ForcedAlignmentESpeak"]),
    ],
    targets: [
        .target(name: "ForcedAlignment"),
        .target(name: "ForcedAlignmentApple", dependencies: ["ForcedAlignment"]),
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
        .target(name: "ForcedAlignmentESpeak", dependencies: ["ForcedAlignment", "ESpeakBridge"]),
        .testTarget(name: "ForcedAlignmentTests", dependencies: ["ForcedAlignment"]),
        .testTarget(
            name: "ForcedAlignmentAppleTests",
            dependencies: ["ForcedAlignment", "ForcedAlignmentApple", "ForcedAlignmentESpeak"]),
        .testTarget(
            name: "ForcedAlignmentESpeakTests",
            dependencies: ["ForcedAlignment", "ForcedAlignmentESpeak", "ESpeakBridge"]),
    ]
)
