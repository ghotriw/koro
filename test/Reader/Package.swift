// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderTests",
    platforms: [.macOS(.v26)],
    targets: [
        .testTarget(name: "ReaderTests", path: "Tests", swiftSettings: [
            .defaultIsolation(MainActor.self)
        ])
    ]
)
