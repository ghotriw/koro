// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AlignWords",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "ForcedAlignment", path: "../..")],
    targets: [
        .executableTarget(
            name: "AlignWords",
            dependencies: [
                .product(name: "ForcedAlignment", package: "ForcedAlignment"),
                .product(name: "ForcedAlignmentApple", package: "ForcedAlignment"),
                .product(name: "ForcedAlignmentESpeak", package: "ForcedAlignment"),
            ])
    ]
)
